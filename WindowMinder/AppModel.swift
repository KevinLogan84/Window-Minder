import AppKit
import Foundation
import Observation
import os

private let accessibilityLogger = Logger(subsystem: WindowMinderIdentity.bundleIdentifier, category: "accessibility")

@MainActor
@Observable
final class AppModel {
    private let defaults: UserDefaults
    private let accessibility = AccessibilityClient()
    private let displays = DisplayCatalog()
    private let hotkeys = HotkeyCenter()
    private let loginItems = LoginItemController()
    private var coordinator: LayoutCoordinator?
    private var didStart = false
    private var externalFrontmostBundleID: String?
    private var frontmostObserver: NSObjectProtocol?
    private var trustPollTimer: Timer?
    private var trustProbeInFlight = false
    private var pendingTrustSource: AccessibilityTrustCheckSource?
    private var notificationRecheckGeneration = 0
    private var lastActivationCheckUptime: TimeInterval = -1
    private var suppressHotkeyObservation = false
    private var registeredStoreHotkey = StoredHotkey.storeWindows
    private var registeredRestoreHotkey = StoredHotkey.restoreWindows
    private let accessibilityChanges = AccessibilityChangeObserver()
    private static weak var trustRefreshTarget: AppModel?
    var onAccessibilityTrustChange: (@MainActor () -> Void)?
    private var windowOperation: Task<Void, Never>?
    private var windowOperationDeadline: Task<Void, Never>?
    private var operationSettled = false
    private var menuBarGeneration = 0
    /// Status text that belongs to a store or restore that has not finished.
    private var inProgressStatus: String?
    private var statusPostedAt: Date?
    private var statusExpiryGeneration = 0

    var autoRestore: Bool {
        didSet { defaults.set(autoRestore, forKey: Keys.autoRestore) }
    }

    var saveBeforeDisplayChange: Bool {
        didSet { defaults.set(saveBeforeDisplayChange, forKey: Keys.saveBeforeDisplayChange) }
    }

    var periodicAutoSave: Bool {
        didSet { defaults.set(periodicAutoSave, forKey: Keys.periodicAutoSave) }
    }

    var storeHotkey: StoredHotkey {
        didSet {
            handleHotkeyChange(slot: .store, previous: oldValue)
        }
    }

    var restoreHotkey: StoredHotkey {
        didSet {
            handleHotkeyChange(slot: .restore, previous: oldValue)
        }
    }

    var ignoredBundleIDs: [String] {
        didSet { defaults.set(ignoredBundleIDs, forKey: Keys.ignoredBundleIDs) }
    }

    var accessibilityTrusted = false
    var menuBarActivity: MenuBarActivity = .idle
    var layouts: [SavedLayout] = []
    var currentConfigurationKey: String?
    var displaySummary = "Displays"
    var loginState: LoginItemState = .notRegistered
    var loginMessage: String?
    var hotkeyMessage: String?
    var ignoreMessage: String?
    var statusMessage: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: Self.registration)
        autoRestore = defaults.bool(forKey: Keys.autoRestore)
        saveBeforeDisplayChange = defaults.bool(forKey: Keys.saveBeforeDisplayChange)
        periodicAutoSave = defaults.bool(forKey: Keys.periodicAutoSave)
        let loadedStore = Self.hotkey(
            defaults,
            codeKey: Keys.storeHotkeyKeyCode,
            modifierKey: Keys.storeHotkeyModifiers,
            clearedKey: Keys.storeHotkeyCleared
        )
        let loadedRestore = Self.hotkey(
            defaults,
            codeKey: Keys.restoreHotkeyKeyCode,
            modifierKey: Keys.restoreHotkeyModifiers,
            clearedKey: Keys.restoreHotkeyCleared
        )
        storeHotkey = loadedStore
        restoreHotkey = loadedRestore
        registeredStoreHotkey = loadedStore
        registeredRestoreHotkey = loadedRestore
        ignoredBundleIDs = Array(Set(defaults.stringArray(forKey: Keys.ignoredBundleIDs) ?? [])).sorted()
        Self.trustRefreshTarget = self
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        registerLoginItemOnFirstLaunch()
        let directory = LayoutLocation.layoutsDirectory(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        )
        let coordinator = LayoutCoordinator(
            accessibility: accessibility,
            displays: displays,
            work: LiveWindowWork(),
            system: LiveLayoutSystem(),
            store: LayoutStore(directory: directory),
            settings: { [weak self] in
                self?.automationSettings() ?? LayoutAutomationSettings(
                    autoRestore: true,
                    saveBeforeDisplayChange: true,
                    periodicAutoSave: false,
                    ignoredBundleIdentifiers: [WindowMinderIdentity.bundleIdentifier]
                )
            }
        )
        coordinator.onStatus = { [weak self] message in
            self?.presentStatus(message)
        }
        coordinator.onLayoutsChanged = { [weak self] in
            self?.reloadLayouts()
        }
        self.coordinator = coordinator
        hotkeys.onStore = { [weak self] in
            self?.storeNow()
        }
        hotkeys.onRestore = { [weak self] in
            self?.restoreNow()
        }
        registerHotkeys()
        observeAccessibilityTrust()
        _ = accessibility.promptForTrust()
        refreshAccessibilityTrust(source: .launch)
        observeFrontmostApp()
        coordinator.start()
        reloadLayouts()
        loginState = loginItems.state()
    }

    private func observeFrontmostApp() {
        noteExternalFrontmost(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, recheckTrust: false)
        frontmostObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard let model = self else { return }
            MainActor.assumeIsolated {
                model.noteExternalFrontmost(bundleID, recheckTrust: true)
            }
        }
    }

    private func noteExternalFrontmost(_ bundleID: String?, recheckTrust: Bool) {
        guard let bundleID, !bundleID.isEmpty, !isOwnBundle(bundleID) else { return }
        externalFrontmostBundleID = bundleID
        coordinator?.noteUserActivity()
        if recheckTrust, !accessibilityTrusted {
            refreshAccessibilityTrust(source: .frontmost)
        }
    }

    func refreshForMenu() {
        refreshAccessibilityTrust(source: .menuOpen)
        // The clear may not have resumed yet. Opening the menu applies the
        // same timestamp decision, so a fired timer cannot leave a leftover.
        reconcileStatusLine(now: Date())
        let state = loginItems.state()
        if loginState != state {
            loginState = state
        }
        loginMessage = LoginItemPresentation.messageAfterRefresh(previous: loginMessage, state: state)
        reloadLayouts()
    }

    /// Live Accessibility probe plus the cached process flag. Starts or stops the one-second poll.
    func refreshAccessibilityTrust(source: AccessibilityTrustCheckSource) {
        // A probe copies the same windows Store and Restore are moving. Running
        // both at once can stall Accessibility and leave the hourglass up.
        if isWindowOperationRunning || accessibility.isPerformingWindowWork {
            return
        }
        if source == .activation {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastActivationCheckUptime < 0.3 {
                return
            }
            lastActivationCheckUptime = now
        }
        if AccessibilityTrustPolling.runsProbeOffMainThread(source) {
            startBackgroundTrustProbe(source: source)
            return
        }
        applyTrustResult(accessibility.currentTrust(source: source))
    }

    private func startBackgroundTrustProbe(source: AccessibilityTrustCheckSource) {
        if !AccessibilityTrustPolling.shouldStartProbe(inFlight: trustProbeInFlight) {
            pendingTrustSource = source
            return
        }
        trustProbeInFlight = true
        let input = accessibility.makeProbeInput()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let probe = AccessibilityClient.executeProbe(input)
            DispatchQueue.main.async { [weak self] in
                guard let model = self else { return }
                MainActor.assumeIsolated {
                    model.trustProbeInFlight = false
                    let trusted = model.accessibility.applyProbe(source: source, input: input, probe: probe)
                    model.applyTrustResult(trusted)
                    if let pending = model.pendingTrustSource {
                        model.pendingTrustSource = nil
                        model.refreshAccessibilityTrust(source: pending)
                    }
                }
            }
        }
    }

    private func applyTrustResult(_ trusted: Bool) {
        let changed = accessibilityTrusted != trusted
        if changed {
            accessibilityTrusted = trusted
        }
        reconcileStatusLine(now: Date())
        updateTrustPolling()
        if changed {
            if trusted {
                coordinator?.accessibilityWasGranted()
            }
            onAccessibilityTrustChange?()
        }
    }

    var isWindowOperationRunning: Bool {
        windowOperation != nil
    }

    var menuBarSymbol: String {
        MenuBarPresentation.symbol(
            isBusy: menuBarActivity == .busy,
            isSuccess: menuBarActivity == .success,
            statusMessage: statusMessage
        )
    }

    var menuBarAccessibilityLabel: String {
        MenuBarPresentation.accessibilityLabel(statusMessage: statusMessage)
    }

    func storeNow() {
        guard beginWindowOperation(starting: MenuStatusLine.storing) else { return }
        startWindowOperation(fallback: MenuStatusLine.couldNotStore) { [weak self] in
            await self?.coordinator?.storeCurrent() ?? "Window Minder is still starting."
        }
    }

    func restoreNow() {
        guard beginWindowOperation(starting: MenuStatusLine.restoring) else { return }
        startWindowOperation(fallback: MenuStatusLine.couldNotRestore) { [weak self] in
            await self?.coordinator?.restoreCurrent(trustConfirmed: true) ?? "Window Minder is still starting."
        }
    }

    /// Runs the operation and clears the hourglass when it finishes. If it is
    /// still running after `WindowOperationDeadline.limit`, the hourglass clears
    /// anyway and the task is cancelled.
    private func startWindowOperation(
        fallback: String,
        work: @escaping @MainActor () async -> String
    ) {
        operationSettled = false
        let token = menuBarGeneration
        let task = Task { @MainActor in
            let message = await work()
            self.finishIfCurrent(token, message)
        }
        windowOperation = task
        windowOperationDeadline?.cancel()
        windowOperationDeadline = Task { @MainActor in
            let nanoseconds = UInt64(WindowOperationDeadline.limit * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !self.operationSettled, token == self.menuBarGeneration else { return }
            task.cancel()
            self.finishIfCurrent(token, fallback)
        }
    }

    private func finishIfCurrent(_ token: Int, _ message: String) {
        guard token == menuBarGeneration, !operationSettled else { return }
        operationSettled = true
        finishWindowOperation(message)
    }

    func deleteLayout(key: String) {
        do {
            try coordinator?.delete(key: key)
            reloadLayouts()
            presentStatus("Deleted the saved layout.")
        } catch {
            presentStatus(error.localizedDescription)
        }
    }

    func toggleLoginItem() {
        do {
            loginState = try loginItems.toggle()
            loginMessage = LoginItemPresentation.message(for: loginState)
        } catch {
            loginState = loginItems.state()
            loginMessage = LoginItemPresentation.registrationFailureMessage(
                errorDescription: error.localizedDescription,
                bundlePath: Bundle.main.bundlePath,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
            )
        }
    }

    func ignoreFrontmost() {
        var own: Set<String> = [WindowMinderIdentity.bundleIdentifier]
        if let bundleID = Bundle.main.bundleIdentifier {
            own.insert(bundleID)
        }
        let decision = IgnoreFrontmost.decide(
            frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            recordedExternalBundleID: externalFrontmostBundleID,
            ownBundleIDs: own
        )
        switch decision {
        case .ignore(let bundleID):
            if !ignoredBundleIDs.contains(bundleID) {
                ignoredBundleIDs.append(bundleID)
                ignoredBundleIDs.sort()
            }
            let message = IgnoreFrontmost.message(for: decision, appName: appName(for: bundleID))
            ignoreMessage = message
            presentStatus(message)
        case .noApp, .cannotIgnoreSelf:
            let message = IgnoreFrontmost.message(for: decision, appName: "")
            ignoreMessage = message
            presentStatus(message)
        }
    }

    func clearStoreHotkey() {
        storeHotkey = .cleared
    }

    func clearRestoreHotkey() {
        restoreHotkey = .cleared
    }

    func removeIgnored(_ bundleID: String) {
        ignoredBundleIDs.removeAll { $0 == bundleID }
    }

    func openAccessibilitySettings() {
        accessibility.openSettings()
    }

    func openSettingsWindow() {
        SettingsWindowPresenter.openFromStatusItem()
    }

    func appName(for bundleID: String) -> String {
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let name = running.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              let bundle = Bundle(url: url)
        else {
            return bundleID
        }
        if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !displayName.isEmpty {
            return displayName
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return bundleID
    }

    func layoutMenuTitle(_ layout: SavedLayout) -> String {
        let base = baseTitle(for: layout)
        let duplicates = layouts.filter { baseTitle(for: $0) == base }.count > 1
        let distinguished = duplicates ? "\(base) [\(layout.key.prefix(6))]" : base
        if layout.key == currentConfigurationKey {
            return "\(distinguished) (Current)"
        }
        return distinguished
    }

    var loginTitle: String {
        LoginItemPresentation.title(for: loginState)
    }

    private func beginWindowOperation(starting: String) -> Bool {
        guard windowOperation == nil else { return false }
        guard trustOrExplain() else { return false }
        guard coordinator != nil else {
            inProgressStatus = nil
            presentStatus(MenuBarPresentation.stillStarting)
            return false
        }
        menuBarGeneration += 1
        menuBarActivity = .busy
        inProgressStatus = starting
        presentStatus(starting)
        return true
    }

    private func finishWindowOperation(_ message: String) {
        windowOperation = nil
        windowOperationDeadline?.cancel()
        windowOperationDeadline = nil
        inProgressStatus = nil
        if !message.isEmpty {
            presentStatus(message)
        } else {
            reconcileStatusLine(now: Date())
        }
        reloadLayouts()
        guard message.hasPrefix("Stored ") || message.hasPrefix("Restored ") else {
            menuBarActivity = .idle
            return
        }
        menuBarGeneration += 1
        let generation = menuBarGeneration
        menuBarActivity = .success
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard generation == self.menuBarGeneration else { return }
            self.menuBarActivity = .idle
        }
    }

    private func trustOrExplain() -> Bool {
        refreshAccessibilityTrust(source: .action)
        guard accessibilityTrusted else {
            inProgressStatus = nil
            presentStatus(MenuStatusLine.accessibilityNeeded)
            return false
        }
        return true
    }

    /// Records a status line and, when it is only the result of a click,
    /// clears it after `MenuStatusLine.displayInterval`. The sleep does not
    /// run on the menu's tracking loop. Opening the menu reconciles from the
    /// timestamp if this task has not resumed yet.
    private func presentStatus(_ message: String?) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text: String? = trimmed.isEmpty ? nil : trimmed
        statusPostedAt = text == nil ? nil : Date()
        statusMessage = text
        scheduleStatusExpiry()
    }

    private func scheduleStatusExpiry() {
        statusExpiryGeneration += 1
        let generation = statusExpiryGeneration
        let decision = statusDecision(now: Date())
        applyStatusDecision(decision)
        guard decision.isTransient else { return }
        let nanoseconds = UInt64(MenuStatusLine.displayInterval * 1_000_000_000)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard generation == self.statusExpiryGeneration else { return }
            self.reconcileStatusLine(now: Date())
        }
    }

    /// Shows the current state once a transient line is older than the
    /// display interval. A line that is still the real state is left alone.
    private func reconcileStatusLine(now: Date) {
        let decision = statusDecision(now: now)
        applyStatusDecision(decision)
        if decision.isTransient {
            return
        }
        statusExpiryGeneration += 1
    }

    private func applyStatusDecision(_ decision: MenuStatusLine.Resolution) {
        if statusMessage != decision.message {
            statusMessage = decision.message
        }
        if !decision.isTransient {
            statusPostedAt = nil
        }
    }

    private func statusDecision(now: Date) -> MenuStatusLine.Resolution {
        MenuStatusLine.resolve(
            message: statusMessage,
            postedAt: statusPostedAt,
            now: now,
            accessibilityTrusted: accessibilityTrusted,
            inProgressMessage: inProgressStatus
        )
    }

    private func observeAccessibilityTrust() {
        Self.trustRefreshTarget = self
        accessibilityChanges.onChange = { [weak self] in
            self?.recheckTrustAfterAccessibilityNotification()
        }
        accessibilityChanges.start()
    }

    /// The distributed notification can arrive on any thread and before the grant
    /// is visible to Accessibility. Recheck now, then again after the follow-up delays.
    private func recheckTrustAfterAccessibilityNotification() {
        refreshAccessibilityTrust(source: .notification)
        notificationRecheckGeneration += 1
        let generation = notificationRecheckGeneration
        for delay in AccessibilityTrustPolling.notificationFollowUpDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let model = self else { return }
                MainActor.assumeIsolated {
                    guard generation == model.notificationRecheckGeneration else { return }
                    model.refreshAccessibilityTrust(source: .notification)
                }
            }
        }
    }

    private func updateTrustPolling() {
        if AccessibilityTrustPolling.shouldStopPolling(isTrusted: accessibilityTrusted) {
            stopTrustPolling()
        } else if AccessibilityTrustPolling.shouldStartPolling(
            isTrusted: accessibilityTrusted,
            timerAlreadyRunning: trustPollTimer != nil
        ) {
            startTrustPollingIfNeeded()
        }
    }

    private func startTrustPollingIfNeeded() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                guard let model = self else { return }
                MainActor.assumeIsolated {
                    model.startTrustPollingIfNeeded()
                }
            }
            return
        }
        guard trustPollTimer == nil else { return }
        let timer = Timer(timeInterval: AccessibilityTrustPolling.interval, repeats: true) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    AppModel.handleTrustPoll()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppModel.handleTrustPoll()
                    }
                }
            }
        }
        timer.tolerance = 0.2
        // `.common` includes event tracking, so the poll keeps firing while the
        // menu is open. `.eventTracking` is added on its own in case this run
        // loop's common set does not.
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        trustPollTimer = timer
        accessibilityLogger.info(
            "Trust poll scheduled on the main run loop modes=common+eventTracking interval=\(AccessibilityTrustPolling.interval, privacy: .public)"
        )
    }

    private static func handleTrustPoll() {
        trustRefreshTarget?.refreshAccessibilityTrust(source: .poll)
    }

    private func stopTrustPolling() {
        guard trustPollTimer != nil else { return }
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        accessibilityLogger.info("Trust poll stopped")
    }

    private func registerLoginItemOnFirstLaunch() {
        let state = loginItems.state()
        guard LoginItemRegistration.shouldRegisterOnLaunch(state) else {
            loginState = state
            return
        }
        do {
            loginState = try loginItems.registerIfNeeded()
            loginMessage = LoginItemPresentation.message(for: loginState)
        } catch {
            loginState = loginItems.state()
            loginMessage = LoginItemPresentation.registrationFailureMessage(
                errorDescription: error.localizedDescription,
                bundlePath: Bundle.main.bundlePath,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
            )
        }
    }

    private func reloadLayouts() {
        let configuration = displays.current()
        let loaded = coordinator.flatMap { try? $0.savedLayouts() } ?? []
        let nextKey = LayoutCatalog.layout(for: configuration, in: loaded)?.key
            ?? (configuration.displays.isEmpty ? nil : configuration.key)
        if currentConfigurationKey != nextKey {
            currentConfigurationKey = nextKey
        }
        let summary = displays.summary()
        if displaySummary != summary {
            displaySummary = summary
        }
        var seen = Set<String>()
        let sorted = loaded.sorted { lhs, rhs in
            let leftIsCurrent = lhs.key == currentConfigurationKey
            let rightIsCurrent = rhs.key == currentConfigurationKey
            if leftIsCurrent != rightIsCurrent { return leftIsCurrent }
            return lhs.savedAt > rhs.savedAt
        }.filter { seen.insert($0.key).inserted }
        if layouts != sorted {
            layouts = sorted
        }
    }

    private func isOwnBundle(_ bundleID: String) -> Bool {
        bundleID == WindowMinderIdentity.bundleIdentifier || bundleID == Bundle.main.bundleIdentifier
    }

    private func automationSettings() -> LayoutAutomationSettings {
        LayoutAutomationSettings(
            autoRestore: autoRestore,
            saveBeforeDisplayChange: saveBeforeDisplayChange,
            periodicAutoSave: periodicAutoSave,
            ignoredBundleIdentifiers: ignoredBundleIdentifiers
        )
    }

    private var ignoredBundleIdentifiers: Set<String> {
        var identifiers = Set(ignoredBundleIDs)
        identifiers.insert(WindowMinderIdentity.bundleIdentifier)
        if let bundleID = Bundle.main.bundleIdentifier {
            identifiers.insert(bundleID)
        }
        return identifiers
    }

    private func handleHotkeyChange(slot: HotkeySlot, previous: StoredHotkey) {
        guard !suppressHotkeyObservation else { return }
        if slot == .store, storeHotkey == previous { return }
        if slot == .restore, restoreHotkey == previous { return }

        let previousStore = slot == .store ? previous : storeHotkey
        let previousRestore = slot == .restore ? previous : restoreHotkey
        let result = HotkeyRegistration.commit(
            previousStore: previousStore.combo,
            previousRestore: previousRestore.combo,
            proposedStore: storeHotkey.combo,
            proposedRestore: restoreHotkey.combo
        ) { store, restore in
            self.hotkeys.register(store: StoredHotkey(store), restore: StoredHotkey(restore))
        }

        if result.didRevert {
            suppressHotkeyObservation = true
            storeHotkey = StoredHotkey(result.store)
            restoreHotkey = StoredHotkey(result.restore)
            suppressHotkeyObservation = false
            hotkeyMessage = HotkeyPolicy.settingsMessage(
                registrationError: result.registrationError,
                store: storeHotkey.combo,
                restore: restoreHotkey.combo
            )
            return
        }

        registeredStoreHotkey = StoredHotkey(result.store)
        registeredRestoreHotkey = StoredHotkey(result.restore)
        persist(storeHotkey, codeKey: Keys.storeHotkeyKeyCode, modifierKey: Keys.storeHotkeyModifiers, clearedKey: Keys.storeHotkeyCleared)
        persist(restoreHotkey, codeKey: Keys.restoreHotkeyKeyCode, modifierKey: Keys.restoreHotkeyModifiers, clearedKey: Keys.restoreHotkeyCleared)
        refreshHotkeyMessage(registrationError: result.registrationError)
    }

    private func registerHotkeys() {
        let error = hotkeys.register(store: storeHotkey, restore: restoreHotkey)
        registeredStoreHotkey = storeHotkey
        registeredRestoreHotkey = restoreHotkey
        refreshHotkeyMessage(registrationError: error)
    }

    private func refreshHotkeyMessage(registrationError: String?) {
        hotkeyMessage = HotkeyPolicy.settingsMessage(
            registrationError: registrationError,
            store: storeHotkey.combo,
            restore: restoreHotkey.combo
        )
    }

    private func persist(_ hotkey: StoredHotkey, codeKey: String, modifierKey: String, clearedKey: String) {
        defaults.set(hotkey.isCleared, forKey: clearedKey)
        defaults.set(Int(hotkey.keyCode), forKey: codeKey)
        defaults.set(Int(hotkey.modifiers), forKey: modifierKey)
    }

    private static func hotkey(
        _ defaults: UserDefaults,
        codeKey: String,
        modifierKey: String,
        clearedKey: String
    ) -> StoredHotkey {
        if defaults.bool(forKey: clearedKey) {
            return .cleared
        }
        return StoredHotkey(
            keyCode: UInt32(defaults.integer(forKey: codeKey)),
            modifiers: UInt32(defaults.integer(forKey: modifierKey))
        )
    }

    private static var registration: [String: Any] {
        [
            Keys.autoRestore: true,
            Keys.saveBeforeDisplayChange: true,
            Keys.periodicAutoSave: false,
            Keys.storeHotkeyKeyCode: Int(StoredHotkey.storeWindows.keyCode),
            Keys.storeHotkeyModifiers: Int(StoredHotkey.storeWindows.modifiers),
            Keys.restoreHotkeyKeyCode: Int(StoredHotkey.restoreWindows.keyCode),
            Keys.restoreHotkeyModifiers: Int(StoredHotkey.restoreWindows.modifiers),
            Keys.ignoredBundleIDs: [String](),
        ]
    }

    private func baseTitle(for layout: SavedLayout) -> String {
        let names = layout.displays.compactMap(\.name).filter { !$0.isEmpty }
        if !names.isEmpty {
            return names.joined(separator: " + ")
        }
        return layout.displays.count == 1 ? "1 Display" : "\(layout.displays.count) Displays"
    }
}

private enum Keys {
    static let autoRestore = "autoRestore"
    static let saveBeforeDisplayChange = "saveBeforeDisplayChange"
    static let periodicAutoSave = "periodicAutoSave"
    static let storeHotkeyKeyCode = "storeHotkeyKeyCode"
    static let storeHotkeyModifiers = "storeHotkeyModifiers"
    static let restoreHotkeyKeyCode = "restoreHotkeyKeyCode"
    static let restoreHotkeyModifiers = "restoreHotkeyModifiers"
    static let storeHotkeyCleared = "storeHotkeyCleared"
    static let restoreHotkeyCleared = "restoreHotkeyCleared"
    static let ignoredBundleIDs = "ignoredBundleIDs"
}

/// Receives `com.apple.accessibility.api` even while System Settings is frontmost.
@MainActor
final class AccessibilityChangeObserver: NSObject {
    private static weak var current: AccessibilityChangeObserver?
    var onChange: (@MainActor () -> Void)?

    /// `#selector` needs the Objective-C runtime. Linux typechecks the method and uses the same selector name.
    private static var accessibilityAPISelector: Selector {
        #if canImport(ObjectiveC)
        #selector(handleAccessibilityAPINotification(_:))
        #else
        Selector("handleAccessibilityAPINotification:")
        #endif
    }

    func start() {
        Self.current = self
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: Self.accessibilityAPISelector,
            name: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    #if canImport(ObjectiveC)
    @objc
    #endif
    nonisolated func handleAccessibilityAPINotification(_ notification: Notification) {
        let onMain = Thread.isMainThread
        accessibilityLogger.info(
            "Accessibility notification received onMain=\(onMain, privacy: .public); rechecking now, after 0.5s, and after 2s"
        )
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                AccessibilityChangeObserver.current?.onChange?()
            }
        }
    }
}
