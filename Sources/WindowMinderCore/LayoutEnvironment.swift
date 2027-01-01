import Foundation

struct LayoutAutomationSettings: Equatable {
    var autoRestore: Bool
    var saveBeforeDisplayChange: Bool
    var periodicAutoSave: Bool
    var ignoredBundleIdentifiers: Set<String>
}

enum AXTrace: Sendable {
    case store
    case snapshot
}

struct AXCaptureReport: Sendable {
    var windows: [WindowRecord]
    var appsScanned: Int
    var appsTimedOut: Int
    var timedOutBundleIdentifiers: Set<String>
    var runningBundleIdentifiers: Set<String>
    var unseenWindowCountByBundle: [String: Int]
    var elapsedMilliseconds: Int
    /// Frames of the windows counted in `unseenWindowCountByBundle`, in Cocoa coordinates.
    var unseenFramesByBundle: [String: [WMRect]] = [:]
}

struct AXRestoreReport: Sendable {
    var summary: RestoreSummary
    var elapsedMilliseconds: Int
    var bundlesWithLiveWindows: [String]
    /// Saved windows that moved, or that were left minimized on purpose.
    /// A window that was found but could not be moved is not included, so the
    /// caller can retry it.
    var matchedSaved: [WindowRecord]
    /// Saved windows that were paired with a live window and could not be moved.
    var failedSaved: [WindowRecord]
    /// Saved windows left alone because their live window no longer had the
    /// frame the caller expected.
    var changedSaved: [WindowRecord] = []
}

@MainActor
protocol LayoutAccessibility: AnyObject {
    var isTrusted: Bool { get }
    func beginWindowWork()
    func endWindowWork()
    func scanTargets(ignoredBundleIdentifiers: Set<String>) -> [ScanCandidate]
    func restoreTargets(for saved: [WindowRecord], ignoredBundleIdentifiers: Set<String>) -> [ScanCandidate]
}

@MainActor
protocol LayoutDisplays {
    func current() -> DisplayConfiguration
    func isDisturbed() -> Bool
    func primaryHeight() -> Double
    func visibleFrames() -> [WMRect]
}

/// Window reads and moves. `expectedLiveFrames` maps a live window index to the
/// frame it must still have; a window that moved since is reported in `changedSaved`.
protocol LayoutWindowWork {
    func capture(targets: [ScanCandidate], primaryHeight: Double, trace: AXTrace) async -> AXCaptureReport
    func restore(
        targets: [ScanCandidate],
        saved: [WindowRecord],
        alreadySettled: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        primaryHeight: Double,
        expectedLiveFrames: [Int: WMRect]?
    ) async -> AXRestoreReport
}

enum LayoutSystemEvent {
    case screenParametersChanged
    case wake
    case screensWake
    case sessionUnlock
    case appLaunched(String?)
    case appActivated(String?)
}

/// Input and focus, used to tell whether the user has started using an app.
struct UserInputState {
    var frontmostBundleIdentifier: String?
    /// Seconds since the last key press, click, or scroll.
    var secondsSinceInput: TimeInterval
    /// Seconds since the last mouse drag, the usual way a window is moved.
    var secondsSinceDrag: TimeInterval = .infinity
}

@MainActor
protocol LayoutSystem {
    func observe(_ handler: @escaping @MainActor (LayoutSystemEvent) -> Void)
    var pressedMouseButtons: Int { get }
    func userInput() -> UserInputState
    func log(_ message: String, isError: Bool)
}

/// Intervals the coordinator waits. Tests shorten them.
struct LayoutTiming {
    var periodicSaveInterval: TimeInterval = 120
    var debounce: TimeInterval = DisplayRestoreTiming.debounce
    var snapshotBackstop: TimeInterval = SnapshotSchedule.backstopInterval
    var snapshotGap: TimeInterval = SnapshotSchedule.minimumGap
    var activityDelay: TimeInterval = SnapshotSchedule.activityDelay
    var retryInterval: TimeInterval = LateWindowRetry.interval
    var retryDuration: TimeInterval = LateWindowRetry.duration
    var launchDelay: TimeInterval = 0.8
    var launchSettle: TimeInterval = 0.4
    var launchPoll: TimeInterval = 1
    var launchWatch: TimeInterval = LateAppLaunchRestore.watchDuration
    var holdSettle: TimeInterval = LateAppLaunchRestore.holdSettleDuration
    var dragRecheck: TimeInterval = 0.2
}
