import Foundation

public enum AppActivationKind: Equatable, Sendable {
    case regular
    case accessory
    case prohibited
    case unknown
}

public struct ScanCandidate: Equatable, Sendable {
    public var processIdentifier: Int32
    public var bundleIdentifier: String
    public var isHidden: Bool
    public var isTerminated: Bool
    public var activationPolicy: AppActivationKind

    public init(
        processIdentifier: Int32,
        bundleIdentifier: String,
        isHidden: Bool,
        isTerminated: Bool,
        activationPolicy: AppActivationKind
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.isHidden = isHidden
        self.isTerminated = isTerminated
        self.activationPolicy = activationPolicy
    }
}

public enum WindowScanFilter {
    public static func shouldScan(
        _ candidate: ScanCandidate,
        ignoredBundleIdentifiers: Set<String>,
        ownBundleIdentifier: String = WindowMinderIdentity.bundleIdentifier,
        includeHidden: Bool = false
    ) -> Bool {
        guard candidate.processIdentifier > 0 else { return false }
        guard !candidate.isTerminated else { return false }
        if !includeHidden, candidate.isHidden { return false }
        guard candidate.activationPolicy == .regular else { return false }
        let bundle = candidate.bundleIdentifier
        guard !bundle.isEmpty else { return false }
        if bundle == ownBundleIdentifier { return false }
        if ignoredBundleIdentifiers.contains(bundle) { return false }
        return true
    }

    /// Every regular process of a wanted bundle. Hidden, accessory, and ignored apps
    /// are already dropped. Two processes that share a bundle identifier are both scanned.
    public static func appsToScan(
        _ candidates: [ScanCandidate],
        ignoredBundleIdentifiers: Set<String>,
        ownBundleIdentifier: String = WindowMinderIdentity.bundleIdentifier,
        includeHidden: Bool = false
    ) -> [ScanCandidate] {
        candidates.filter {
            shouldScan(
                $0,
                ignoredBundleIdentifiers: ignoredBundleIdentifiers,
                ownBundleIdentifier: ownBundleIdentifier,
                includeHidden: includeHidden
            )
        }
    }

    /// Running apps that have at least one saved window to restore.
    /// Hidden apps (`Cmd+H`) stay included so their windows are moved instead of
    /// spinning in late retries; unrelated running apps are excluded so Restore
    /// never queries them or toggles their `AXEnhancedUserInterface`.
    public static func appsToRestore(
        _ candidates: [ScanCandidate],
        saved: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        ownBundleIdentifier: String = WindowMinderIdentity.bundleIdentifier
    ) -> [ScanCandidate] {
        let wantedBundles = Set(saved.map(\.bundleIdentifier).filter { !$0.isEmpty })
        guard !wantedBundles.isEmpty else { return [] }
        return appsToScan(
            candidates,
            ignoredBundleIdentifiers: ignoredBundleIdentifiers,
            ownBundleIdentifier: ownBundleIdentifier,
            includeHidden: true
        ).filter { wantedBundles.contains($0.bundleIdentifier) }
    }
}

public enum SnapshotSchedule {
    /// How long a display setup can sit still before another snapshot.
    public static let backstopInterval: TimeInterval = 12
    /// Wait for the frontmost app to settle before reading its windows.
    public static let activityDelay: TimeInterval = 0.8
    /// Ignore a new request that arrives while the last snapshot is still fresh.
    public static let minimumGap: TimeInterval = 4

    /// A snapshot this young when the displays start changing may already hold
    /// windows that macOS has squeezed onto the stand-in screen. The one before it is used.
    public static let settleInterval: TimeInterval = 2

    public static func isSettled(capturedAt: Date, now: Date, settleInterval: TimeInterval = settleInterval) -> Bool {
        now.timeIntervalSince(capturedAt) >= settleInterval
    }

    public static func shouldCapture(lastCapture: Date?, now: Date, minimumGap: TimeInterval = minimumGap) -> Bool {
        guard let lastCapture else { return true }
        return now.timeIntervalSince(lastCapture) >= minimumGap
    }
}

public enum WindowScanPlan {
    /// Background snapshots abandon unresponsive apps instead of stalling the scan.
    public static let messagingTimeoutSeconds: Double = 0.25
    /// Store and Restore wait longer. Safari, Mail, Photos, and Messages often take
    /// more than a quarter second to answer, and longer still right after a wake or
    /// a display change. A move that times out leaves the window where macOS put it.
    public static let interactiveTimeoutSeconds: Double = 1.5
    public static let maxConcurrentApps: Int = 4

    public static func timeout(interactive: Bool) -> Double {
        interactive ? interactiveTimeoutSeconds : messagingTimeoutSeconds
    }

    /// Bounded waves. Each wave is at most `limit` apps, and the waves cover every app once.
    public static func waveSizes(appCount: Int, limit: Int = maxConcurrentApps) -> [Int] {
        guard appCount > 0, limit > 0 else { return [] }
        var sizes: [Int] = []
        var remaining = appCount
        while remaining > 0 {
            let count = min(limit, remaining)
            sizes.append(count)
            remaining -= count
        }
        return sizes
    }
}

public struct ScannedWindowAttributes: Equatable, Sendable {
    public var role: String?
    public var subrole: String?
    public var title: String
    public var frame: WMRect?
    public var minimized: Bool
    public var fullscreen: Bool

    public init(
        role: String?,
        subrole: String?,
        title: String,
        frame: WMRect?,
        minimized: Bool,
        fullscreen: Bool
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.frame = frame
        self.minimized = minimized
        self.fullscreen = fullscreen
    }
}

public struct ClassifiedWindow: Equatable, Sendable {
    public var attributes: ScannedWindowAttributes
    /// Index among standard windows, including minimized ones that are not stored.
    public var windowIndex: Int?
    public var includeInStore: Bool
    public var includeInRestore: Bool

    public init(
        attributes: ScannedWindowAttributes,
        windowIndex: Int?,
        includeInStore: Bool,
        includeInRestore: Bool
    ) {
        self.attributes = attributes
        self.windowIndex = windowIndex
        self.includeInStore = includeInStore
        self.includeInRestore = includeInRestore
    }
}

public enum WindowCaptureRules {
    public static let standardSubrole = "AXStandardWindow"
    public static let windowRole = "AXWindow"

    public static func isStandardWindow(role: String?, subrole: String?) -> Bool {
        if let subrole, !subrole.isEmpty {
            return subrole == standardSubrole
        }
        return role == windowRole
    }

    /// Standard windows keep a stable index. Minimized windows are stored with
    /// `minimized == true` so a later Restore leaves them in the Dock.
    /// Restore still sees them so a saved visible window can be un-minimized.
    public static func classify(_ windows: [ScannedWindowAttributes]) -> [ClassifiedWindow] {
        var index = 0
        return windows.map { window in
            let standard = isStandardWindow(role: window.role, subrole: window.subrole)
            let assigned = standard ? index : nil
            if standard { index += 1 }
            let includeInStore = standard && window.frame != nil
            let includeInRestore = standard && (window.frame != nil || window.minimized)
            return ClassifiedWindow(
                attributes: window,
                windowIndex: assigned,
                includeInStore: includeInStore,
                includeInRestore: includeInRestore
            )
        }
    }
}

public enum FrameWriteStep: String, Equatable, Sendable {
    case position
    case size
}

public enum RestoreFramePlan {
    /// Position, then size, then position again. Accessibility often clamps size to the
    /// screen the window is currently on, so the second position lands the final origin.
    public static let writeOrder: [FrameWriteStep] = [.position, .size, .position]
    /// Extra write passes when the read-back frame is not where it was sent.
    public static let maxCorrectionPasses = 2
    /// Points of slack when comparing the read-back frame with the target.
    public static let tolerance: Double = 2
    /// Exiting native fullscreen triggers a Space animation during which
    /// Accessibility ignores frame writes. Poll briefly until the transition finishes.
    public static let fullscreenExitPollInterval: TimeInterval = 0.05
    public static let fullscreenExitTimeout: TimeInterval = 1.0
    /// Unminimizing also animates briefly before accepting frame updates cleanly.
    public static let unminimizePollInterval: TimeInterval = 0.03
    public static let unminimizeTimeout: TimeInterval = 0.3

    public enum Landing: Equatable, Sendable {
        /// Origin and size match.
        case exact
        /// Origin matches. The app kept its own size (a minimum or fixed size).
        case positionOnly
        /// The window is not where it was sent.
        case missed
    }

    /// Compares the frame read back after a move with the frame that was written.
    /// Both are in the same coordinate space.
    public static func landing(target: WMRect, actual: WMRect?, tolerance: Double = tolerance) -> Landing {
        guard let actual else { return .missed }
        let originOK = abs(actual.x - target.x) <= tolerance && abs(actual.y - target.y) <= tolerance
        guard originOK else { return .missed }
        let sizeOK = abs(actual.width - target.width) <= tolerance && abs(actual.height - target.height) <= tolerance
        return sizeOK ? .exact : .positionOnly
    }

    public enum Action: Equatable, Sendable {
        case skipMinimized
        case move(exitFullscreen: Bool, unminimize: Bool)
    }

    public static func action(
        savedMinimized: Bool,
        liveMinimized: Bool,
        liveFullscreen: Bool
    ) -> Action {
        if savedMinimized {
            return .skipMinimized
        }
        return .move(exitFullscreen: liveFullscreen, unminimize: liveMinimized)
    }
}

enum CountNoun {
    static func phrase(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }
}

public struct StoreSummary: Equatable, Sendable {
    public var windowCount: Int
    public var appCount: Int
    public var unresponsiveAppCount: Int
    public var keptWindowCount: Int

    public init(
        windowCount: Int,
        appCount: Int,
        unresponsiveAppCount: Int,
        keptWindowCount: Int = 0
    ) {
        self.windowCount = windowCount
        self.appCount = appCount
        self.unresponsiveAppCount = unresponsiveAppCount
        self.keptWindowCount = keptWindowCount
    }

    public var message: String {
        let windows = CountNoun.phrase(windowCount, singular: "window", plural: "windows")
        let apps = CountNoun.phrase(appCount, singular: "app", plural: "apps")
        var text = "Stored \(windows) from \(apps)"
        if unresponsiveAppCount > 0 {
            let skipped = CountNoun.phrase(
                unresponsiveAppCount,
                singular: "unresponsive app",
                plural: "unresponsive apps"
            )
            text += ". Skipped \(skipped)"
        }
        if keptWindowCount > 0 {
            let kept = CountNoun.phrase(keptWindowCount, singular: "window", plural: "windows")
            text += ". Kept \(kept) that were not open"
        }
        return text
    }
}

public enum StoreOutcome: Equatable, Sendable {
    case saved(StoreSummary)
    case allUnresponsive(appCount: Int)
    /// A 0-window capture must not replace a layout that still has windows.
    case keptExistingLayout(existingWindowCount: Int)

    public var shouldSave: Bool {
        switch self {
        case .saved:
            return true
        case .allUnresponsive, .keptExistingLayout:
            return false
        }
    }

    public var message: String {
        switch self {
        case .saved(let summary):
            return summary.message
        case .allUnresponsive(let count):
            let apps = CountNoun.phrase(count, singular: "app", plural: "apps")
            return "Could not store windows. \(apps) did not respond"
        case .keptExistingLayout:
            return "No windows could be read. The saved layout was left unchanged."
        }
    }

    /// An empty result only replaces a layout when at least one app answered
    /// and there is no existing layout that still has windows.
    public static func make(
        windowCount: Int,
        appCount: Int,
        appsScanned: Int,
        appsTimedOut: Int,
        existingWindowCount: Int? = nil
    ) -> StoreOutcome {
        if windowCount == 0, let existingWindowCount, existingWindowCount > 0 {
            return .keptExistingLayout(existingWindowCount: existingWindowCount)
        }
        if windowCount == 0, appsScanned > 0, appsTimedOut == appsScanned {
            return .allUnresponsive(appCount: appsTimedOut)
        }
        return .saved(
            StoreSummary(
                windowCount: windowCount,
                appCount: appCount,
                unresponsiveAppCount: appsTimedOut
            )
        )
    }
}

public enum SnapshotMerge {
    /// Live windows replace the saved windows they match. A saved window that
    /// Accessibility did not return stays when its app is not running, timed out,
    /// or the window server still shows more windows than Accessibility returned.
    public static func merging(
        saved: [WindowRecord],
        captured: [WindowRecord],
        runningBundleIdentifiers: Set<String>? = nil,
        unreadBundleIdentifiers: Set<String> = [],
        unseenWindowCountByBundle: [String: Int] = [:],
        unseenFramesByBundle: [String: [WMRect]] = [:]
    ) -> [WindowRecord] {
        LayoutWindowMerge.keepingClosed(
            saved: saved,
            captured: captured,
            runningBundleIdentifiers: runningBundleIdentifiers,
            unreadBundleIdentifiers: unreadBundleIdentifiers,
            unseenWindowCountByBundle: unseenWindowCountByBundle,
            unseenFramesByBundle: unseenFramesByBundle
        ).windows
    }

    /// After Restore, a snapshot must not write the frames macOS left on windows
    /// that have not been moved yet. Those pending records keep the placed frames.
    /// Already-settled apps keep their live frames and are never overwritten or
    /// repopulated with pruned closed sibling records.
    public static func preservingPending(
        snapshot: [WindowRecord],
        pending: [WindowRecord],
        settled: [WindowRecord] = []
    ) -> [WindowRecord] {
        guard !pending.isEmpty else { return snapshot }
        let settledBundles = Set(settled.map(\.bundleIdentifier).filter { !$0.isEmpty })
        let snapshotBundles = Set(snapshot.map(\.bundleIdentifier).filter { !$0.isEmpty })
        let matches = LateWindowRetry.matchPending(
            pending: pending,
            settled: settled,
            live: snapshot.map { LiveWindow(record: $0) }
        )
        var remainingPending = pending
        var result: [WindowRecord] = []
        for record in snapshot {
            if let match = matches.first(where: { $0.live == record }) {
                result.append(match.saved)
                if let index = remainingPending.firstIndex(of: match.saved) {
                    remainingPending.remove(at: index)
                }
            } else {
                result.append(record)
            }
        }
        for leftover in remainingPending where !result.contains(leftover) {
            if settledBundles.contains(leftover.bundleIdentifier)
                && snapshotBundles.contains(leftover.bundleIdentifier) {
                continue
            }
            result.append(leftover)
        }
        return result
    }
}

public struct LayoutWindowMergeResult: Equatable, Sendable {
    public var windows: [WindowRecord]
    public var keptWindowCount: Int

    public init(windows: [WindowRecord], keptWindowCount: Int) {
        self.windows = windows
        self.keptWindowCount = keptWindowCount
    }
}

public enum LayoutWindowMerge {
    /// Open windows replace the saved records they match. A kept window whose
    /// index collides with a live window of the same app is moved to the next
    /// unused index so the live window keeps `windowIndex` ownership.
    ///
    /// Windows of an app that is not running stay. Windows of a timed-out app
    /// stay. A running app that returned no windows keeps its saved records.
    /// After the app returns at least one readable window, unmatched saved
    /// windows stay only up to the extra windows the window server still reports.
    public static func keepingClosed(
        saved: [WindowRecord],
        captured: [WindowRecord],
        runningBundleIdentifiers: Set<String>? = nil,
        unreadBundleIdentifiers: Set<String> = [],
        unseenWindowCountByBundle: [String: Int] = [:],
        unseenFramesByBundle: [String: [WMRect]] = [:]
    ) -> LayoutWindowMergeResult {
        let matches = WindowMatcher.matchForMerge(
            saved: saved,
            live: captured,
            census: WindowMatcher.MergeCensus(counts: unseenWindowCountByBundle, frames: unseenFramesByBundle)
        )
        var matched = matches.map(\.saved)
        var usedIndexesByBundle: [String: Set<Int>] = [:]
        for record in captured where !record.bundleIdentifier.isEmpty {
            usedIndexesByBundle[record.bundleIdentifier, default: []].insert(record.windowIndex)
        }
        let capturedBundles = Set(captured.map(\.bundleIdentifier).filter { !$0.isEmpty })
        var capturedCountByBundle: [String: Int] = [:]
        for record in captured where !record.bundleIdentifier.isEmpty {
            capturedCountByBundle[record.bundleIdentifier, default: 0] += 1
        }
        let running = runningBundleIdentifiers ?? capturedBundles
        var keptAllowance = unseenWindowCountByBundle
        var kept: [WindowRecord] = []
        // When the allowance is short, records that sit where an unseen window is go first.
        var order = Array(saved.indices)
        if !unseenFramesByBundle.isEmpty {
            func confirmed(_ index: Int) -> Bool {
                let record = saved[index]
                return unseenFramesByBundle[record.bundleIdentifier, default: []].contains {
                    WindowMatcher.isSameSpot(record.frame, $0)
                }
            }
            order = order.filter(confirmed) + order.filter { !confirmed($0) }
        }
        var keptByIndex: [Int: WindowRecord] = [:]
        for savedIndex in order {
            let record = saved[savedIndex]
            if record.bundleIdentifier.isEmpty || record.bundleIdentifier == WindowMinderIdentity.bundleIdentifier {
                continue
            }
            if let index = matched.firstIndex(of: record) {
                matched.remove(at: index)
                continue
            }
            let bundle = record.bundleIdentifier
            let timedOut = unreadBundleIdentifiers.contains(bundle)
            let appRunning = running.contains(bundle)
            let capturedCount = capturedCountByBundle[bundle, default: 0]
            // A running app that returned no windows may be closed, launching, or
            // between documents. That cannot grow the layout, so keep the records.
            // Prune only after the app returned at least one readable window.
            if appRunning && !timedOut && capturedCount > 0 {
                let allowance = keptAllowance[bundle, default: 0]
                guard allowance > 0 else { continue }
                keptAllowance[bundle] = allowance - 1
            }
            var adjusted = record
            var used = usedIndexesByBundle[bundle, default: []]
            if used.contains(adjusted.windowIndex) {
                var nextIndex = (used.max() ?? -1) + 1
                while used.contains(nextIndex) {
                    nextIndex += 1
                }
                adjusted.windowIndex = nextIndex
            }
            used.insert(adjusted.windowIndex)
            usedIndexesByBundle[bundle] = used
            keptByIndex[savedIndex] = adjusted
        }
        kept = saved.indices.compactMap { keptByIndex[$0] }
        return LayoutWindowMergeResult(windows: captured + kept, keptWindowCount: kept.count)
    }
}

/// Counts window-server windows that can stand for a real document window.
/// Titles are not used. The list is noisy: menu-bar strips, 500-point helper
/// windows, and tiny panels are ignored. A leftover helper window that passes
/// the filter can still make one closed window look like it is on another Space.
public enum ServerWindowCensus {
    public static let minimumWidth: Double = 200
    public static let minimumHeight: Double = 280

    public static func isPlausibleDocumentWindow(width: Double, height: Double, layer: Int) -> Bool {
        guard layer == 0 else { return false }
        guard width >= minimumWidth, height >= minimumHeight else { return false }
        if abs(width - 500) < 0.5 && abs(height - 500) < 0.5 { return false }
        return true
    }

    public static func unseenCount(serverCount: Int, capturedCount: Int) -> Int {
        max(0, serverCount - capturedCount)
    }

    /// Only captured windows that pass the same size filter are subtracted. A small
    /// captured window was never part of `serverCount`, so subtracting it would
    /// hide a window on another Space.
    public static func unseenCount(serverCount: Int, captured: [WindowRecord]) -> Int {
        let counted = captured.filter {
            isPlausibleDocumentWindow(width: $0.frame.width, height: $0.frame.height, layer: 0)
        }.count
        return unseenCount(serverCount: serverCount, capturedCount: counted)
    }

    /// Server frames left after removing one for each captured window at the same
    /// spot. All frames are in the same coordinate space. Empty when a captured
    /// window cannot be found, because its own frame would then look unseen.
    public static func unseenFrames(server: [WMRect], captured: [WindowRecord]) -> [WMRect] {
        var remaining = server
        for window in captured
        where isPlausibleDocumentWindow(width: window.frame.width, height: window.frame.height, layer: 0) {
            if let index = remaining.firstIndex(where: {
                abs($0.x - window.frame.x) <= 2 && abs($0.y - window.frame.y) <= 2
                    && abs($0.width - window.frame.width) <= 2 && abs($0.height - window.frame.height) <= 2
            }) {
                remaining.remove(at: index)
            } else {
                return []
            }
        }
        return remaining
    }
}

public enum LayoutOverwrite {
    public struct PreparedStore: Equatable, Sendable {
        public var windows: [WindowRecord]
        public var keptWindowCount: Int
        public var shouldSave: Bool

        public init(windows: [WindowRecord], keptWindowCount: Int, shouldSave: Bool) {
            self.windows = windows
            self.keptWindowCount = keptWindowCount
            self.shouldSave = shouldSave
        }
    }

    /// A capture replaces a saved layout only when there is nothing to keep.
    /// Equal or larger captures still keep saved windows the capture did not match.
    public static func shouldReplaceSavedLayout(existingWindowCount: Int?, capturedWindowCount: Int) -> Bool {
        _ = capturedWindowCount
        guard let existingWindowCount else { return true }
        return existingWindowCount == 0
    }

    /// The windows to write for an explicit Store. Saved windows the capture did
    /// not match stay, even when the capture has as many or more windows. A
    /// timed-out app is unread: its saved records stay even if the total count
    /// did not drop.
    public static func prepareStore(
        existing: [WindowRecord]?,
        captured: [WindowRecord],
        unreadBundleIdentifiers: Set<String> = [],
        runningBundleIdentifiers: Set<String>? = nil,
        unseenWindowCountByBundle: [String: Int] = [:],
        unseenFramesByBundle: [String: [WMRect]] = [:]
    ) -> PreparedStore {
        let existingWindows = existing ?? []
        if existingWindows.isEmpty {
            return PreparedStore(windows: captured, keptWindowCount: 0, shouldSave: true)
        }
        if captured.isEmpty {
            return PreparedStore(
                windows: existingWindows,
                keptWindowCount: existingWindows.count,
                shouldSave: false
            )
        }
        let readableCapture = captured.filter { !unreadBundleIdentifiers.contains($0.bundleIdentifier) }
        let unreadSaved = existingWindows.filter { unreadBundleIdentifiers.contains($0.bundleIdentifier) }
        let savedForMerge = existingWindows.filter { !unreadBundleIdentifiers.contains($0.bundleIdentifier) }
        let merged = LayoutWindowMerge.keepingClosed(
            saved: savedForMerge,
            captured: readableCapture,
            runningBundleIdentifiers: runningBundleIdentifiers,
            unreadBundleIdentifiers: unreadBundleIdentifiers,
            unseenWindowCountByBundle: unseenWindowCountByBundle,
            unseenFramesByBundle: unseenFramesByBundle
        )
        let windows = merged.windows + unreadSaved
        let kept = merged.keptWindowCount + unreadSaved.count
        return PreparedStore(windows: windows, keptWindowCount: kept, shouldSave: true)
    }
}

public enum WindowOperationDeadline {
    /// Longer than the late-window retry, so a restore that finishes still
    /// reports real counts. A stuck Accessibility call cannot leave the
    /// hourglass up past this.
    public static let limit: TimeInterval = 40
}

public struct RestoreSummary: Equatable, Sendable {
    public var restored: Int
    public var skipped: Int
    public var failed: Int
    public var unresponsiveAppCount: Int

    public init(restored: Int, skipped: Int, failed: Int, unresponsiveAppCount: Int) {
        self.restored = restored
        self.skipped = skipped
        self.failed = failed
        self.unresponsiveAppCount = unresponsiveAppCount
    }

    public var message: String {
        var parts = ["Restored \(CountNoun.phrase(restored, singular: "window", plural: "windows"))"]
        if skipped > 0 {
            parts.append("Skipped \(skipped)")
        }
        if failed > 0 {
            parts.append(failed == 1 ? "1 could not be moved" : "\(failed) could not be moved")
        }
        if unresponsiveAppCount > 0 {
            let apps = CountNoun.phrase(
                unresponsiveAppCount,
                singular: "unresponsive app",
                plural: "unresponsive apps"
            )
            parts.append("Skipped \(apps)")
        }
        guard parts.count > 1 else { return parts[0] }
        return parts[0] + ". " + parts.dropFirst().joined(separator: ". ")
    }
}

/// Assigns `windowIndex` across every process of the same bundle so two
/// processes that each start at 0 do not collide.
public enum WindowBundleIndex {
    public static func reindexing(_ windows: [WindowRecord]) -> [WindowRecord] {
        var next: [String: Int] = [:]
        return windows.map { window in
            var copy = window
            let index = next[window.bundleIdentifier, default: 0]
            copy.windowIndex = index
            next[window.bundleIdentifier] = index + 1
            return copy
        }
    }
}

public enum SnapshotRestoreGate {
    /// Snapshots stay paused while Restore is moving windows or the late retry
    /// is still running, so a capture cannot save unrestored frames.
    public static func shouldAcceptSnapshots(
        restoreInFlight: Bool,
        lateRetryRunning: Bool
    ) -> Bool {
        !restoreInFlight && !lateRetryRunning
    }
}

public enum LateRetryCancel {
    /// A display notification that settles on the same key must not cancel the
    /// retry. Cancel only when a new restore starts or the display key changes.
    public static func shouldCancel(newRestoreStarting: Bool, displayKeyChanged: Bool) -> Bool {
        newRestoreStarting || displayKeyChanged
    }
}

public enum LateAppLaunchRestore {
    /// After the 30-second retry, each saved app that still has pending windows
    /// is restored once when it opens. Apps already handled are left alone.
    public static func windowsToRestore(
        launchedBundleIdentifier: String,
        pending: [WindowRecord],
        alreadyHandledBundles: Set<String>
    ) -> [WindowRecord] {
        guard !launchedBundleIdentifier.isEmpty else { return [] }
        guard !alreadyHandledBundles.contains(launchedBundleIdentifier) else { return [] }
        return pending.filter { $0.bundleIdentifier == launchedBundleIdentifier }
    }

    /// A window the user has already moved since it first appeared is left alone.
    public static func userHasPlaced(
        firstSeen: WMRect,
        current: WMRect,
        tolerance: Double = RestoreFramePlan.tolerance
    ) -> Bool {
        abs(firstSeen.x - current.x) > tolerance
            || abs(firstSeen.y - current.y) > tolerance
            || abs(firstSeen.width - current.width) > tolerance
            || abs(firstSeen.height - current.height) > tolerance
    }
}

public enum TimedOutRestore {
    /// A timed-out app's saved windows stay pending so the retry can try again.
    public static func windowsStillPending(
        saved: [WindowRecord],
        timedOutBundleIdentifiers: Set<String>,
        matched: [WindowRecord]
    ) -> [WindowRecord] {
        let unmatched = LateWindowRetry.windowsToRetry(saved: saved, matched: matched)
        let timedOut = saved.filter { timedOutBundleIdentifiers.contains($0.bundleIdentifier) }
        var pending = unmatched
        for record in timedOut where !pending.contains(record) && !matched.contains(record) {
            pending.append(record)
        }
        return pending
    }
}
