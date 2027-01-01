import Foundation

@MainActor
private struct LayoutLog {
    let system: LayoutSystem
    func info(_ message: String) { system.log(message, isError: false) }
    func notice(_ message: String) { system.log(message, isError: false) }
    func error(_ message: String) { system.log(message, isError: true) }
}

/// Saves and restores layouts. The in-memory snapshot is refreshed while the
/// display setup is stable. The screen-parameter notification arrives after the
/// change, so that earlier snapshot is what gets written for the previous setup.
///
/// Login, wake, screen wake, session unlock, and display reconfiguration share
/// one debounce in `DisplayRestoreCoalescer`. After a wake, a strict subset of
/// the pre-wake screens waits for the missing display instead of applying the
/// smaller layout. A manual Restore does not join that wait: it preempts the
/// wait and moves the windows that are open for the displays connected now.
/// Restore reads the layout from disk for that display key and retries windows
/// that were not moved. The snapshot taken at launch is the saved layout, not
/// the positions macOS used before those apps opened. A pointer button that is
/// held down defers an automatic restore until the drag ends.
@MainActor
final class LayoutCoordinator {
    var onStatus: @MainActor (String) -> Void = { _ in }
    var onLayoutsChanged: @MainActor () -> Void = {}

    private let accessibility: LayoutAccessibility
    private let displays: LayoutDisplays
    private let work: LayoutWindowWork
    private let system: LayoutSystem
    private let timing: LayoutTiming
    private let layoutLogger: LayoutLog
    private let store: LayoutStore
    private let settings: @MainActor () -> LayoutAutomationSettings

    private var snapshot: Snapshot?
    private var acceptingSnapshots = true
    private var snapshotTimer: Timer?
    private var periodicTimer: Timer?
    private var screenWork: DispatchWorkItem?
    private var dragWatch: Timer?
    private var activityWork: DispatchWorkItem?
    private var lastSnapshotAt: Date?
    private var displayChangePending = false
    private var displayGeneration = 0
    private var snapshotTask: Task<Void, Never>?
    private var axLock = false
    private var axWaiters: [CheckedContinuation<Void, Never>] = []
    private var suppressDisplayReaction = false
    private var displayTask: Task<Void, Never>?
    private var lateRetryTask: Task<Void, Never>?
    private var lateRetryKey: String?
    /// One watch per app, so a second launch does not cancel the first.
    private var pendingLaunchTasks: [String: Task<Void, Never>] = [:]
    private var pendingRestoreWindows: [WindowRecord] = []
    private var pendingRestoreSettled: [WindowRecord] = []
    private var pendingRestoreKey: String?
    private var handledLaunchBundles: Set<String> = []
    /// Saved frames of apps whose watch ended without restoring them.
    private var heldPlacements = HeldPlacements()
    private var lastUse: [String: TimeInterval] = [:]
    private var lastDrag: [String: TimeInterval] = [:]
    private var frontBundle: String?
    private var frontSince: TimeInterval = 0
    private var recentLaunches: [String: TimeInterval] = [:]
    /// Bumped whenever pending work is cleared, so a watch that was awaiting
    /// Accessibility cannot write into the next restore's state.
    private var pendingEpoch = 0
    /// Setups whose layout the user deleted. Only an explicit Store saves them again.
    private var deletedKeys: Set<String> = []
    /// True when this manual Restore cancelled an automatic wait.
    private var preemptedWait = false
    /// The real screens went away, or the stand-in screen showed, since the last
    /// settled decision. macOS squeezes windows when that happens, so the layout is
    /// applied again even when the same setup comes back.
    private var displaysDisturbed = false
    /// The snapshot before the newest one, for the same setup.
    private var priorSnapshot: Snapshot?
    private var launched = false
    private var coalescer = DisplayRestoreCoalescer()
    /// Bumped when a manual Restore cancels the quiet timer, so that timer's
    /// callback cannot start an automatic restore.
    private var automaticEpoch = 0
    /// True while a user Restore is in progress. Wake and display signals are
    /// remembered and applied after it, not instead of it.
    private var manualRestoreActive = false
    /// Screens that were connected when this wake started. Frozen so a partial
    /// restore cannot forget the setup we are waiting to complete.
    private var wakeBaselineTokens: [String] = []
    private var wakeBaselineHasLayout = false
    private var wakeBaselineReady = false

    private struct Snapshot {
        var configuration: DisplayConfiguration
        var windows: [WindowRecord]
        var capturedAt: Date
        /// False when this snapshot was captured too close to a display
        /// disturbance with no earlier settled snapshot to fall back to.
        var maySaveBeforeChange: Bool = true
    }

    init(
        accessibility: LayoutAccessibility,
        displays: LayoutDisplays,
        work: LayoutWindowWork,
        system: LayoutSystem,
        store: LayoutStore,
        timing: LayoutTiming = LayoutTiming(),
        settings: @escaping @MainActor () -> LayoutAutomationSettings
    ) {
        self.accessibility = accessibility
        self.displays = displays
        self.work = work
        self.system = system
        self.timing = timing
        self.layoutLogger = LayoutLog(system: system)
        self.store = store
        self.settings = settings
    }

    func start() {
        guard !launched else { return }
        launched = true
        frontBundle = system.userInput().frontmostBundleIdentifier
        system.observe { [weak self] event in
            self?.handle(event)
        }
        acceptingSnapshots = false
        if accessibility.isTrusted {
            if settings().autoRestore {
                noteDisplaySignal(.launch)
            } else {
                acceptingSnapshots = true
                refreshSnapshot()
                startSnapshotTimer()
            }
        }
        startPeriodicTimer()
    }

    /// Stops every timer and task. Used when a coordinator is torn down.
    func stop() {
        acceptingSnapshots = false
        automaticEpoch += 1
        for timer in [snapshotTimer, periodicTimer, dragWatch] { timer?.invalidate() }
        snapshotTimer = nil
        periodicTimer = nil
        dragWatch = nil
        screenWork?.cancel()
        activityWork?.cancel()
        snapshotTask?.cancel()
        displayTask?.cancel()
        cancelRestoreRetriesBecauseDisplayKeyChanged()
    }

    private func handle(_ event: LayoutSystemEvent) {
        switch event {
        case .screenParametersChanged: screenParametersChanged()
        case .wake: noteDisplaySignal(.wake)
        case .screensWake: noteDisplaySignal(.screensWake)
        case .sessionUnlock: noteDisplaySignal(.sessionUnlock)
        case .appLaunched(let bundle): appDidLaunch(bundleIdentifier: bundle)
        case .appActivated(let bundle): appActivated(bundle)
        }
    }

    private func appActivated(_ bundle: String?) {
        if let frontBundle, frontBundle != bundle { noteInput(in: frontBundle) }
        frontBundle = bundle
        frontSince = monotonicNow()
    }

    /// Accessibility was granted after launch. Restore now if that is still on.
    func accessibilityWasGranted() {
        guard launched, accessibility.isTrusted else { return }
        if settings().autoRestore {
            noteDisplaySignal(.launch)
        } else if !acceptingSnapshots {
            acceptingSnapshots = true
            refreshSnapshot()
            startSnapshotTimer()
        }
    }

    /// Layouts written for the stand-in screen by earlier versions are not listed.
    func savedLayouts() throws -> [SavedLayout] {
        try store.list().filter { layout in
            layout.displays.isEmpty || !layout.displays.allSatisfy { DisplayIdentity.isPlaceholder($0) }
        }
    }

    func delete(key: String) throws {
        let before = (try? store.list()) ?? []
        try store.delete(key: key)
        let after = (try? store.list()) ?? []
        var affected = [displays.current()]
        if let snapshot { affected.append(snapshot.configuration) }
        if let deleted = before.first(where: { $0.key == key }), !deleted.displays.isEmpty {
            affected.append(DisplayConfiguration(displays: deleted.displays))
        }
        for configuration in affected where !configuration.displays.isEmpty {
            guard LayoutCatalog.layout(for: configuration, in: before)?.key == key,
                  LayoutCatalog.layout(for: configuration, in: after) == nil
            else { continue }
            forget(configurationKey: configuration.key)
        }
    }

    /// Drops everything in memory that could write a deleted layout back.
    private func forget(configurationKey: String) {
        deletedKeys.insert(configurationKey)
        if snapshot?.configuration.key == configurationKey {
            snapshot = nil
            priorSnapshot = nil
            lastSnapshotAt = nil
        }
        if lateRetryKey == configurationKey {
            lateRetryTask?.cancel()
            lateRetryTask = nil
            lateRetryKey = nil
            let current = displays.current()
            if current.key == configurationKey, !coalescer.hasPendingAutomaticWait {
                resumeSnapshots(for: current)
            }
        }
        if pendingRestoreKey == configurationKey {
            clearPendingLaunchWatch()
        }
    }

    @discardableResult
    func storeCurrent() async -> String {
        await storeCurrent(userInitiated: true)
    }

    private func storeCurrent(userInitiated: Bool) async -> String {
        guard accessibility.isTrusted else {
            return "Accessibility access is not granted."
        }
        await acquireAX()
        defer { releaseAX() }
        if Task.isCancelled {
            return MenuStatusLine.couldNotStore
        }
        let configuration = displays.current()
        if !userInitiated {
            guard acceptingSnapshots, lateRetryTask == nil, !deletedKeys.contains(configuration.key) else { return "" }
        }
        guard !configuration.displays.isEmpty else {
            return "No displays were found."
        }
        let height = displays.primaryHeight()
        guard height > 0 else {
            return "The primary display size is unavailable."
        }
        let targets = accessibility.scanTargets(ignoredBundleIdentifiers: settings().ignoredBundleIdentifiers)
        let report = await work.capture(targets: targets, primaryHeight: height, trace: .store)
        if Task.isCancelled {
            return MenuStatusLine.couldNotStore
        }
        let appCount = Set(report.windows.map(\.bundleIdentifier)).count
        let existingLayout: SavedLayout?
        do {
            existingLayout = try savedLayout(for: configuration)
        } catch {
            layoutLogger.error(
                "Could not read saved layouts before store: \(error.localizedDescription)"
            )
            if report.windows.isEmpty {
                return "No windows could be read. The saved layout was left unchanged."
            }
            existingLayout = nil
        }
        let existingCount = existingLayout?.windows.count
        let outcome = StoreOutcome.make(
            windowCount: report.windows.count,
            appCount: appCount,
            appsScanned: report.appsScanned,
            appsTimedOut: report.appsTimedOut,
            existingWindowCount: existingCount
        )
        if case .keptExistingLayout(let existing) = outcome {
            layoutLogger.error(
                "Refused empty store existingWindows=\(existing) appsScanned=\(report.appsScanned) appsTimedOut=\(report.appsTimedOut) captured=\(report.windows.count)"
            )
            return outcome.message
        }
        guard outcome.shouldSave else {
            layoutLogger.error(
                "Store skipped appsScanned=\(report.appsScanned) appsTimedOut=\(report.appsTimedOut) windows=\(report.windows.count)"
            )
            return outcome.message
        }
        var prepared = LayoutOverwrite.prepareStore(
            existing: existingLayout?.windows,
            captured: report.windows,
            unreadBundleIdentifiers: report.timedOutBundleIdentifiers,
            runningBundleIdentifiers: report.runningBundleIdentifiers,
            unseenWindowCountByBundle: report.unseenWindowCountByBundle,
            unseenFramesByBundle: report.unseenFramesByBundle
        )
        guard prepared.shouldSave else {
            layoutLogger.error(
                "Refused store that would replace \(existingCount ?? 0) saved windows with \(report.windows.count)"
            )
            return outcome.message
        }
        if !userInitiated {
            guard acceptingSnapshots, displays.current().key == configuration.key,
                  !deletedKeys.contains(configuration.key)
            else { return "" }
            prepared.windows = protectingPending(prepared.windows, report: report, configurationKey: configuration.key)
        }
        let summary = StoreSummary(
            windowCount: report.windows.count,
            appCount: appCount,
            unresponsiveAppCount: report.appsTimedOut,
            keptWindowCount: prepared.keptWindowCount
        )
        layoutLogger.info(
            "Store windows=\(report.windows.count) apps=\(appCount) appsScanned=\(report.appsScanned) appsTimedOut=\(report.appsTimedOut) kept=\(prepared.keptWindowCount)"
        )
        let layout = SavedLayout(
            version: SavedLayout.currentVersion,
            key: configuration.key,
            savedAt: Date(),
            displays: configuration.displays,
            windows: prepared.windows
        )
        do {
            try store.save(layout)
        } catch {
            return error.localizedDescription
        }
        if userInitiated {
            // An explicit Store supersedes any earlier Restore retry or late-launch
            // watch so old pre-Store frames cannot overwrite the newly saved layout.
            lateRetryTask?.cancel()
            lateRetryTask = nil
            lateRetryKey = nil
            clearPendingLaunchWatch()
            deletedKeys.remove(configuration.key)
        }
        if displays.current().key == configuration.key {
            // Storing during a display wait must not discard the setup before it.
            _ = savePreviousLayoutIfNeeded(previous: snapshot, current: configuration)
            lastSnapshotAt = layout.savedAt
            priorSnapshot = nil
            snapshot = Snapshot(configuration: configuration, windows: layout.windows, capturedAt: layout.savedAt)
            if !coalescer.hasPendingAutomaticWait {
                resumeSnapshots(for: configuration)
            }
        }
        onLayoutsChanged()
        return summary.message
    }

    /// The layout already saved for this display setup, including a legacy file whose
    /// key no longer matches. Nil when nothing is saved. Throws only if the folder cannot be read.
    private func savedLayout(for configuration: DisplayConfiguration) throws -> SavedLayout? {
        LayoutCatalog.layout(for: configuration, in: try store.list())
    }

    /// `announceWhenIdle` is for an explicit Restore. Automatic restore stays quiet when
    /// there is nothing to do, so a display change does not fill the menu with status text.
    /// `trustConfirmed` means the caller just probed Accessibility and it worked, so a
    /// later probe must not turn this Restore into a no-op.
    @discardableResult
    func restoreCurrent(announceWhenIdle: Bool = true, trustConfirmed: Bool = false) async -> String {
        if announceWhenIdle {
            preemptAutomaticRestore()
        }
        var applied = false
        defer {
            if announceWhenIdle {
                manualRestoreActive = false
                let wasWaiting = preemptedWait
                preemptedWait = false
                // A display or wake signal can arrive while a manual Restore is
                // running and before `finishDisplaySuppression` runs (for example,
                // if the Restore returned early or was cancelled while awaiting AX).
                if displayChangePending {
                    displayChangePending = false
                    noteDisplaySignal(.displayChange)
                } else if !applied, !acceptingSnapshots, accessibility.isTrusted {
                    // This Restore ended before moving anything, after it cancelled
                    // the wait or retry that would have resumed snapshots.
                    let current = displays.current()
                    if wasWaiting {
                        let notes = savePreviousLayoutIfNeeded(previous: snapshot, current: current)
                        if !notes.isEmpty { onStatus(notes.joined(separator: " ")) }
                    }
                    resumeSnapshots(for: current)
                }
            }
        }
        guard trustConfirmed || accessibility.isTrusted else {
            return announceWhenIdle ? "Accessibility access is not granted." : ""
        }
        let configuration = displays.current()
        guard !configuration.displays.isEmpty else {
            return announceWhenIdle ? "No displays were found." : ""
        }
        let height = displays.primaryHeight()
        guard height > 0 else {
            return "The primary display size is unavailable."
        }
        let layout: SavedLayout
        do {
            guard let matched = try savedLayout(for: configuration) else {
                return announceWhenIdle ? "No saved layout for this display setup." : ""
            }
            layout = matched
        } catch {
            return error.localizedDescription
        }
        let placed = WindowPlacement.placing(
            layout.windows,
            savedDisplays: layout.displays,
            currentDisplays: configuration.displays,
            visibleFrames: displays.visibleFrames()
        )
        layoutLogger.notice(
            "Restore displays=\(configuration.displays.count) key=\(configuration.key) savedKey=\(layout.key) windows=\(placed.count)"
        )
        lateRetryTask?.cancel()
        lateRetryTask = nil
        lateRetryKey = nil
        clearPendingLaunchWatch()
        acceptingSnapshots = false
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        activityWork?.cancel()
        activityWork = nil
        await acquireAX()
        if Task.isCancelled {
            releaseAX()
            if displays.current().key == configuration.key {
                resumeSnapshots(for: configuration)
            }
            return announceWhenIdle ? MenuStatusLine.couldNotRestore : ""
        }
        let applyGeneration = displayGeneration
        suppressDisplayReaction = true
        let ignored = settings().ignoredBundleIdentifiers
        var report: AXRestoreReport?
        // A manual Restore always moves the windows that are open now, even if the
        // display key flickered; an automatic one waits for the next settled setup.
        let keyChanged = displays.current().key != configuration.key
        let passHeight = displays.primaryHeight()
        let heightForPass = passHeight > 0 ? passHeight : height
        if !Task.isCancelled, announceWhenIdle || !keyChanged, heightForPass > 0 {
            applied = true
            report = await work.restore(
                targets: accessibility.restoreTargets(for: placed, ignoredBundleIdentifiers: ignored),
                saved: placed,
                alreadySettled: [],
                ignoredBundleIdentifiers: ignored,
                primaryHeight: heightForPass,
                expectedLiveFrames: nil
            )
        }
        if keyChanged {
            displayChangePending = true
        }
        releaseAX()
        finishDisplaySuppression(restoredConfigurationKey: configuration.key, generation: applyGeneration)
        if !Task.isCancelled, displays.current().key == configuration.key, !deletedKeys.contains(configuration.key) {
            if preemptedWait {
                _ = savePreviousLayoutIfNeeded(previous: snapshot, current: configuration)
            }
            let capturedAt = Date()
            lastSnapshotAt = capturedAt
            priorSnapshot = nil
            snapshot = Snapshot(configuration: configuration, windows: placed, capturedAt: capturedAt)
        }
        guard let report else { return announceWhenIdle ? "The displays changed. Restore will run again." : "" }
        let pending = LateWindowRetry.windowsToRetry(
            saved: placed,
            matched: report.matchedSaved,
            ignoredBundleIdentifiers: ignored
        )
        // A display change during the apply already armed a new wait; that wait owns what happens next.
        if !pending.isEmpty, displayGeneration == applyGeneration, !deletedKeys.contains(configuration.key) {
            startLateRetries(pending, settled: report.matchedSaved, configurationKey: configuration.key)
        } else if displayGeneration == applyGeneration, displays.current().key == configuration.key {
            resumeSnapshots(for: configuration)
        }
        let summary = RestoreSummary(
            restored: report.summary.restored,
            skipped: report.summary.skipped,
            failed: report.summary.failed,
            unresponsiveAppCount: report.summary.unresponsiveAppCount
        )
        if !announceWhenIdle, summary.restored == 0, summary.failed == 0 {
            return ""
        }
        return summary.message
    }

    /// Windows that were not open yet, or that missed, are tried again about once a
    /// second for `LateWindowRetry.duration`. This runs after Restore has reported, so it
    /// does not hold up the menu, Store, or the next display event. The Accessibility lock
    /// is taken only for each pass. A new restore or a settled change of display setup cancels it.
    private func startLateRetries(_ windows: [WindowRecord], settled initialSettled: [WindowRecord], configurationKey: String) {
        lateRetryTask?.cancel()
        lateRetryKey = configurationKey
        acceptingSnapshots = false
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        let started = Date()
        lateRetryTask = Task { @MainActor in
            var pending = windows
            var settled = initialSettled
            var restored = 0
            while !pending.isEmpty {
                let elapsed = Date().timeIntervalSince(started)
                guard elapsed < self.timing.retryDuration else { break }
                do {
                    try await self.sleep(self.timing.retryInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                // A flicker to another setup skips this pass. A real change cancels
                // the task once the new setup settles.
                guard self.displays.current().key == configurationKey else { continue }
                let height = self.displays.primaryHeight()
                guard height > 0 else { continue }
                let ignored = self.settings().ignoredBundleIdentifiers
                await self.acquireAX()
                guard !Task.isCancelled else {
                    self.releaseAX()
                    return
                }
                guard self.displays.current().key == configurationKey else {
                    self.releaseAX()
                    continue
                }
                let report = await self.work.restore(
                    targets: self.accessibility.restoreTargets(for: pending, ignoredBundleIdentifiers: ignored),
                    saved: pending,
                    alreadySettled: settled,
                    ignoredBundleIdentifiers: ignored,
                    primaryHeight: height,
                    expectedLiveFrames: nil
                )
                self.releaseAX()
                restored += report.summary.restored
                settled.append(contentsOf: report.matchedSaved)
                pending = LateWindowRetry.windowsToRetry(
                    saved: pending,
                    matched: report.matchedSaved,
                    ignoredBundleIdentifiers: ignored
                )
            }
            guard !Task.isCancelled else { return }
            self.lateRetryTask = nil
            self.lateRetryKey = nil
            if restored > 0 {
                self.layoutLogger.notice("Late retry restored=\(restored) stillMissing=\(pending.count)")
                self.onStatus("Restored \(restored) more \(restored == 1 ? "window" : "windows") as \(restored == 1 ? "it" : "they") opened.")
            }
            if !pending.isEmpty {
                self.startPendingLaunchWatch(pending, settled: settled, configurationKey: configurationKey)
            }
            // A pending display decision resumes snapshots itself.
            if !self.coalescer.hasPendingAutomaticWait {
                self.resumeSnapshots(for: self.displays.current())
            }
        }
    }

    private func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// After the 30-second retry, keep the still-missing windows for apps that
    /// were not yet settled until the display setup changes. Each app is restored
    /// once when it opens. Apps are not launched.
    private func startPendingLaunchWatch(
        _ windows: [WindowRecord],
        settled: [WindowRecord],
        configurationKey: String
    ) {
        let settledBundles = Set(settled.map(\.bundleIdentifier))
        let watchable = windows.filter { !settledBundles.contains($0.bundleIdentifier) }
        guard !watchable.isEmpty else {
            clearPendingLaunchWatch()
            return
        }
        clearPendingLaunchWatch()
        pendingRestoreWindows = watchable
        pendingRestoreSettled = settled
        pendingRestoreKey = configurationKey
        let running = Set(
            accessibility.restoreTargets(for: watchable, ignoredBundleIdentifiers: settings().ignoredBundleIdentifiers)
                .map(\.bundleIdentifier)
        )
        let now = monotonicNow()
        for bundle in running.sorted() {
            // An app that opened during the retry is still starting up.
            let launchedAt = recentLaunches[bundle].flatMap { now - $0 < timing.launchWatch ? $0 : nil }
            watchPendingBundle(bundle, configurationKey: configurationKey, launchedAt: launchedAt)
        }
    }

    private func appDidLaunch(bundleIdentifier: String?) {
        guard let bundleIdentifier else { return }
        let now = monotonicNow()
        recentLaunches = recentLaunches.filter { now - $0.value < timing.launchWatch }
        recentLaunches[bundleIdentifier] = now
        guard let key = pendingRestoreKey else { return }
        guard displays.current().key == key else {
            if !coalescer.hasPendingAutomaticWait { clearPendingLaunchWatch() }
            return
        }
        // An app that quit before it was ever restored gets a fresh watch.
        let held = heldPlacements.records.filter { $0.bundleIdentifier == bundleIdentifier }
        if !held.isEmpty, !handledLaunchBundles.contains(bundleIdentifier),
           pendingLaunchTasks[bundleIdentifier] == nil,
           heldPlacements.canRewatch(
               bundleIdentifier,
               runningProcesses: accessibility.restoreTargets(for: held, ignoredBundleIdentifiers: []).count
           ) {
            heldPlacements.release(bundleIdentifier)
            pendingRestoreWindows.append(contentsOf: held)
        }
        watchPendingBundle(bundleIdentifier, configurationKey: key, launchedAt: now)
    }

    private func watchPendingBundle(_ bundle: String, configurationKey: String, launchedAt: TimeInterval?) {
        guard pendingLaunchTasks[bundle] == nil else { return }
        let windows = LateAppLaunchRestore.windowsToRestore(
            launchedBundleIdentifier: bundle,
            pending: pendingRestoreWindows,
            alreadyHandledBundles: handledLaunchBundles
        )
        guard !windows.isEmpty else { return }
        let epoch = pendingEpoch
        pendingLaunchTasks[bundle] = Task { @MainActor in
            await self.restorePendingBundle(
                bundle, windows: windows, configurationKey: configurationKey, launchedAt: launchedAt, epoch: epoch
            )
            if self.pendingEpoch == epoch {
                self.pendingLaunchTasks[bundle] = nil
            }
        }
    }

    /// Waits for one app's windows and moves each once. A newly launched app is
    /// watched for up to `LateAppLaunchRestore.watchDuration`, including for
    /// windows that open after the first. An app that was already running gets
    /// the single check it always had.
    private func restorePendingBundle(
        _ bundle: String,
        windows: [WindowRecord],
        configurationKey: String,
        launchedAt: TimeInterval?,
        epoch: Int
    ) async {
        typealias Look = (report: AXCaptureReport, targets: [ScanCandidate], height: Double)
        var remaining = windows
        var done: [WindowRecord] = []
        var left: [WindowRecord] = []
        let started = launchedAt ?? monotonicNow()
        var quietSince = started

        func isCurrent() -> Bool { !Task.isCancelled && pendingEpoch == epoch }
        func canKeepWatching() -> Bool { launchedAt != nil && monotonicNow() - started < timing.launchWatch }
        func userIsUsing() -> Bool {
            noteInput()
            if let used = lastUse[bundle], used > quietSince { return true }
            return false
        }
        func finish(final: Bool) {
            guard isCurrent() else { return }
            pendingRestoreWindows.removeAll { $0.bundleIdentifier == bundle }
            if final || !done.isEmpty { handledLaunchBundles.insert(bundle) }
            pendingRestoreSettled.append(contentsOf: done.filter { !pendingRestoreSettled.contains($0) })
            heldPlacements.hold(left + remaining, released: done)
        }
        var handledFrames: [WMRect] = []
        /// Live windows not handled in an earlier round, or nil when a handled
        /// window can no longer be told apart from a new one.
        func fresh(_ live: [WindowRecord]) -> [WindowRecord]? {
            var open = live
            for frame in handledFrames {
                guard let found = open.firstIndex(where: {
                    !LateAppLaunchRestore.userHasPlaced(firstSeen: frame, current: $0.frame)
                }) else { return nil }
                open.remove(at: found)
            }
            return open
        }
        func newWindows(in live: [WindowRecord]) -> [WindowMatch] {
            guard let open = fresh(live) else { return [] }
            let ignored = settings().ignoredBundleIdentifiers
            guard !handledFrames.isEmpty else {
                return WindowMatcher.match(saved: remaining, live: open, ignoredBundleIdentifiers: ignored)
            }
            // Later rounds compare order among the windows still unclaimed.
            let ranked = remaining.sorted { $0.windowIndex < $1.windowIndex }
            let rankedLive = WindowBundleIndex.reindexing(open)
            return WindowMatcher.match(
                saved: WindowBundleIndex.reindexing(ranked), live: rankedLive, ignoredBundleIdentifiers: ignored
            ).map { WindowMatch(saved: ranked[$0.saved.windowIndex], live: open[$0.live.windowIndex]) }
        }
        /// Reads this app's windows. Nil when the watch is over.
        func look() async -> Look? {
            while isCurrent(), displays.current().key != configurationKey {
                guard coalescer.hasPendingAutomaticWait else { return nil }
                do { try await sleep(timing.launchPoll) } catch { return nil }
            }
            guard isCurrent() else { return nil }
            let height = displays.primaryHeight()
            guard height > 0 else { return nil }
            await acquireAX()
            defer { releaseAX() }
            guard isCurrent(), displays.current().key == configurationKey else { return nil }
            let targets = accessibility.restoreTargets(
                for: windows, ignoredBundleIdentifiers: settings().ignoredBundleIdentifiers
            )
            let report = await work.capture(targets: targets, primaryHeight: height, trace: .snapshot)
            noteInput()
            return isCurrent() ? (report, targets, height) : nil
        }

        do { try await sleep(timing.launchDelay) } catch { return }
        while !remaining.isEmpty {
            var first: [WindowRecord] = []
            var later: Look
            while true {
                let checkedAt = monotonicNow()
                guard let seen = await look() else { return finish(final: false) }
                if !seen.report.windows.isEmpty, fresh(seen.report.windows) == nil { return finish(final: true) }
                if !newWindows(in: seen.report.windows).isEmpty {
                    first = seen.report.windows
                    do { try await sleep(timing.launchSettle) } catch { return }
                    guard let again = await look() else { return finish(final: true) }
                    if !newWindows(in: again.report.windows).isEmpty {
                        later = again
                        break
                    }
                    // The window closed again, as a splash screen does.
                } else if !seen.report.timedOutBundleIdentifiers.contains(bundle) {
                    if !seen.report.windows.isEmpty, done.isEmpty, left.isEmpty {
                        return finish(final: true)
                    }
                    // A timed-out read says nothing about whether a window was already up.
                    quietSince = checkedAt
                }
                guard !seen.targets.isEmpty, canKeepWatching() else { return finish(final: false) }
                do { try await sleep(timing.launchPoll) } catch { return }
            }
            if userIsUsing() { return finish(final: true) }

            let live = later.report.windows
            var movable: [WindowRecord] = []
            var expected: [Int: WMRect] = [:]
            for match in newWindows(in: live) {
                guard let earlier = LateAppLaunchRestore.earlierRead(of: match.live, in: first, now: live) else {
                    continue
                }
                remaining.removeAll { $0 == match.saved }
                if LateAppLaunchRestore.userHasPlaced(firstSeen: earlier.frame, current: match.live.frame) {
                    handledFrames.append(match.live.frame)
                    // Without input this is the app placing itself.
                    if let used = lastUse[bundle], used > started {
                        done.append(match.saved)
                    } else {
                        left.append(match.saved)
                    }
                } else {
                    movable.append(match.saved)
                    expected[match.live.windowIndex] = match.live.frame
                }
            }
            if !movable.isEmpty {
                await acquireAX()
                guard isCurrent() else {
                    releaseAX()
                    return
                }
                guard displays.current().key == configurationKey, !userIsUsing() else {
                    releaseAX()
                    left += movable
                    return finish(final: true)
                }
                let report = await work.restore(
                    targets: later.targets,
                    saved: movable,
                    alreadySettled: [],
                    ignoredBundleIdentifiers: settings().ignoredBundleIdentifiers,
                    primaryHeight: later.height,
                    expectedLiveFrames: expected
                )
                releaseAX()
                guard isCurrent() else { return }
                let restored = report.summary.restored
                done += report.matchedSaved
                left += movable.filter { !report.matchedSaved.contains($0) }
                handledFrames += report.matchedSaved.map(\.frame)
                pendingRestoreSettled.append(contentsOf: report.matchedSaved)
                pendingRestoreWindows.removeAll { report.matchedSaved.contains($0) }
                if restored > 0 {
                    layoutLogger.notice(
                        "Late launch restored=\(restored) bundle=\(bundle) stillMissing=\(pendingRestoreWindows.count)"
                    )
                    onStatus("Restored \(restored) more \(restored == 1 ? "window" : "windows") as \(restored == 1 ? "it" : "they") opened.")
                }
            }
            // After a missed move the handled windows cannot be told apart reliably.
            guard canKeepWatching(), handledFrames.count == done.count + left.count else { break }
            quietSince = monotonicNow()
            if !remaining.isEmpty {
                do { try await sleep(timing.launchPoll) } catch { return }
            }
        }
        finish(final: true)
    }

    /// Remembers the latest input and drag that arrived while `bundle` was frontmost.
    private func noteInput(in bundle: String? = nil) {
        let input = system.userInput()
        guard let front = bundle ?? input.frontmostBundleIdentifier else { return }
        let now = monotonicNow()
        let usedAt = now - input.secondsSinceInput
        if LateAppLaunchRestore.userMayBeUsing(
            bundleIdentifier: front,
            frontmostBundleIdentifier: front,
            secondsSinceInput: input.secondsSinceInput,
            secondsSinceWindowMayHaveAppeared: now - frontSince
        ) {
            lastUse[front] = max(lastUse[front] ?? 0, usedAt)
        }
        let draggedAt = now - input.secondsSinceDrag
        if draggedAt > frontSince {
            lastDrag[front] = max(lastDrag[front] ?? 0, draggedAt)
        }
    }

    /// Replaces live frames of windows that were not restored with their saved frames.
    private func protectingPending(
        _ windows: [WindowRecord],
        report: AXCaptureReport,
        configurationKey: String
    ) -> [WindowRecord] {
        guard pendingRestoreKey == configurationKey else { return windows }
        var result = SnapshotMerge.preservingPending(
            snapshot: windows,
            pending: pendingRestoreWindows,
            settled: pendingRestoreSettled
        )
        if !heldPlacements.isEmpty {
            noteInput()
            let running = Set(
                accessibility.restoreTargets(for: heldPlacements.records, ignoredBundleIdentifiers: [])
                    .map(\.bundleIdentifier)
            )
            heldPlacements.observe(
                captured: report.windows,
                running: running,
                unread: report.timedOutBundleIdentifiers,
                evidence: HeldPlacements.Evidence(
                    now: monotonicNow(), settle: timing.holdSettle, lastDrag: lastDrag, lastUse: lastUse
                )
            )
            result = heldPlacements.protecting(result, captured: report.windows)
        }
        return result
    }

    private func clearPendingLaunchWatch() {
        pendingEpoch += 1
        for task in pendingLaunchTasks.values { task.cancel() }
        pendingLaunchTasks = [:]
        pendingRestoreWindows = []
        pendingRestoreSettled = []
        pendingRestoreKey = nil
        handledLaunchBundles = []
        heldPlacements.removeAll()
    }

    func noteUserActivity() {
        if let front = system.userInput().frontmostBundleIdentifier, heldPlacements.awaitsFirstSight(front) {
            // Record where a newly shown window opened before the user moves it.
            lastSnapshotAt = nil
        }
        guard acceptingSnapshots, accessibility.isTrusted else { return }
        activityWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let coordinator = self else { return }
            MainActor.assumeIsolated {
                coordinator.refreshSnapshot()
            }
        }
        activityWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.activityDelay, execute: work)
    }

    /// Called on every display or wake signal, before anything else reacts to it.
    private func noteDisturbance() {
        if displays.isDisturbed(), !displaysDisturbed {
            displaysDisturbed = true
            layoutLogger.notice("Displays went away or the stand-in screen appeared")
        }
        guard displaysDisturbed else { return }
        // A snapshot taken in the last moments may hold windows that macOS has squeezed
        // onto the stand-in screen, or is still putting back. Use the one before it,
        // or mark it ineligible to overwrite the saved file if no earlier snapshot exists.
        if let snapshot, !SnapshotSchedule.isSettled(capturedAt: snapshot.capturedAt, now: Date()) {
            if let priorSnapshot, priorSnapshot.configuration.key == snapshot.configuration.key {
                layoutLogger.notice("Dropped a snapshot taken as the displays changed")
                self.snapshot = priorSnapshot
                self.priorSnapshot = nil
            } else if snapshot.maySaveBeforeChange {
                layoutLogger.notice("Marked an unsettled snapshot ineligible to save before display change")
                self.snapshot?.maySaveBeforeChange = false
                self.priorSnapshot = nil
            }
        }
    }

    private func screenParametersChanged() {
        noteDisturbance()
        guard !suppressDisplayReaction else {
            displayChangePending = true
            acceptingSnapshots = false
            snapshotTimer?.invalidate()
            snapshotTimer = nil
            return
        }
        noteDisplaySignal(.displayChange)
    }

    /// Stop the quiet timer and any automatic restore that is holding Accessibility.
    /// A manual Restore then moves the current setup immediately. If a missing
    /// display reconnects afterward, its display-change event still restores the
    /// fuller layout without re-arming a subset wait that would cancel late retries.
    private func preemptAutomaticRestore() {
        preemptedWait = coalescer.hasPendingAutomaticWait || coalescer.isRestoring
        manualRestoreActive = true
        automaticEpoch += 1
        screenWork?.cancel()
        screenWork = nil
        dragWatch?.invalidate()
        dragWatch = nil
        displayTask?.cancel()
        lateRetryTask?.cancel()
        lateRetryTask = nil
        lateRetryKey = nil
        clearPendingLaunchWatch()
        displayGeneration += 1
        clearWakeBaseline()
        coalescer.beginManualRestore()
    }

    private func noteDisplaySignal(_ signal: DisplayRestoreCoalescer.Signal) {
        noteDisturbance()
        if manualRestoreActive {
            displayChangePending = true
            return
        }
        if signal.waitsForMissingDisplays, !wakeBaselineReady {
            let layouts = (try? savedLayouts()) ?? []
            let baselineDisplays = LaunchDisplayBaseline.displays(
                snapshotDisplays: snapshot?.configuration.displays,
                savedLayoutsNewestFirst: layouts
            )
            if !baselineDisplays.isEmpty {
                let baseline = DisplayConfiguration(displays: baselineDisplays)
                wakeBaselineTokens = LaunchDisplayBaseline.tokens(from: baselineDisplays)
                wakeBaselineHasLayout = hasSavedLayout(for: baseline)
                wakeBaselineReady = true
                layoutLogger.info(
                    "Pre-wake setup displays=\(self.wakeBaselineTokens.count) hasLayout=\(self.wakeBaselineHasLayout)"
                )
            }
        }
        let name = signal.logName
        switch coalescer.note(signal, at: monotonicNow()) {
        case .arm(let generation):
            layoutLogger.notice(
                "Observed \(name) armed generation=\(generation)"
            )
            beginQuietWait(generation: generation)
        case .coalesced(let generation):
            layoutLogger.info(
                "Observed \(name) coalesced generation=\(generation)"
            )
        }
    }

    /// A layout apply finished. A display key that changed during the apply gets
    /// one more quiet wait. The same key does not restore again.
    private func finishDisplaySuppression(restoredConfigurationKey: String, generation: Int) {
        guard self.displayGeneration == generation else {
            // A newer quiet wait owns the next decision. Drop this apply's
            // suppression so later display events still reach that wait.
            // A manual Restore that superseded this apply keeps its own suppression.
            if !manualRestoreActive {
                suppressDisplayReaction = false
                displayChangePending = false
            }
            return
        }
        suppressDisplayReaction = false
        let pending = displayChangePending
        displayChangePending = false
        let current = displays.current()
        // Empty means the displays have not come back yet, so keep waiting.
        // The same key is not a second restore.
        let keyChanged = pending
            && (current.displays.isEmpty || current.key != restoredConfigurationKey || displaysDisturbed)
        var armedFollowUp = false
        if keyChanged {
            switch coalescer.note(.displayChange, at: monotonicNow()) {
            case .arm(let quietGeneration):
                beginQuietWait(generation: quietGeneration)
                armedFollowUp = true
            case .coalesced:
                break
            }
        } else {
            coalescer.cancelFollowUp()
        }
        if !armedFollowUp {
            switch coalescer.restoreFinished() {
            case .arm(let quietGeneration):
                beginQuietWait(generation: quietGeneration)
                armedFollowUp = true
            case .idle:
                break
            }
        }
        if !armedFollowUp, !keyChanged, !acceptingSnapshots, lateRetryTask == nil {
            resumeSnapshots(for: current)
        }
    }

    private func beginQuietWait(generation: Int) {
        acceptingSnapshots = false
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        activityWork?.cancel()
        activityWork = nil
        dragWatch?.invalidate()
        dragWatch = nil
        screenWork?.cancel()
        let epoch = automaticEpoch
        displayGeneration += 1
        let work = DispatchWorkItem { [weak self] in
            guard let coordinator = self else { return }
            MainActor.assumeIsolated {
                guard coordinator.automaticEpoch == epoch, !coordinator.manualRestoreActive else { return }
                coordinator.commitSettledConfiguration(generation: generation)
            }
        }
        screenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.debounce, execute: work)
    }

    private func commitSettledConfiguration(generation: Int) {
        guard coalescer.accepts(generation) else { return }
        let newConfiguration = displays.current()
        let previous = snapshot
        if displays.isDisturbed() { displaysDisturbed = true }
        let settledOnRealDisplays = !newConfiguration.displays.isEmpty
        // The same setup coming back after the screens went away still needs a restore.
        let keyChanged = previous?.configuration.key != newConfiguration.key
            || (displaysDisturbed && settledOnRealDisplays)
        let autoRestore = settings().autoRestore
        let currentTokens = newConfiguration.displays.map { DisplayIdentity.token(for: $0) }
        let preWakeTokens: [String]
        let preWakeHasLayout: Bool
        if wakeBaselineReady {
            preWakeTokens = wakeBaselineTokens
            preWakeHasLayout = wakeBaselineHasLayout
        } else {
            let layouts = (try? savedLayouts()) ?? []
            let baselineDisplays = LaunchDisplayBaseline.displays(
                snapshotDisplays: previous?.configuration.displays,
                savedLayoutsNewestFirst: layouts
            )
            preWakeTokens = LaunchDisplayBaseline.tokens(from: baselineDisplays)
            preWakeHasLayout = !baselineDisplays.isEmpty
                && hasSavedLayout(for: DisplayConfiguration(displays: baselineDisplays))
        }
        let decision = coalescer.evaluate(
            generation,
            DisplayRestoreCoalescer.Probe(
                autoRestore: autoRestore,
                displayKey: newConfiguration.displays.isEmpty ? nil : newConfiguration.key,
                hasSavedLayout: autoRestore && hasSavedLayout(for: newConfiguration),
                dragInProgress: PointerDrag.isInProgress(pressedMouseButtons: system.pressedMouseButtons),
                keyChanged: keyChanged,
                now: monotonicNow(),
                currentDisplayTokens: currentTokens,
                preWakeDisplayTokens: preWakeTokens,
                preWakeHasSavedLayout: preWakeHasLayout
            )
        )
        logDecision(decision)
        switch decision {
        case .waitForDisplays(let generation):
            beginQuietWait(generation: generation)
        case .deferUntilDragEnds(let generation):
            watchForDragEnd(generation: generation)
        case .skip:
            clearWakeBaseline()
            if settledOnRealDisplays { displaysDisturbed = false }
            if keyChanged {
                cancelRestoreRetriesBecauseDisplayKeyChanged()
            }
            let notes = savePreviousLayoutIfNeeded(previous: previous, current: newConfiguration)
            if !notes.isEmpty {
                onStatus(notes.joined(separator: " "))
            }
            resumeSnapshots(for: newConfiguration)
        case .restore:
            cancelRestoreRetriesBecauseDisplayKeyChanged()
            clearWakeBaseline()
            displaysDisturbed = false
            // The same setup is back. Write where the windows were just before it went
            // away, so the restore uses those positions and not an older saved file.
            _ = savePreviousLayoutIfNeeded(previous: previous, current: newConfiguration, sameSetup: true)
            let notes = savePreviousLayoutIfNeeded(previous: previous, current: newConfiguration)
            if !notes.isEmpty {
                onStatus(notes.joined(separator: " "))
            }
            startSettledRestore(configuration: newConfiguration, notes: notes)
        }
    }

    private func logDecision(_ decision: DisplayRestoreCoalescer.Decision) {
        let action: String
        switch decision {
        case .restore(let key, let generation):
            action = "restore key=\(key) generation=\(generation)"
        case .deferUntilDragEnds(let generation):
            action = "defer generation=\(generation)"
        case .waitForDisplays(let generation):
            action = "wait generation=\(generation)"
        case .skip:
            action = "skip"
        }
        let reason = coalescer.lastDecisionReason.description
        layoutLogger.notice(
            "Decision \(action) reason=\(reason)"
        )
    }

    private func clearWakeBaseline() {
        wakeBaselineReady = false
        wakeBaselineTokens = []
        wakeBaselineHasLayout = false
    }

    private func watchForDragEnd(generation: Int) {
        dragWatch?.invalidate()
        let timer = Timer(timeInterval: timing.dragRecheck, repeats: true) { [weak self] timer in
            guard let coordinator = self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                guard coordinator.coalescer.accepts(generation) else {
                    timer.invalidate()
                    if coordinator.dragWatch === timer {
                        coordinator.dragWatch = nil
                    }
                    return
                }
                guard !PointerDrag.isInProgress(pressedMouseButtons: coordinator.system.pressedMouseButtons) else { return }
                timer.invalidate()
                coordinator.dragWatch = nil
                coordinator.commitSettledConfiguration(generation: generation)
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        dragWatch = timer
    }

    private func startSettledRestore(configuration: DisplayConfiguration, notes: [String]) {
        displayGeneration += 1
        let generation = displayGeneration
        let epoch = automaticEpoch
        displayTask?.cancel()
        displayTask = Task { @MainActor in
            defer {
                if self.displayGeneration == generation {
                    self.displayTask = nil
                }
            }
            guard self.automaticEpoch == epoch, !self.manualRestoreActive else { return }
            let message = await self.restoreCurrent(announceWhenIdle: false)
            if self.coalescer.isRestoring, self.automaticEpoch == epoch, self.displayGeneration == generation {
                // The restore returned before it moved anything (Accessibility not granted
                // yet, no screens ready, nothing saved). Release it so later signals count.
                layoutLogger.notice("Restore did not start: \(message)")
                if self.displays.isDisturbed() { self.displaysDisturbed = true }
                switch self.coalescer.restoreAborted() {
                case .arm(let quietGeneration):
                    self.beginQuietWait(generation: quietGeneration)
                    return
                case .idle:
                    break
                }
            }
            guard !Task.isCancelled, self.automaticEpoch == epoch, self.displayGeneration == generation else { return }
            if !message.isEmpty {
                let combined = (notes + [message]).joined(separator: " ")
                self.onStatus(combined)
            }
            guard !Task.isCancelled, self.displayGeneration == generation else { return }
            guard self.displays.current().key == configuration.key else {
                self.screenParametersChanged()
                return
            }
            if self.lateRetryTask == nil {
                self.resumeSnapshots(for: configuration)
            }
        }
    }

    private func cancelRestoreRetriesBecauseDisplayKeyChanged() {
        guard LateRetryCancel.shouldCancel(newRestoreStarting: false, displayKeyChanged: true) else { return }
        lateRetryTask?.cancel()
        lateRetryTask = nil
        lateRetryKey = nil
        clearPendingLaunchWatch()
    }

    private func resumeSnapshots(for configuration: DisplayConfiguration) {
        guard SnapshotRestoreGate.shouldAcceptSnapshots(
            restoreInFlight: suppressDisplayReaction || manualRestoreActive,
            lateRetryRunning: lateRetryTask != nil
        ) else { return }
        acceptingSnapshots = true
        if snapshot?.configuration.key != configuration.key {
            refreshSnapshot()
        }
        startSnapshotTimer()
    }

    /// Windows already saved for this display setup, including a legacy file the catalog
    /// still matches. A store that cannot be read is treated as present so the restore
    /// path can report the error instead of looking like an empty setup.
    private func hasSavedLayout(for configuration: DisplayConfiguration) -> Bool {
        guard !configuration.displays.isEmpty else { return false }
        do {
            return try savedLayout(for: configuration) != nil
        } catch {
            layoutLogger.error(
                "Could not read saved layouts before auto-restore: \(error.localizedDescription)"
            )
            return true
        }
    }

    private func savePreviousLayoutIfNeeded(
        previous: Snapshot?,
        current: DisplayConfiguration,
        sameSetup: Bool = false
    ) -> [String] {
        guard settings().saveBeforeDisplayChange,
              let previous,
              previous.maySaveBeforeChange,
              !deletedKeys.contains(previous.configuration.key),
              !previous.configuration.displays.isEmpty,
              (previous.configuration.key == current.key) == sameSetup
        else {
            return []
        }
        let layouts = (try? store.list()) ?? []
        let existing = LayoutCatalog.layout(for: previous.configuration, in: layouts)
        let prepared = LayoutOverwrite.prepareStore(
            existing: existing?.windows,
            captured: previous.windows
        )
        guard prepared.shouldSave else {
            return []
        }
        let layout = SavedLayout(
            version: SavedLayout.currentVersion,
            key: previous.configuration.key,
            savedAt: previous.capturedAt,
            displays: previous.configuration.displays,
            windows: prepared.windows
        )
        do {
            try store.save(layout)
            onLayoutsChanged()
            return ["Saved the previous display setup."]
        } catch {
            return ["Could not save the previous display setup."]
        }
    }

    private func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private func refreshSnapshot() {
        guard acceptingSnapshots, accessibility.isTrusted, snapshotTask == nil else { return }
        guard SnapshotSchedule.shouldCapture(lastCapture: lastSnapshotAt, now: Date(), minimumGap: timing.snapshotGap) else { return }
        snapshotTask = Task { @MainActor in
            defer { self.snapshotTask = nil }
            await self.writeSnapshot()
        }
    }

    private func writeSnapshot() async {
        guard acceptingSnapshots, accessibility.isTrusted else { return }
        await acquireAX()
        defer { releaseAX() }
        guard acceptingSnapshots else { return }
        let configuration = displays.current()
        guard !configuration.displays.isEmpty, !deletedKeys.contains(configuration.key) else { return }
        let height = displays.primaryHeight()
        guard height > 0 else { return }
        let targets = accessibility.scanTargets(ignoredBundleIdentifiers: settings().ignoredBundleIdentifiers)
        let report = await work.capture(targets: targets, primaryHeight: height, trace: .snapshot)
        guard acceptingSnapshots, displays.current().key == configuration.key,
              !deletedKeys.contains(configuration.key)
        else { return }
        let outcome = StoreOutcome.make(
            windowCount: report.windows.count,
            appCount: Set(report.windows.map(\.bundleIdentifier)).count,
            appsScanned: report.appsScanned,
            appsTimedOut: report.appsTimedOut
        )
        guard outcome.shouldSave else { return }
        var base: [WindowRecord]?
        if let previous = snapshot, previous.configuration.key == configuration.key {
            base = previous.windows
        } else if let saved = try? savedLayout(for: configuration) {
            // No restore seeded this setup, for example with Auto-Restore off.
            // Start from the saved layout so windows on other Spaces survive.
            base = WindowPlacement.placing(
                saved.windows,
                savedDisplays: saved.displays,
                currentDisplays: configuration.displays,
                visibleFrames: displays.visibleFrames()
            )
        }
        var windows: [WindowRecord]
        if let base {
            windows = SnapshotMerge.merging(
                saved: base,
                captured: report.windows,
                runningBundleIdentifiers: report.runningBundleIdentifiers,
                unreadBundleIdentifiers: report.timedOutBundleIdentifiers,
                unseenWindowCountByBundle: report.unseenWindowCountByBundle,
                unseenFramesByBundle: report.unseenFramesByBundle
            )
        } else {
            windows = report.windows
        }
        windows = protectingPending(windows, report: report, configurationKey: configuration.key)
        let capturedAt = Date()
        lastSnapshotAt = capturedAt
        if let previous = snapshot, previous.configuration.key == configuration.key {
            priorSnapshot = previous
        } else {
            priorSnapshot = nil
        }
        snapshot = Snapshot(configuration: configuration, windows: windows, capturedAt: capturedAt)
    }

    private func startSnapshotTimer() {
        snapshotTimer?.invalidate()
        snapshotTimer = Timer.scheduledTimer(withTimeInterval: timing.snapshotBackstop, repeats: true) { [weak self] _ in
            guard let coordinator = self else { return }
            MainActor.assumeIsolated {
                coordinator.refreshSnapshot()
            }
        }
    }

    private func startPeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: timing.periodicSaveInterval, repeats: true) { [weak self] _ in
            guard let coordinator = self else { return }
            MainActor.assumeIsolated {
                coordinator.periodicSave()
            }
        }
    }

    private func periodicSave() {
        guard acceptingSnapshots, settings().periodicAutoSave else { return }
        Task { @MainActor in
            let message = await self.storeCurrent(userInitiated: false)
            if !message.isEmpty {
                self.onStatus(message)
            }
        }
    }

    private func acquireAX() async {
        if !axLock {
            axLock = true
            accessibility.beginWindowWork()
            return
        }
        await withCheckedContinuation { continuation in
            axWaiters.append(continuation)
        }
    }

    private func releaseAX() {
        if axWaiters.isEmpty {
            axLock = false
            accessibility.endWindowWork()
            return
        }
        let next = axWaiters.removeFirst()
        next.resume()
    }
}
