import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

/// Simulated displays, apps, and input for the real coordinator.
@MainActor
private final class FakeDesk: LayoutAccessibility, LayoutDisplays, LayoutSystem {
    var isTrusted = true
    var screens: [DisplayDescriptor] = []
    var apps: [String: [WindowRecord]] = [:]
    var unseen: [String: [WMRect]] = [:]
    var timedOut: Set<String> = []
    var failing: Set<String> = []
    var captures = 0
    var moves: [String] = []
    var frontmost: String?
    var lastInput: TimeInterval?
    var lastDrag: TimeInterval?
    var afterCapture: (([WindowRecord]) -> Void)?
    var handler: (@MainActor (LayoutSystemEvent) -> Void)?

    private var candidates: [ScanCandidate] {
        apps.keys.sorted().enumerated().map {
            ScanCandidate(processIdentifier: Int32($0.offset + 10), bundleIdentifier: $0.element,
                          isHidden: false, isTerminated: false, activationPolicy: .regular)
        }
    }

    func beginWindowWork() {}
    func endWindowWork() {}
    func scanTargets(ignoredBundleIdentifiers: Set<String>) -> [ScanCandidate] {
        WindowScanFilter.appsToScan(candidates, ignoredBundleIdentifiers: ignoredBundleIdentifiers)
    }
    func restoreTargets(for saved: [WindowRecord], ignoredBundleIdentifiers: Set<String>) -> [ScanCandidate] {
        WindowScanFilter.appsToRestore(candidates, saved: saved, ignoredBundleIdentifiers: ignoredBundleIdentifiers)
    }
    func current() -> DisplayConfiguration { DisplayConfiguration(displays: screens) }
    func isDisturbed() -> Bool { screens.isEmpty }
    func primaryHeight() -> Double { PrimaryDisplayHeight.points(frames: screens.map(\.frame)) }
    func visibleFrames() -> [WMRect] { screens.map(\.frame) }
    func observe(_ handler: @escaping @MainActor (LayoutSystemEvent) -> Void) { self.handler = handler }
    var pressedMouseButtons: Int { 0 }
    func userInput() -> UserInputState {
        UserInputState(
            frontmostBundleIdentifier: frontmost,
            secondsSinceInput: lastInput.map { ProcessInfo.processInfo.systemUptime - $0 } ?? .infinity,
            secondsSinceDrag: lastDrag.map { ProcessInfo.processInfo.systemUptime - $0 } ?? .infinity
        )
    }
    func log(_ message: String, isError: Bool) {}

    func send(_ event: LayoutSystemEvent) { handler?(event) }
    func show(_ screens: [DisplayDescriptor]) {
        self.screens = screens
        send(.screenParametersChanged)
    }
    func launch(_ bundle: String, _ windows: [WindowRecord] = []) {
        apps[bundle] = windows
        send(.appLaunched(bundle))
    }
    func type() { lastInput = ProcessInfo.processInfo.systemUptime }
    func focus(_ bundle: String) {
        frontmost = bundle
        send(.appActivated(bundle))
    }
    func drag(_ bundle: String, to window: WindowRecord) {
        apps[bundle] = [window]
        lastDrag = ProcessInfo.processInfo.systemUptime
        lastInput = lastDrag
    }
    func liveX(_ bundle: String) -> Double? { apps[bundle]?.first?.frame.x }

    func capture(_ targets: [ScanCandidate]) -> AXCaptureReport {
        captures += 1
        let bundles = Set(targets.map(\.bundleIdentifier))
        let unread = bundles.intersection(timedOut)
        let windows = WindowBundleIndex.reindexing(
            targets.filter { !unread.contains($0.bundleIdentifier) }.flatMap { apps[$0.bundleIdentifier] ?? [] }
        )
        defer { afterCapture?(windows) }
        var counts: [String: Int] = [:]
        for bundle in bundles { counts[bundle] = unseen[bundle]?.count ?? 0 }
        return AXCaptureReport(
            windows: windows, appsScanned: bundles.count, appsTimedOut: unread.count,
            timedOutBundleIdentifiers: unread, runningBundleIdentifiers: bundles,
            unseenWindowCountByBundle: counts, elapsedMilliseconds: 0,
            unseenFramesByBundle: unseen.filter { bundles.contains($0.key) }
        )
    }

    func restore(_ targets: [ScanCandidate], _ saved: [WindowRecord], _ settled: [WindowRecord],
                 _ expected: [Int: WMRect]?) -> AXRestoreReport {
        var matched: [WindowRecord] = []
        var failed: [WindowRecord] = []
        var changed: [WindowRecord] = []
        for target in targets where !timedOut.contains(target.bundleIdentifier) {
            let bundle = target.bundleIdentifier
            let live = WindowBundleIndex.reindexing(apps[bundle] ?? [])
            let mine = saved.filter { $0.bundleIdentifier == bundle }
            let matches: [WindowMatch]
            if let expected {
                matches = LateAppLaunchRestore.guardedMatches(saved: mine, live: live, expected: expected)
                changed += mine.filter { record in !matches.contains { $0.saved == record } }
            } else {
                matches = LateWindowRetry.matchPending(
                    pending: mine, settled: settled.filter { $0.bundleIdentifier == bundle },
                    live: live.map { LiveWindow(record: $0) })
            }
            for match in matches {
                if failing.contains(bundle) {
                    // A missed move often leaves the window partway there.
                    apps[bundle]?[match.live.windowIndex].frame.x -= 150
                    failed.append(match.saved)
                    continue
                }
                apps[bundle]?[match.live.windowIndex].frame = match.saved.frame
                matched.append(match.saved)
                moves.append(bundle)
            }
        }
        return AXRestoreReport(
            summary: RestoreSummary(restored: matched.count, skipped: saved.count - matched.count,
                                    failed: failed.count, unresponsiveAppCount: 0),
            elapsedMilliseconds: 0, bundlesWithLiveWindows: [], matchedSaved: matched,
            failedSaved: failed, changedSaved: changed
        )
    }
}

private struct FakeWork: LayoutWindowWork {
    let desk: FakeDesk
    func capture(targets: [ScanCandidate], primaryHeight: Double, trace: AXTrace) async -> AXCaptureReport {
        await desk.capture(targets)
    }
    func restore(targets: [ScanCandidate], saved: [WindowRecord], alreadySettled: [WindowRecord],
                 ignoredBundleIdentifiers: Set<String>, primaryHeight: Double,
                 expectedLiveFrames: [Int: WMRect]?) async -> AXRestoreReport {
        await desk.restore(targets, saved, alreadySettled, expectedLiveFrames)
    }
}

@MainActor
final class LayoutCoordinatorTests: XCTestCase {
    private let a = LayoutCoordinatorTests.screen(1)
    private let b = LayoutCoordinatorTests.screen(2, x: 1920)
    private let c = LayoutCoordinatorTests.screen(3)
    private var desk: FakeDesk!
    private var store: LayoutStore!
    private var coordinator: LayoutCoordinator?

    nonisolated private static func screen(_ id: UInt32, x: Double = 0) -> DisplayDescriptor {
        DisplayDescriptor(uuid: "TEST-\(id)", frame: WMRect(x: x, y: 0, width: 1920, height: 1080),
                          pixelWidth: 1920, pixelHeight: 1080, vendorID: 1111, productID: 2000 + id, serialNumber: 7)
    }

    private func window(_ bundle: String, _ title: String, _ index: Int = 0, x: Double = 100) -> WindowRecord {
        WindowRecord(bundleIdentifier: bundle, windowTitle: title, windowIndex: index,
                     frame: WMRect(x: x, y: 100, width: 500, height: 600))
    }

    private func key(_ screens: [DisplayDescriptor]) -> String { DisplayConfiguration(displays: screens).key }

    private func prepare(_ screens: [DisplayDescriptor]? = nil) {
        desk = FakeDesk()
        desk.screens = screens ?? [a]
        store = LayoutStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-coordinator-\(UUID().uuidString)"))
    }

    private func finish() {
        coordinator?.stop()
        coordinator = nil
        desk.handler = nil
        try? FileManager.default.removeItem(at: store.directory)
    }

    private func save(_ screens: [DisplayDescriptor], _ windows: [WindowRecord], age: Double = 100) {
        try! store.save(SavedLayout(version: 1, key: key(screens), savedAt: Date(timeIntervalSinceNow: -age),
                                    displays: screens, windows: windows))
    }

    private func saved(_ screens: [DisplayDescriptor]) -> [WindowRecord]? {
        (try? store.load(key: key(screens)))?.windows
    }

    private func savedX(_ bundle: String, _ screens: [DisplayDescriptor]? = nil) -> Double? {
        saved(screens ?? [a])?.first { $0.bundleIdentifier == bundle }?.frame.x
    }

    private func start(auto: Bool = true, periodic: Bool = false, retry: Double = 0.15, watch: Double = 10,
                       debounce: Double = 0.1) {
        var timing = LayoutTiming()
        timing.periodicSaveInterval = 0.3
        timing.debounce = debounce
        timing.snapshotBackstop = 0.05
        timing.snapshotGap = 0.02
        timing.activityDelay = 0.02
        timing.retryInterval = 0.03
        timing.retryDuration = retry
        timing.launchDelay = 0.05
        timing.launchSettle = 0.05
        timing.launchPoll = 0.05
        timing.launchWatch = watch
        timing.holdSettle = 0.2
        let coordinator = LayoutCoordinator(
            accessibility: desk, displays: desk, work: FakeWork(desk: desk), system: desk,
            store: store, timing: timing,
            settings: { LayoutAutomationSettings(autoRestore: auto, saveBeforeDisplayChange: true,
                                                 periodicAutoSave: periodic, ignoredBundleIdentifiers: []) }
        )
        self.coordinator = coordinator
        coordinator.start()
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            if Date() > deadline { XCTFail("Timed out waiting for \(what)", file: file, line: line); return }
            await pause(0.02)
        }
    }

    private func snapshots(_ count: Int = 3, file: StaticString = #filePath, line: UInt = #line) async {
        let target = desk.captures + count
        await eventually("snapshots", file: file, line: line) { desk.captures >= target }
        await pause(0.03)
    }

    /// Starts, lets the launch restore and its retry finish, and waits for snapshots.
    private func startAndSettle(periodic: Bool = false, watch: Double = 10) async {
        start(periodic: periodic, watch: watch)
        await eventually("launch restore") { !desk.moves.isEmpty }
        await snapshots()
    }

    private func leave() async {
        let before = (try? store.load(key: key([a])))?.savedAt
        desk.show([c])
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline, (try? store.load(key: key([a])))?.savedAt == before { await pause(0.02) }
        await pause(0.05)
    }

    // MARK: M1

    func testSlowLaunchingAppIsRestored() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.launch("slow")
        await pause(0.5)
        XCTAssertFalse(desk.moves.contains("slow"))
        desk.apps["slow"] = [window("slow", "Slow", x: 700)]
        await eventually("slow app restore") { desk.liveX("slow") == 200 }
    }

    func testAppsLaunchedTogetherAreBothRestored() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("two", "Two", x: 200), window("three", "Three", x: 300)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.launch("two", [window("two", "Two", x: 700)])
        await pause(0.02)
        desk.launch("three", [window("three", "Three", x: 700)])
        await eventually("both restores") { desk.liveX("two") == 200 && desk.liveX("three") == 300 }
    }

    func testWindowTheUserStartedUsingIsNotMoved() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.focus("slow")
        desk.launch("slow")
        await pause(0.3)
        desk.apps["slow"] = [window("slow", "Slow", x: 700)]
        desk.type()
        await pause(0.5)
        XCTAssertEqual(desk.liveX("slow"), 700)

        // Untouched, the saved frame survives. Once the user moves it, theirs wins.
        await snapshots()
        await pause(0.3)
        desk.drag("slow", to: window("slow", "Slow", x: 1000))
        await snapshots()
        await leave()
        XCTAssertEqual(savedX("slow"), 1000)
    }

    func testUseIsRememberedAfterSwitchingAway() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.focus("slow")
        desk.afterCapture = { [desk] seen in
            guard seen.map(\.bundleIdentifier) == ["slow"] else { return }
            desk?.afterCapture = nil
            desk?.type()
            desk?.focus("one")
        }
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await pause(0.4)
        XCTAssertEqual(desk.liveX("slow"), 700)
    }

    func testLaterSiblingOfLaunchedAppIsRestored() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "First", 0, x: 200), window("slow", "Second", 1, x: 800)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.launch("slow", [window("slow", "First", x: 500)])
        await eventually("first window") { desk.liveX("slow") == 200 }
        desk.apps["slow"]?.append(window("slow", "Second", 1, x: 500))
        await eventually("second window") { desk.apps["slow"]?.last?.frame.x == 800 }
        XCTAssertEqual(desk.moves.filter { $0 == "slow" }.count, 2)
    }

    func testLaterSiblingNeverMovesARestoredWindowAgain() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Inbox", 0, x: 200), window("slow", "Docs", 1, x: 900)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.launch("slow", [window("slow", "Loading", x: 400)])
        await eventually("first window") { desk.liveX("slow") == 200 }
        desk.apps["slow"]?.insert(window("slow", "Start", x: 450), at: 0)
        await eventually("second window") { desk.liveX("slow") == 900 }
        XCTAssertEqual(desk.apps["slow"]?.last?.frame.x, 200)
    }

    func testWindowMovedDuringSettleIsNotMoved() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        let moved = window("slow", "Renamed", x: 1100)
        desk.afterCapture = { [desk] seen in
            if seen.map(\.bundleIdentifier) == ["slow"] { desk?.apps["slow"] = [moved] }
        }
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await pause(0.4)
        XCTAssertFalse(desk.moves.contains("slow"))
    }

    func testGivingUpKeepsSavedFrameForLoadingAndTimedOutApps() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200), window("busy", "Busy", x: 300)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle(watch: 0.3)
        desk.timedOut = ["busy"]
        desk.focus("slow")
        desk.launch("slow")
        desk.launch("busy", [window("busy", "Busy", x: 800)])
        await pause(0.7)
        desk.timedOut = []
        desk.apps["slow"] = [window("slow", "Slow", x: 700)]
        await snapshots()
        // The app adjusting itself, even while frontmost, is not the user.
        await pause(0.3)
        desk.type()
        desk.apps["slow"] = [window("slow", "Slow", x: 650)]
        await snapshots()
        XCTAssertEqual(desk.moves, ["one"])
        await leave()
        XCTAssertEqual(savedX("slow"), 200)
        XCTAssertEqual(savedX("busy"), 300)
    }

    func testFailedLateMoveKeepsSavedFrame() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        desk.failing = ["slow"]
        desk.focus("slow")
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await pause(0.4)
        await snapshots()
        await leave()
        XCTAssertEqual(savedX("slow"), 200)
    }

    func testRelaunchAfterGivingUpRestores() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle(watch: 0.8)
        desk.launch("slow")
        await pause(1.2)
        desk.apps["slow"] = nil
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await eventually("relaunch restore") { desk.liveX("slow") == 200 }
    }

    // MARK: M2

    func testPeriodicSaveKeepsWatchingForLaterApps() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle(periodic: true)
        desk.apps["one"] = [window("one", "One", x: 400)]
        await eventually("periodic save") { savedX("one") == 400 }
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await eventually("late restore") { desk.liveX("slow") == 200 }
    }

    func testExplicitStoreStillCancelsLaterRestores() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("slow", "Slow", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle()
        _ = await coordinator?.storeCurrent()
        desk.launch("slow", [window("slow", "Slow", x: 700)])
        await pause(0.4)
        XCTAssertEqual(desk.liveX("slow"), 700)
        await snapshots()
        await leave()
        XCTAssertEqual(savedX("slow"), 700)
    }

    // MARK: M3

    func testDeletedLayoutStaysDeleted() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("closed", "Old", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        await startAndSettle(periodic: true)
        try? coordinator?.delete(key: key([a]))
        await pause(0.6)
        XCTAssertNil(saved([a]))
        await leave()
        XCTAssertNil(saved([a]))
    }

    func testDeleteDuringRetryAndStoreAgain() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("closed", "Old", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        start(retry: 5)
        await eventually("launch restore") { !desk.moves.isEmpty }
        try? coordinator?.delete(key: key([a]))
        desk.launch("closed", [window("closed", "Old", x: 700)])
        await pause(0.3)
        XCTAssertEqual(desk.liveX("closed"), 700)
        desk.apps["closed"] = nil
        _ = await coordinator?.storeCurrent()
        desk.apps["one"] = [window("one", "One", x: 500)]
        await snapshots()
        await leave()
        XCTAssertEqual(saved([a])?.map(\.bundleIdentifier), ["one"])
        XCTAssertEqual(savedX("one"), 500)
    }

    // MARK: M4

    func testAutoRestoreOffKeepsOtherSpaceWindow() async {
        prepare(); defer { finish() }
        let other = window("one", "Elsewhere", 1, x: 900)
        save([a], [window("one", "Here"), other, window("closed", "Old")])
        desk.apps = ["one": [window("one", "Here", x: 120)]]
        desk.unseen = ["one": [other.frame]]
        start(auto: false)
        await snapshots()
        await leave()
        XCTAssertEqual(Set(saved([a])?.map(\.windowTitle) ?? []), ["Here", "Elsewhere", "Old"])
        XCTAssertEqual(savedX("one"), 120)
    }

    // MARK: L1

    func testStoreDuringDisplayWaitKeepsPreviousSetup() async {
        prepare([a, b]); defer { finish() }
        save([a, b], [window("one", "One")], age: 200)
        save([a], [window("one", "One", x: 300)])
        desk.apps = ["one": [window("one", "One")]]
        await startAndSettle()
        desk.apps["one"] = [window("one", "One", x: 800)]
        await snapshots()
        desk.screens = [a]
        desk.send(.screensWake)
        await pause(0.3)
        let before = desk.captures
        _ = await coordinator?.storeCurrent()
        await pause(0.3)
        XCTAssertEqual(desk.captures, before + 1, "snapshots stay paused during the wait")
        desk.show([a, b])
        await eventually("restore") { desk.liveX("one") == 800 }
        XCTAssertEqual(savedX("one", [a, b]), 800)
    }

    // MARK: L2

    func testManualRestoreWithNoLayoutResumesSnapshots() async {
        prepare([a, b]); defer { finish() }
        save([a, b], [window("one", "One")])
        desk.apps = ["one": [window("one", "One")]]
        await startAndSettle()
        desk.apps["one"] = [window("one", "One", x: 800)]
        await snapshots()
        desk.screens = [a]
        desk.send(.screensWake)
        await pause(0.3)
        let message = await coordinator?.restoreCurrent()
        XCTAssertEqual(message, "No saved layout for this display setup.")
        XCTAssertEqual(savedX("one", [a, b]), 800)
        await snapshots()
    }

    func testDisplayFlickerDuringRetryKeepsSnapshotsAlive() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("late", "Late", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        start(retry: 6, debounce: 1.5)
        await eventually("launch restore") { !desk.moves.isEmpty }
        desk.show([c])
        await pause(0.2)
        desk.show([a])
        desk.apps["late"] = [window("late", "Late", x: 700)]
        await eventually("retry survived the flicker") { desk.liveX("late") == 200 }
        await snapshots()
    }

    func testRetryEndingDuringFlickerKeepsSnapshotsAlive() async {
        prepare(); defer { finish() }
        save([a], [window("one", "One"), window("closed", "Old", x: 200)])
        desk.apps = ["one": [window("one", "One", x: 900)]]
        start(retry: 0.4, debounce: 1.5)
        await eventually("launch restore") { !desk.moves.isEmpty }
        desk.show([c])
        await pause(0.7)
        desk.show([a])
        await snapshots()
        desk.launch("closed", [window("closed", "Old", x: 700)])
        await eventually("watch survived") { desk.liveX("closed") == 200 }
    }
}
