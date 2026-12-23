import Foundation

public struct DisplayDescriptor: Equatable, Codable, Sendable {
    public var uuid: String
    public var frame: WMRect
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var name: String?
    /// EDID vendor id. Nil when the display did not report one, including layouts saved before EDID identity.
    public var vendorID: UInt32?
    /// EDID product id.
    public var productID: UInt32?
    /// EDID serial. Zero is a real value on some panels and is kept when vendor and product are known.
    public var serialNumber: UInt32?

    public init(
        uuid: String,
        frame: WMRect,
        pixelWidth: Int,
        pixelHeight: Int,
        name: String? = nil,
        vendorID: UInt32? = nil,
        productID: UInt32? = nil,
        serialNumber: UInt32? = nil
    ) {
        self.uuid = uuid
        self.frame = frame
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.name = name
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
    }
}

public struct DisplayConfiguration: Equatable, Codable, Sendable {
    public var displays: [DisplayDescriptor]

    public init(displays: [DisplayDescriptor]) {
        self.displays = displays
    }

    /// Order-independent, filename-safe identity of this display setup.
    ///
    /// Each display contributes its stable identity and pixel size, plus the scaled
    /// point size so a resolution change is a different setup. Names, `CGDirectDisplayID`,
    /// and frame origins are not included. Origins move when the primary display or
    /// menu bar changes, and a dock replug often shifts them by a point.
    public var key: String {
        DisplayConfigKey.make(displays)
    }

    /// The integer is the live `CGDirectDisplayID`. It is accepted and ignored.
    /// Reordering the list does not change the key.
    public static func key(displays: [(DisplayDescriptor, UInt32)]) -> String {
        DisplayConfiguration(displays: displays.map(\.0)).key
    }
}

public enum PrimaryDisplayHeight {
    /// Height of the display at the Cocoa origin. If none is there, the first screen is the menu-bar display.
    public static func points(frames: [WMRect]) -> Double {
        if let primary = frames.first(where: { $0.x == 0 && $0.y == 0 && $0.height > 0 }) {
            return primary.height
        }
        return frames.first(where: { $0.height > 0 })?.height ?? 0
    }
}

public enum DisplayIdentity {
    /// EDID vendor and product when the panel reports them. A serial of zero still counts.
    /// `CGDisplayCreateUUIDFromDisplayID` is only the fallback: that UUID can change across a reboot.
    public static func token(
        vendorID: UInt32?,
        productID: UInt32?,
        serialNumber: UInt32?,
        uuid: String
    ) -> String {
        if usesEDID(vendorID: vendorID, productID: productID), let vendorID, let productID {
            return "edid:\(vendorID):\(productID):\(serialNumber ?? 0)"
        }
        let fallback = uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "uuid:\(fallback)"
    }

    public static func token(for display: DisplayDescriptor) -> String {
        token(
            vendorID: display.vendorID,
            productID: display.productID,
            serialNumber: display.serialNumber,
            uuid: display.uuid
        )
    }

    /// macOS shows a stand-in 1920 x 1080 screen (vendor 'unkn', product 'virt') for a
    /// few seconds while a monitor wakes or reconnects, and on a Mac with no monitor.
    /// Windows are squeezed onto it and then put back. It is not a display setup:
    /// nothing is saved for it and nothing is restored onto it.
    public static let placeholderVendorID: UInt32 = 0x756E_6B6E
    public static let placeholderProductID: UInt32 = 0x7669_7274

    public static func isPlaceholder(vendorID: UInt32?, productID: UInt32?) -> Bool {
        vendorID == placeholderVendorID && productID == placeholderProductID
    }

    public static func isPlaceholder(_ display: DisplayDescriptor) -> Bool {
        isPlaceholder(vendorID: display.vendorID, productID: display.productID)
    }

    public static func usesEDID(vendorID: UInt32?, productID: UInt32?) -> Bool {
        guard let vendorID, let productID else { return false }
        return vendorID != 0 && productID != 0
    }

    public static func usesEDID(_ display: DisplayDescriptor) -> Bool {
        usesEDID(vendorID: display.vendorID, productID: display.productID)
    }
}

enum DisplayConfigKey {
    static func make(_ displays: [DisplayDescriptor]) -> String {
        SHA256.hex(displays.map(line).sorted().joined(separator: "\n"))
    }

    static func line(_ display: DisplayDescriptor) -> String {
        [
            DisplayIdentity.token(for: display),
            String(display.pixelWidth),
            String(display.pixelHeight),
            quantizedPoints(display.frame.width),
            quantizedPoints(display.frame.height),
        ].joined(separator: "|")
    }

    /// Pixel size and scaled point size, ignoring identity and origin.
    /// Layouts saved before EDID identity are matched with this.
    static func geometrySignature(_ displays: [DisplayDescriptor]) -> String {
        displays.map { display in
            [
                String(display.pixelWidth),
                String(display.pixelHeight),
                quantizedPoints(display.frame.width),
                quantizedPoints(display.frame.height),
            ].joined(separator: "x")
        }
        .sorted()
        .joined(separator: "\n")
    }

    /// Whole points. Sub-point frame noise is not a different display setup.
    static func quantizedPoints(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        return String(Int64(value.rounded(.toNearestOrAwayFromZero)))
    }
}

public enum DisplayRestoreTiming {
    /// One restore after a burst of dock, wake, or login events goes quiet.
    /// Another signal restarts this wait, so displays that keep reconnecting
    /// do not get a restore in the middle of the burst.
    public static let debounce: TimeInterval = 1.5
    /// After a restore, the same display setup is not restored again until this
    /// long has passed. Wake and `screensDidWake` often both fire. A different
    /// display key is not held back.
    public static let sameSetupCoalesce: TimeInterval = 4
    /// After a system wake, display wake, or unlock, wait this long for a screen
    /// that is still coming back. A strict subset of the pre-wake setup is not
    /// applied until the deadline. An empty screen list uses the same deadline.
    /// About 90 seconds: an external panel can enumerate well after the built-in.
    public static let wakeLayoutWindow: TimeInterval = 90
}

public enum DisplayRestorePolicy {
    /// Launch and wake restore even when the display key is unchanged, because macOS
    /// has put the windows back in their default places. A later screen event restores
    /// only when the connected set actually changed, so a stray notification does not
    /// yank windows the user just moved.
    public static func shouldRestore(
        autoRestore: Bool,
        hasDisplays: Bool,
        keyChanged: Bool,
        restoreEvenIfUnchanged: Bool
    ) -> Bool {
        guard autoRestore, hasDisplays else { return false }
        return restoreEvenIfUnchanged || keyChanged
    }
}

public enum PointerDrag {
    /// A window drag holds a mouse button down. `NSEvent.pressedMouseButtons` is the mask.
    public static func isInProgress(pressedMouseButtons: Int) -> Bool {
        pressedMouseButtons != 0
    }
}

/// At launch there is no in-memory snapshot. The last saved layout is the
/// setup to wait for when the screens that are connected now are a subset of it.
public enum LaunchDisplayBaseline {
    public static func displays(
        snapshotDisplays: [DisplayDescriptor]?,
        savedLayoutsNewestFirst: [SavedLayout]
    ) -> [DisplayDescriptor] {
        if let snapshotDisplays, !snapshotDisplays.isEmpty {
            return snapshotDisplays
        }
        if let newest = savedLayoutsNewestFirst.first(where: { layout in
            !layout.windows.isEmpty
                && !layout.displays.isEmpty
                && !layout.displays.allSatisfy { DisplayIdentity.isPlaceholder($0) }
        }) {
            return newest.displays
        }
        return []
    }

    public static func tokens(from displays: [DisplayDescriptor]) -> [String] {
        displays.map { DisplayIdentity.token(for: $0) }
    }
}

public enum DisplaySubset {
    /// Every current token occurs in `earlier`, and `earlier` still has at least one
    /// token left over. Order does not matter. An empty current set is a strict
    /// subset of a non-empty earlier set.
    public static func isStrictSubset(current: [String], of earlier: [String]) -> Bool {
        guard earlier.count > current.count else { return false }
        var remaining = earlier
        for token in current {
            guard let index = remaining.firstIndex(of: token) else { return false }
            remaining.remove(at: index)
        }
        return true
    }
}

/// One restore for a burst of wake, screen-wake, unlock, and display-change signals.
///
/// The app keeps a single quiet timer. `note` restarts it. `evaluate` runs once the
/// displays have been still for `DisplayRestoreTiming.debounce`. A second evaluation
/// for a restore that is already running or that just ran for the same display key
/// does not move windows again. A later key does.
public struct DisplayRestoreCoalescer: Equatable, Sendable {
    public enum Signal: Equatable, Sendable {
        /// Login or Accessibility granted after launch. Same rule as a wake.
        case launch
        /// `NSWorkspace.didWakeNotification`.
        case wake
        /// `NSWorkspace.screensDidWakeNotification`. Displays often come back here
        /// without a second system wake.
        case screensWake
        /// Distributed `com.apple.screenIsUnlocked`. Re-reads the setup when displays
        /// appear at unlock. On its own it does not restore an unchanged layout.
        case sessionUnlock
        /// `didChangeScreenParametersNotification` or `CGDisplayRegisterReconfigurationCallback`.
        case displayChange

        /// Launch, system wake, and screen wake put windows back where macOS left them,
        /// so the saved layout applies even when the display key did not change.
        public var restoresUnchangedLayout: Bool {
            switch self {
            case .launch, .wake, .screensWake:
                return true
            case .sessionUnlock, .displayChange:
                return false
            }
        }

        /// System wake, display wake, unlock, and launch can see a strict subset of
        /// the previous screens while an external panel is still enumerating.
        public var waitsForMissingDisplays: Bool {
            switch self {
            case .launch, .wake, .screensWake, .sessionUnlock:
                return true
            case .displayChange:
                return false
            }
        }

        public var logName: String {
            switch self {
            case .launch:
                return "wake signal launch"
            case .wake:
                return "wake signal system wake"
            case .screensWake:
                return "wake signal screens wake"
            case .sessionUnlock:
                return "wake signal unlock"
            case .displayChange:
                return "display change"
            }
        }
    }

    public enum Schedule: Equatable, Sendable {
        /// Restart the quiet timer. The generation identifies this attempt.
        case arm(generation: Int)
        /// This signal is already covered by the quiet timer or the restore in flight.
        case coalesced(generation: Int)
    }

    public struct Probe: Equatable, Sendable {
        public var autoRestore: Bool
        public var displayKey: String?
        public var hasSavedLayout: Bool
        public var dragInProgress: Bool
        public var keyChanged: Bool
        public var now: TimeInterval
        /// Identity tokens for the screens connected at this decision.
        public var currentDisplayTokens: [String]
        /// Identity tokens for the setup that was connected before this wake.
        public var preWakeDisplayTokens: [String]
        /// True when that pre-wake setup has a saved layout worth waiting for.
        public var preWakeHasSavedLayout: Bool

        public init(
            autoRestore: Bool,
            displayKey: String?,
            hasSavedLayout: Bool,
            dragInProgress: Bool,
            keyChanged: Bool,
            now: TimeInterval,
            currentDisplayTokens: [String] = [],
            preWakeDisplayTokens: [String] = [],
            preWakeHasSavedLayout: Bool = false
        ) {
            self.autoRestore = autoRestore
            self.displayKey = displayKey
            self.hasSavedLayout = hasSavedLayout
            self.dragInProgress = dragInProgress
            self.keyChanged = keyChanged
            self.now = now
            self.currentDisplayTokens = currentDisplayTokens
            self.preWakeDisplayTokens = preWakeDisplayTokens
            self.preWakeHasSavedLayout = preWakeHasSavedLayout
        }
    }

    public enum DecisionReason: Equatable, Sendable, CustomStringConvertible {
        case staleGeneration
        case autoRestoreDisabled
        case waitingForDisplays
        case waitingForMissingDisplay
        case noDisplays
        case noSavedLayout
        case sameSetupCoalesced
        case unchangedLayout
        case dragInProgress
        case wakeRestore
        case keyChanged
        case subsetTimedOut

        public var description: String {
            switch self {
            case .staleGeneration:
                return "stale generation"
            case .autoRestoreDisabled:
                return "auto-restore is off"
            case .waitingForDisplays:
                return "waiting for displays"
            case .waitingForMissingDisplay:
                return "current displays are a strict subset of the pre-wake setup"
            case .noDisplays:
                return "no displays before the wake window ended"
            case .noSavedLayout:
                return "no saved layout"
            case .sameSetupCoalesced:
                return "this setup was just restored"
            case .unchangedLayout:
                return "display setup is unchanged"
            case .dragInProgress:
                return "pointer button is down"
            case .wakeRestore:
                return "wake restores this setup"
            case .keyChanged:
                return "display setup changed"
            case .subsetTimedOut:
                return "missing display did not return before the wake window ended"
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case restore(key: String, generation: Int)
        case deferUntilDragEnds(generation: Int)
        case waitForDisplays(generation: Int)
        case skip
    }

    /// What to do after a restore apply finishes.
    public enum Finished: Equatable, Sendable {
        case idle
        /// The display key changed while windows were moving. One more quiet wait.
        case arm(generation: Int)
    }

    public private(set) var generation: Int

    private enum Phase: Equatable, Sendable {
        case idle
        case waiting(wakeLike: Bool)
        case deferred(wakeLike: Bool)
        case restoring(key: String)
    }

    private var phase: Phase = .idle
    private var followUp = false
    private var satisfiedKey: String?
    private var satisfiedUntil: TimeInterval = -1
    private var restoreUnchangedUntil: TimeInterval = -1
    /// Deadline for waiting out a strict subset of the pre-wake screens.
    private var missingDisplayWaitUntil: TimeInterval = -1
    /// Why the most recent `evaluate` returned what it did.
    public private(set) var lastDecisionReason: DecisionReason = .staleGeneration

    public init() {
        generation = 0
    }

    /// Record one observer signal. Wake, screen wake, unlock, and display change
    /// all come through here so they share one timer.
    public mutating func note(_ signal: Signal, at now: TimeInterval) -> Schedule {
        if signal.restoresUnchangedLayout {
            if case .idle = phase, now > satisfiedUntil {
                satisfiedKey = nil
            }
            restoreUnchangedUntil = max(restoreUnchangedUntil, now + DisplayRestoreTiming.wakeLayoutWindow)
        }
        if signal.waitsForMissingDisplays {
            missingDisplayWaitUntil = max(missingDisplayWaitUntil, now + DisplayRestoreTiming.wakeLayoutWindow)
        }
        switch phase {
        case .restoring:
            // A display event during the apply is remembered. Wake notifications
            // for the same cycle are not a second restore. `restoreFinished`
            // starts the follow-up only if the key actually changed.
            if signal == .displayChange || signal == .sessionUnlock {
                followUp = true
            }
            return .coalesced(generation: generation)
        case .waiting(let wakeLike), .deferred(let wakeLike):
            generation += 1
            phase = .waiting(wakeLike: wakeLike || signal.restoresUnchangedLayout)
            return .arm(generation: generation)
        case .idle:
            generation += 1
            phase = .waiting(wakeLike: signal.restoresUnchangedLayout)
            return .arm(generation: generation)
        }
    }

    /// True when `evaluate` for this quiet-timer generation would change state.
    public func accepts(_ generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        switch phase {
        case .waiting, .deferred:
            return true
        case .idle, .restoring:
            return false
        }
    }

    /// A quiet wait or a drag deferral has not been decided yet.
    /// Manual Restore checks this before cancelling that wait.
    public var hasPendingAutomaticWait: Bool {
        switch phase {
        case .waiting, .deferred:
            return true
        case .idle, .restoring:
            return false
        }
    }

    /// The wake subset-wait is still inside its deadline. Manual Restore does not
    /// block on it; the caller can arm the same wait again after the move.
    public func missingDisplayWaitIsOpen(at now: TimeInterval) -> Bool {
        missingDisplayWaitUntil >= 0 && now <= missingDisplayWaitUntil
    }

    /// Make the current quiet timer stale so a wake subset-wait cannot run
    /// instead of a manual Restore or hold that Restore behind the wait.
    /// The missing-display deadline is cleared so a display change is not still
    /// held for a monitor the user chose not to wait for. Layout files are not touched.
    /// True from a `.restore` decision until `restoreFinished`. A restore that was
    /// decided but could not start must still call `restoreFinished`, or every later
    /// wake and display change is coalesced into a restore that never ends.
    public var isRestoring: Bool {
        if case .restoring = phase { return true }
        return false
    }

    public mutating func beginManualRestore() {
        generation += 1
        followUp = false
        missingDisplayWaitUntil = -1
        switch phase {
        case .waiting, .deferred, .restoring:
            phase = .idle
        case .idle:
            break
        }
    }

    /// Decide once the displays have been quiet. A mismatched generation is ignored.
    ///
    /// A wake, screen wake, or unlock whose screens are a strict subset of the
    /// pre-wake setup waits out `DisplayRestoreTiming.wakeLayoutWindow` instead of
    /// applying the smaller layout. The smaller layout is the fallback when the
    /// missing screen never returns.
    public mutating func evaluate(_ generation: Int, _ probe: Probe) -> Decision {
        let decision = decide(generation, probe)
        switch decision {
        case .waitForDisplays, .deferUntilDragEnds:
            break
        case .restore, .skip:
            // The wake has been handled. A screen unplugged after this is a real
            // unplug, not a screen that is late to wake, so it must not wait 90 s.
            if lastDecisionReason != .staleGeneration {
                missingDisplayWaitUntil = -1
            }
        }
        return decision
    }

    private mutating func decide(_ generation: Int, _ probe: Probe) -> Decision {
        guard generation == self.generation else {
            lastDecisionReason = .staleGeneration
            return .skip
        }
        let phaseWake: Bool
        switch phase {
        case .waiting(let wakeLike), .deferred(let wakeLike):
            phaseWake = wakeLike
        case .idle, .restoring:
            lastDecisionReason = .staleGeneration
            return .skip
        }
        let wakeLike = phaseWake || (satisfiedKey == nil && probe.now <= restoreUnchangedUntil)

        guard probe.autoRestore else {
            phase = .idle
            lastDecisionReason = .autoRestoreDisabled
            return .skip
        }
        if shouldWaitForMissingDisplays(probe) {
            self.generation += 1
            phase = .waiting(wakeLike: true)
            lastDecisionReason = .waitingForMissingDisplay
            return .waitForDisplays(generation: self.generation)
        }
        guard let key = probe.displayKey, !key.isEmpty else {
            if probe.now <= restoreUnchangedUntil {
                self.generation += 1
                phase = .waiting(wakeLike: true)
                lastDecisionReason = .waitingForDisplays
                return .waitForDisplays(generation: self.generation)
            }
            phase = .idle
            lastDecisionReason = .noDisplays
            return .skip
        }
        guard probe.hasSavedLayout else {
            phase = .idle
            lastDecisionReason = .noSavedLayout
            return .skip
        }
        if satisfiedKey == key, probe.now <= satisfiedUntil {
            phase = .idle
            lastDecisionReason = .sameSetupCoalesced
            return .skip
        }
        let allowed = DisplayRestorePolicy.shouldRestore(
            autoRestore: true,
            hasDisplays: true,
            keyChanged: probe.keyChanged,
            restoreEvenIfUnchanged: wakeLike
        )
        guard allowed else {
            phase = .idle
            lastDecisionReason = .unchangedLayout
            return .skip
        }
        if probe.dragInProgress {
            phase = .deferred(wakeLike: wakeLike)
            lastDecisionReason = .dragInProgress
            return .deferUntilDragEnds(generation: generation)
        }
        phase = .restoring(key: key)
        satisfiedKey = key
        satisfiedUntil = probe.now + DisplayRestoreTiming.sameSetupCoalesce
        if subsetWaitTimedOut(probe) {
            lastDecisionReason = .subsetTimedOut
        } else if wakeLike && !probe.keyChanged {
            lastDecisionReason = .wakeRestore
        } else {
            lastDecisionReason = .keyChanged
        }
        return .restore(key: key, generation: generation)
    }

    /// True while a wake window is open and the connected screens are a proper
    /// subset of the pre-wake setup that has a saved layout.
    private func shouldWaitForMissingDisplays(_ probe: Probe) -> Bool {
        guard probe.preWakeHasSavedLayout else { return false }
        guard missingDisplayWaitUntil >= 0, probe.now <= missingDisplayWaitUntil else { return false }
        return DisplaySubset.isStrictSubset(
            current: probe.currentDisplayTokens,
            of: probe.preWakeDisplayTokens
        )
    }

    private func subsetWaitTimedOut(_ probe: Probe) -> Bool {
        guard missingDisplayWaitUntil >= 0, probe.now > missingDisplayWaitUntil else { return false }
        guard probe.preWakeHasSavedLayout else { return false }
        return DisplaySubset.isStrictSubset(
            current: probe.currentDisplayTokens,
            of: probe.preWakeDisplayTokens
        )
    }

    /// Drop a display-change follow-up when the settled key matches the restore
    /// that just finished, so a flicker does not schedule a second pass.
    public mutating func cancelFollowUp() {
        followUp = false
    }

    /// The apply finished. A display change recorded while it ran, or a key that
    /// no longer matches, becomes one new quiet wait. The same key stays put.
    public mutating func restoreFinished() -> Finished {
        let follow = followUp
        followUp = false
        guard case .restoring = phase else { return .idle }
        guard follow else {
            phase = .idle
            return .idle
        }
        generation += 1
        phase = .waiting(wakeLike: false)
        return .arm(generation: generation)
    }

    /// A decided restore returned before moving any windows (for example,
    /// Accessibility was not granted yet or no screens were ready). Release
    /// the restoring phase and clear `satisfiedKey` so the same setup is not
    /// suppressed by `sameSetupCoalesce` when it becomes ready moments later.
    public mutating func restoreAborted() -> Finished {
        if case .restoring(let key) = phase, satisfiedKey == key {
            satisfiedKey = nil
            satisfiedUntil = -1
        }
        return restoreFinished()
    }
}

public enum LayoutCatalog {
    /// The layout to apply for the displays that are connected now.
    ///
    /// The file stored under the current key wins. A file whose saved displays recompute
    /// to that key is next: older keys included the frame origin, which moves on replug.
    /// Files written before EDID identity are chosen by pixel size and scaled point size
    /// when the UUID no longer matches. The newest save wins when several files describe
    /// the same setup.
    public static func layout(for configuration: DisplayConfiguration, in layouts: [SavedLayout]) -> SavedLayout? {
        guard !configuration.displays.isEmpty else { return nil }
        // An empty file for the current key must not hide a layout that still
        // has windows, and it is not a layout to apply. The file stays on disk.
        let usable = layouts.filter { !$0.windows.isEmpty }
        let key = configuration.key
        if let exact = newest(usable.filter { $0.key == key }) {
            return exact
        }
        let recomputed = usable.filter { candidate in
            !candidate.displays.isEmpty && DisplayConfiguration(displays: candidate.displays).key == key
        }
        if let match = newest(recomputed) {
            return match
        }
        let geometry = DisplayConfigKey.geometrySignature(configuration.displays)
        let currentUUIDs = Set(
            configuration.displays.map {
                $0.uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty }
        )
        let legacy = usable.filter { candidate in
            guard !candidate.displays.isEmpty else { return false }
            guard candidate.displays.allSatisfy({ !DisplayIdentity.usesEDID($0) }) else { return false }
            return DisplayConfigKey.geometrySignature(candidate.displays) == geometry
        }
        let overlapping = legacy.filter { candidate in
            candidate.displays.contains { display in
                let uuid = display.uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !uuid.isEmpty && currentUUIDs.contains(uuid)
            }
        }
        if !overlapping.isEmpty {
            return newest(overlapping)
        }
        // A pre-EDID file still loads after a reboot, when UUIDs change. If the
        // current panels report EDID and every saved name is present and none of
        // those names match, this is a different desk of the same size.
        let named = legacy.filter { namesAreCompatible(saved: $0.displays, current: configuration.displays) }
        if configuration.displays.contains(where: DisplayIdentity.usesEDID) {
            return newest(named)
        }
        return newest(legacy)
    }

    /// Names distinguish two desks only when both sides recorded them.
    private static func namesAreCompatible(saved: [DisplayDescriptor], current: [DisplayDescriptor]) -> Bool {
        let savedNames = Set(saved.compactMap { normalizedName($0.name) })
        let currentNames = Set(current.compactMap { normalizedName($0.name) })
        if savedNames.isEmpty || currentNames.isEmpty { return true }
        return !savedNames.isDisjoint(with: currentNames)
    }

    private static func normalizedName(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func newest(_ layouts: [SavedLayout]) -> SavedLayout? {
        layouts.max { lhs, rhs in
            if lhs.savedAt != rhs.savedAt { return lhs.savedAt < rhs.savedAt }
            return lhs.key < rhs.key
        }
    }
}

public enum WindowPlacement {
    /// Moves a saved Cocoa frame onto the same physical display in the current arrangement.
    /// The saved and current origins can disagree after a reboot or a change of which display is primary.
    public static func frame(
        _ saved: WMRect,
        savedDisplays: [DisplayDescriptor],
        currentDisplays: [DisplayDescriptor]
    ) -> WMRect {
        guard let source = display(containingCenterOf: saved, among: savedDisplays) ?? nearest(to: saved, among: savedDisplays),
              let target = counterpart(of: source, among: savedDisplays, in: currentDisplays)
        else {
            return saved
        }
        return WMRect(
            x: saved.x + (target.frame.x - source.frame.x),
            y: saved.y + (target.frame.y - source.frame.y),
            width: saved.width,
            height: saved.height
        )
    }

    public static func placing(
        _ windows: [WindowRecord],
        savedDisplays: [DisplayDescriptor],
        currentDisplays: [DisplayDescriptor],
        visibleFrames: [WMRect] = []
    ) -> [WindowRecord] {
        windows.map { window in
            var placed = window
            placed.frame = frame(window.frame, savedDisplays: savedDisplays, currentDisplays: currentDisplays)
            placed.frame = fitting(placed.frame, into: visibleFrames)
            return placed
        }
    }

    /// A window larger than the usable area of its screen is shrunk to that area and
    /// kept on the screen, which is what macOS does to it anyway. Asking for the larger
    /// frame only makes the move look like a failure. A window that fits is unchanged,
    /// even when it hangs off an edge.
    public static func fitting(_ frame: WMRect, into visibleFrames: [WMRect]) -> WMRect {
        guard !visibleFrames.isEmpty else { return frame }
        let centerX = frame.x + frame.width / 2
        let centerY = frame.y + frame.height / 2
        let area = visibleFrames.first { area in
            centerX >= area.x && centerX < area.x + area.width
                && centerY >= area.y && centerY < area.y + area.height
        } ?? visibleFrames.min { lhs, rhs in
            distanceSquared(centerX, centerY, lhs) < distanceSquared(centerX, centerY, rhs)
        }!
        guard frame.width > area.width || frame.height > area.height else { return frame }
        let width = min(frame.width, area.width)
        let height = min(frame.height, area.height)
        let x = min(max(frame.x, area.x), area.x + area.width - width)
        let y = min(max(frame.y, area.y), area.y + area.height - height)
        return WMRect(x: x, y: y, width: width, height: height)
    }

    private static func display(containingCenterOf rect: WMRect, among displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        let centerX = rect.x + rect.width / 2
        let centerY = rect.y + rect.height / 2
        return displays.first { display in
            let frame = display.frame
            return centerX >= frame.x
                && centerX < frame.x + frame.width
                && centerY >= frame.y
                && centerY < frame.y + frame.height
        }
    }

    private static func nearest(to rect: WMRect, among displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        let centerX = rect.x + rect.width / 2
        let centerY = rect.y + rect.height / 2
        return displays.min { lhs, rhs in
            let left = distanceSquared(centerX, centerY, lhs.frame)
            let right = distanceSquared(centerX, centerY, rhs.frame)
            if left != right { return left < right }
            return DisplayIdentity.token(for: lhs) < DisplayIdentity.token(for: rhs)
        }
    }

    private static func distanceSquared(_ x: Double, _ y: Double, _ frame: WMRect) -> Double {
        let dx = x - (frame.x + frame.width / 2)
        let dy = y - (frame.y + frame.height / 2)
        return dx * dx + dy * dy
    }

    private static func counterpart(
        of source: DisplayDescriptor,
        among saved: [DisplayDescriptor],
        in current: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        let token = DisplayIdentity.token(for: source)
        if let matched = aligned(source, saved: saved, current: current, matches: { DisplayIdentity.token(for: $0) == token }) {
            return matched
        }
        return aligned(source, saved: saved, current: current, matches: { sameGeometry($0, source) })
    }

    private static func aligned(
        _ source: DisplayDescriptor,
        saved: [DisplayDescriptor],
        current: [DisplayDescriptor],
        matches: (DisplayDescriptor) -> Bool
    ) -> DisplayDescriptor? {
        let savedGroup = saved.filter(matches)
        let currentGroup = current.filter(matches)
        guard savedGroup.contains(source) else { return nil }
        if savedGroup.count > 1 || currentGroup.count > 1 {
            return disambiguate(source, savedGroup: savedGroup, currentGroup: currentGroup)
        }
        let savedOrdered = savedGroup.sorted(by: leftToRight)
        let currentOrdered = currentGroup.sorted(by: leftToRight)
        guard let index = savedOrdered.firstIndex(of: source), index < currentOrdered.count else { return nil }
        return currentOrdered[index]
    }

    /// Two panels with the same EDID token (often serial 0) cannot be told apart
    /// by identity alone. UUID is stable for this boot, so a swap in Displays
    /// settings still follows the physical panel. If the UUID changed, left-to-right
    /// is used only while the arrangement is unchanged; otherwise the window stays
    /// on the display whose origin is closest to the saved origin.
    private static func disambiguate(
        _ source: DisplayDescriptor,
        savedGroup: [DisplayDescriptor],
        currentGroup: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        let sourceUUID = source.uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !sourceUUID.isEmpty {
            let uuidMatches = currentGroup.filter {
                $0.uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sourceUUID
            }
            if uuidMatches.count == 1 {
                return uuidMatches[0]
            }
        }
        if arrangementUnchanged(saved: savedGroup, current: currentGroup) {
            let savedOrdered = savedGroup.sorted(by: leftToRight)
            let currentOrdered = currentGroup.sorted(by: leftToRight)
            guard let index = savedOrdered.firstIndex(of: source), index < currentOrdered.count else { return nil }
            return currentOrdered[index]
        }
        return currentGroup.min { lhs, rhs in
            originDistance(source.frame, lhs.frame) < originDistance(source.frame, rhs.frame)
        }
    }

    private static func arrangementUnchanged(saved: [DisplayDescriptor], current: [DisplayDescriptor]) -> Bool {
        let savedOrdered = saved.sorted(by: leftToRight)
        let currentOrdered = current.sorted(by: leftToRight)
        guard savedOrdered.count == currentOrdered.count else { return false }
        for (savedDisplay, currentDisplay) in zip(savedOrdered, currentOrdered) {
            if savedDisplay.frame.x != currentDisplay.frame.x || savedDisplay.frame.y != currentDisplay.frame.y {
                // Origins can jitter by a point on replug. A swap moves them much farther.
                if abs(savedDisplay.frame.x - currentDisplay.frame.x) > 8
                    || abs(savedDisplay.frame.y - currentDisplay.frame.y) > 8 {
                    return false
                }
            }
        }
        return true
    }

    private static func originDistance(_ lhs: WMRect, _ rhs: WMRect) -> Double {
        let dx = lhs.x - rhs.x
        let dy = lhs.y - rhs.y
        return dx * dx + dy * dy
    }

    private static func sameGeometry(_ candidate: DisplayDescriptor, _ source: DisplayDescriptor) -> Bool {
        candidate.pixelWidth == source.pixelWidth
            && candidate.pixelHeight == source.pixelHeight
            && DisplayConfigKey.quantizedPoints(candidate.frame.width) == DisplayConfigKey.quantizedPoints(source.frame.width)
            && DisplayConfigKey.quantizedPoints(candidate.frame.height) == DisplayConfigKey.quantizedPoints(source.frame.height)
    }

    private static func leftToRight(_ lhs: DisplayDescriptor, _ rhs: DisplayDescriptor) -> Bool {
        if lhs.frame.x != rhs.frame.x { return lhs.frame.x < rhs.frame.x }
        if lhs.frame.y != rhs.frame.y { return lhs.frame.y < rhs.frame.y }
        return DisplayIdentity.token(for: lhs) < DisplayIdentity.token(for: rhs)
    }
}
