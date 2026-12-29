import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class WindowOperationTests: XCTestCase {
    func testScanSkipsHiddenIgnoredSelfAndNonRegularApps() {
        let ignored: Set<String> = ["com.example.skip"]
        XCTAssertTrue(WindowScanFilter.shouldScan(candidate("com.apple.finder"), ignoredBundleIdentifiers: ignored))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", hidden: true),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", terminated: true),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", policy: .accessory),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", policy: .prohibited),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", policy: .unknown),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate(WindowMinderIdentity.bundleIdentifier),
            ignoredBundleIdentifiers: ignored
        ))
        XCTAssertFalse(WindowScanFilter.shouldScan(candidate("com.example.skip"), ignoredBundleIdentifiers: ignored))
        XCTAssertFalse(WindowScanFilter.shouldScan(candidate(""), ignoredBundleIdentifiers: ignored))
        XCTAssertFalse(WindowScanFilter.shouldScan(
            candidate("com.apple.finder", pid: 0),
            ignoredBundleIdentifiers: ignored
        ))
    }

    func testDuplicateBundlesAreAllScanned() {
        let apps = WindowScanFilter.appsToScan(
            [
                candidate("com.apple.finder", pid: 10),
                candidate("com.apple.finder", pid: 11),
                candidate("com.apple.Safari", pid: 12, hidden: true),
                candidate("com.apple.Terminal", pid: 13),
            ],
            ignoredBundleIdentifiers: []
        )
        XCTAssertEqual(apps.map(\.bundleIdentifier), ["com.apple.finder", "com.apple.finder", "com.apple.Terminal"])
        XCTAssertEqual(apps.map(\.processIdentifier), [10, 11, 13])
    }

    func testAppsToRestoreIncludesHiddenAppsAndFiltersToSavedBundles() {
        let saved = [
            record("com.apple.Safari", "Start Page", 0, x: 0),
            record("com.apple.finder", "Documents", 0, x: 10),
            record("com.example.ignored", "Skip", 0, x: 20),
            record(WindowMinderIdentity.bundleIdentifier, "Settings", 0, x: 30),
        ]
        let apps = WindowScanFilter.appsToRestore(
            [
                candidate("com.apple.Safari", pid: 10, hidden: true),
                candidate("com.apple.finder", pid: 11),
                candidate("com.apple.finder", pid: 12),
                candidate("com.apple.Terminal", pid: 13), // running, not in saved
                candidate("com.example.ignored", pid: 14),
                candidate(WindowMinderIdentity.bundleIdentifier, pid: 15),
                candidate("com.apple.Mail", pid: 16, terminated: true),
                candidate("com.apple.Safari", pid: 17, policy: .accessory),
            ],
            saved: saved,
            ignoredBundleIdentifiers: ["com.example.ignored"]
        )
        XCTAssertEqual(apps.map(\.bundleIdentifier), ["com.apple.Safari", "com.apple.finder", "com.apple.finder"])
        XCTAssertEqual(apps.map(\.processIdentifier), [10, 11, 12])
        XCTAssertTrue(WindowScanFilter.appsToRestore([candidate("com.apple.finder", pid: 1)], saved: [], ignoredBundleIdentifiers: []).isEmpty)
    }

    func testRestoreTransitionSettleTimingsAreBounded() {
        XCTAssertGreaterThan(RestoreFramePlan.fullscreenExitPollInterval, 0)
        XCTAssertLessThanOrEqual(RestoreFramePlan.fullscreenExitPollInterval, RestoreFramePlan.fullscreenExitTimeout)
        XCTAssertLessThanOrEqual(RestoreFramePlan.fullscreenExitTimeout, 1.5)
        XCTAssertGreaterThan(RestoreFramePlan.unminimizePollInterval, 0)
        XCTAssertLessThanOrEqual(RestoreFramePlan.unminimizePollInterval, RestoreFramePlan.unminimizeTimeout)
        XCTAssertLessThanOrEqual(RestoreFramePlan.unminimizeTimeout, 1.0)
    }

    func testSnapshotBackstopDoesNotRunAgainImmediately() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(SnapshotSchedule.shouldCapture(lastCapture: nil, now: now))
        XCTAssertFalse(SnapshotSchedule.shouldCapture(lastCapture: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(SnapshotSchedule.shouldCapture(lastCapture: now.addingTimeInterval(-4), now: now))
        XCTAssertEqual(SnapshotSchedule.backstopInterval, 12)
        XCTAssertGreaterThan(SnapshotSchedule.backstopInterval, SnapshotSchedule.minimumGap)
    }

    func testTimeoutAndConcurrencyPlan() {
        XCTAssertEqual(WindowScanPlan.messagingTimeoutSeconds, 0.25)
        XCTAssertEqual(WindowScanPlan.timeout(interactive: false), 0.25)
        XCTAssertGreaterThanOrEqual(WindowScanPlan.timeout(interactive: true), 1)
        XCTAssertEqual(WindowScanPlan.maxConcurrentApps, 4)
        XCTAssertEqual(WindowScanPlan.waveSizes(appCount: 0), [])
        XCTAssertEqual(WindowScanPlan.waveSizes(appCount: 3), [3])
        XCTAssertEqual(WindowScanPlan.waveSizes(appCount: 10), [4, 4, 2])
        XCTAssertEqual(WindowScanPlan.waveSizes(appCount: 10).reduce(0, +), 10)
    }

    func testClassifySkipsMinimizedAndKeepsIndexesStable() {
        let classified = WindowCaptureRules.classify([
            window(subrole: "AXStandardWindow", title: "Documents"),
            window(subrole: "AXStandardWindow", title: "Downloads", minimized: true),
            window(subrole: "AXDialog", title: "Open", role: "AXWindow"),
            window(subrole: nil, title: "Untitled", role: "AXWindow"),
            window(subrole: "AXStandardWindow", title: "No Frame", frame: nil),
        ])
        XCTAssertEqual(classified.map(\.windowIndex), [0, 1, nil, 2, 3])
        XCTAssertEqual(classified.map(\.includeInStore), [true, true, false, true, false])
        XCTAssertEqual(classified.map(\.includeInRestore), [true, true, false, true, false])
    }

    func testFrameWriteOrderAndRestoreActions() {
        XCTAssertEqual(RestoreFramePlan.writeOrder, [.position, .size, .position])
        XCTAssertEqual(
            RestoreFramePlan.action(savedMinimized: true, liveMinimized: true, liveFullscreen: true),
            .skipMinimized
        )
        XCTAssertEqual(
            RestoreFramePlan.action(savedMinimized: false, liveMinimized: true, liveFullscreen: false),
            .move(exitFullscreen: false, unminimize: true)
        )
        XCTAssertEqual(
            RestoreFramePlan.action(savedMinimized: false, liveMinimized: false, liveFullscreen: true),
            .move(exitFullscreen: true, unminimize: false)
        )
        XCTAssertEqual(
            RestoreFramePlan.action(savedMinimized: false, liveMinimized: false, liveFullscreen: false),
            .move(exitFullscreen: false, unminimize: false)
        )
    }

    func testStoreSummaryMentionsUnresponsiveApps() {
        XCTAssertEqual(
            StoreSummary(windowCount: 14, appCount: 6, unresponsiveAppCount: 0).message,
            "Stored 14 windows from 6 apps"
        )
        XCTAssertEqual(
            StoreSummary(windowCount: 14, appCount: 6, unresponsiveAppCount: 2).message,
            "Stored 14 windows from 6 apps. Skipped 2 unresponsive apps"
        )
        XCTAssertEqual(
            StoreSummary(windowCount: 1, appCount: 1, unresponsiveAppCount: 1).message,
            "Stored 1 window from 1 app. Skipped 1 unresponsive app"
        )
    }

    func testAllUnresponsiveScanDoesNotSave() {
        let outcome = StoreOutcome.make(windowCount: 0, appCount: 0, appsScanned: 3, appsTimedOut: 3)
        XCTAssertFalse(outcome.shouldSave)
        XCTAssertEqual(outcome.message, "Could not store windows. 3 apps did not respond")

        let partial = StoreOutcome.make(windowCount: 4, appCount: 2, appsScanned: 3, appsTimedOut: 1)
        XCTAssertTrue(partial.shouldSave)
        XCTAssertEqual(partial.message, "Stored 4 windows from 2 apps. Skipped 1 unresponsive app")

        let quietDesk = StoreOutcome.make(windowCount: 0, appCount: 0, appsScanned: 2, appsTimedOut: 0)
        XCTAssertTrue(quietDesk.shouldSave)
        XCTAssertEqual(quietDesk.message, "Stored 0 windows from 0 apps")
    }

    func testEmptySaveDoesNotReplaceANonEmptyLayout() {
        let blocked = StoreOutcome.make(
            windowCount: 0,
            appCount: 0,
            appsScanned: 2,
            appsTimedOut: 0,
            existingWindowCount: 6
        )
        XCTAssertFalse(blocked.shouldSave)
        XCTAssertFalse(blocked.message.hasPrefix("Stored "))
        XCTAssertEqual(blocked.message, "No windows could be read. The saved layout was left unchanged.")

        let timedOutOverLayout = StoreOutcome.make(
            windowCount: 0,
            appCount: 0,
            appsScanned: 3,
            appsTimedOut: 3,
            existingWindowCount: 4
        )
        XCTAssertFalse(timedOutOverLayout.shouldSave)
        XCTAssertEqual(timedOutOverLayout.message, "No windows could be read. The saved layout was left unchanged.")

        let fresh = StoreOutcome.make(
            windowCount: 0,
            appCount: 0,
            appsScanned: 2,
            appsTimedOut: 0,
            existingWindowCount: nil
        )
        XCTAssertTrue(fresh.shouldSave)

        let replaceEmpty = StoreOutcome.make(
            windowCount: 0,
            appCount: 0,
            appsScanned: 1,
            appsTimedOut: 0,
            existingWindowCount: 0
        )
        XCTAssertTrue(replaceEmpty.shouldSave)

        let realWindows = StoreOutcome.make(
            windowCount: 3,
            appCount: 1,
            appsScanned: 1,
            appsTimedOut: 0,
            existingWindowCount: 6
        )
        XCTAssertTrue(realWindows.shouldSave)
        XCTAssertEqual(realWindows.message, "Stored 3 windows from 1 app")
    }

    func testSnapshotKeepsWindowsForAppsThatAreNotRunningYet() {
        let saved = [
            WindowRecord(
                bundleIdentifier: "com.apple.finder",
                windowTitle: "Documents",
                windowIndex: 0,
                frame: WMRect(x: 1, y: 2, width: 3, height: 4)
            ),
            WindowRecord(
                bundleIdentifier: "com.apple.Safari",
                windowTitle: "Start Page",
                windowIndex: 0,
                frame: WMRect(x: 5, y: 6, width: 7, height: 8)
            ),
        ]
        let captured = [
            WindowRecord(
                bundleIdentifier: "com.apple.finder",
                windowTitle: "Documents",
                windowIndex: 0,
                frame: WMRect(x: 9, y: 9, width: 9, height: 9)
            ),
        ]
        let merged = SnapshotMerge.merging(saved: saved, captured: captured)
        XCTAssertEqual(merged.map(\.bundleIdentifier).sorted(), ["com.apple.Safari", "com.apple.finder"])
        XCTAssertEqual(merged.first { $0.bundleIdentifier == "com.apple.finder" }?.frame.x, 9)
        XCTAssertEqual(merged.first { $0.bundleIdentifier == "com.apple.Safari" }?.frame.x, 5)
        XCTAssertEqual(SnapshotMerge.merging(saved: saved, captured: []).map(\.bundleIdentifier).sorted(), [
            "com.apple.Safari",
            "com.apple.finder",
        ])
    }

    func testEmptyAutomaticCaptureDoesNotEraseASavedLayout() {
        XCTAssertFalse(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: 4, capturedWindowCount: 0))
        XCTAssertFalse(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: 4, capturedWindowCount: 2))
        XCTAssertFalse(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: 4, capturedWindowCount: 4))
        XCTAssertFalse(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: 4, capturedWindowCount: 5))
        XCTAssertTrue(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: nil, capturedWindowCount: 0))
        XCTAssertTrue(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: 0, capturedWindowCount: 0))
    }

    func testFewerWindowsStoreKeepsClosedWindows() {
        let saved = [
            record("com.apple.finder", "Documents", 0, x: 10),
            record("com.apple.finder", "Downloads", 1, x: 20),
            record("com.apple.Safari", "Start Page", 0, x: 30),
        ]
        let captured = [
            record("com.apple.finder", "Documents", 0, x: 99),
        ]
        XCTAssertFalse(LayoutOverwrite.shouldReplaceSavedLayout(existingWindowCount: saved.count, capturedWindowCount: captured.count))
        let prepared = LayoutOverwrite.prepareStore(
            existing: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.apple.finder"]
        )
        XCTAssertTrue(prepared.shouldSave)
        XCTAssertEqual(prepared.keptWindowCount, 1)
        XCTAssertEqual(prepared.windows.count, 2)
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Documents" }?.frame.x, 99)
        XCTAssertNil(prepared.windows.first { $0.windowTitle == "Downloads" })
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Start Page" }?.frame.x, 30)
        XCTAssertFalse(LayoutOverwrite.prepareStore(existing: saved, captured: []).shouldSave)

        let summary = StoreSummary(windowCount: 1, appCount: 1, unresponsiveAppCount: 0, keptWindowCount: 1)
        XCTAssertEqual(summary.message, "Stored 1 window from 1 app. Kept 1 window that were not open")
        XCTAssertTrue(ServerWindowCensus.isPlausibleDocumentWindow(width: 920, height: 687, layer: 0))
        XCTAssertFalse(ServerWindowCensus.isPlausibleDocumentWindow(width: 500, height: 500, layer: 0))
        XCTAssertFalse(ServerWindowCensus.isPlausibleDocumentWindow(width: 2560, height: 30, layer: 0))
        XCTAssertEqual(ServerWindowCensus.unseenCount(serverCount: 2, capturedCount: 1), 1)
        XCTAssertEqual(ServerWindowCensus.unseenCount(serverCount: 1, capturedCount: 2), 0)
    }

    func testKeepingClosedReindexesCollidingWindowIndex() {
        let saved = [
            record("com.example.WebApp", "Post / X", 0, x: 821),
            record("com.example.WebApp", "X", 1, x: 792),
            record("com.apple.Safari", "Start Page", 0, x: 1428),
        ]
        let captured = [
            record("com.example.WebApp", "X", 0, x: 792),
        ]
        let prepared = LayoutOverwrite.prepareStore(
            existing: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.example.WebApp"],
            unseenWindowCountByBundle: ["com.example.WebApp": 1]
        )
        XCTAssertTrue(prepared.shouldSave)
        let webAppWindows = prepared.windows.filter { $0.bundleIdentifier == "com.example.WebApp" }
        XCTAssertEqual(webAppWindows.first { $0.windowTitle == "X" }?.windowIndex, 0)
        XCTAssertEqual(webAppWindows.first { $0.windowTitle == "Post / X" }?.windowIndex, 1)

        // After the live window's title changes, index 0 restores to the live window's position (792), not the closed popup (821).
        let matches = WindowMatcher.match(
            saved: prepared.windows,
            live: [record("com.example.WebApp", "Home / X", 0, x: 400)]
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].saved.frame.x, 792)
    }

    func testWindowOperationDeadlineOutlastsTheRetryAndClearsAStuckRestore() {
        XCTAssertGreaterThan(WindowOperationDeadline.limit, LateWindowRetry.duration)
        XCTAssertLessThan(WindowOperationDeadline.limit, DisplayRestoreTiming.wakeLayoutWindow)
        XCTAssertEqual(MenuStatusLine.couldNotRestore, "Could not restore windows.")
        XCTAssertEqual(MenuStatusLine.couldNotStore, "Could not store windows.")
    }

    func testRestoreSummaryCounts() {
        XCTAssertEqual(
            RestoreSummary(restored: 12, skipped: 0, failed: 0, unresponsiveAppCount: 0).message,
            "Restored 12 windows"
        )
        XCTAssertEqual(
            RestoreSummary(restored: 1, skipped: 0, failed: 0, unresponsiveAppCount: 0).message,
            "Restored 1 window"
        )
        XCTAssertEqual(
            RestoreSummary(restored: 12, skipped: 3, failed: 2, unresponsiveAppCount: 1).message,
            "Restored 12 windows. Skipped 3. 2 could not be moved. Skipped 1 unresponsive app"
        )
    }

    func testMixedDisplayFramesRoundTrip() {
        let primaryHeight = 982.0
        let onExternal = WMRect(x: 100, y: -900, width: 1200, height: 800)
        let cocoa = CoordinateConverter.cocoaFrame(fromAccessibility: onExternal, primaryHeight: primaryHeight)
        XCTAssertEqual(cocoa, WMRect(x: 100, y: 1082, width: 1200, height: 800))
        XCTAssertEqual(
            CoordinateConverter.accessibilityFrame(fromCocoa: cocoa, primaryHeight: primaryHeight),
            onExternal
        )

        let leftAndTaller = WMRect(x: -2000, y: 482, width: 800, height: 600)
        let leftCocoa = CoordinateConverter.cocoaFrame(fromAccessibility: leftAndTaller, primaryHeight: primaryHeight)
        XCTAssertEqual(leftCocoa, WMRect(x: -2000, y: -100, width: 800, height: 600))
        XCTAssertEqual(
            CoordinateConverter.accessibilityFrame(fromCocoa: leftCocoa, primaryHeight: primaryHeight),
            leftAndTaller
        )
    }

    func testOldLayoutWithoutMinimizedFlagStillLoads() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowMinderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let json = """
        {
          "displays": [],
          "key": "alpha",
          "savedAt": "2023-11-14T22:13:20Z",
          "version": 1,
          "windows": [
            {
              "bundleIdentifier": "com.apple.finder",
              "frame": {"height": 480, "width": 640, "x": 80, "y": 120},
              "windowIndex": 0,
              "windowTitle": "Documents"
            }
          ]
        }
        """
        try Data(json.utf8).write(to: directory.appendingPathComponent("alpha.json"))
        let loaded = try XCTUnwrap(try LayoutStore(directory: directory).load(key: "alpha"))
        XCTAssertEqual(loaded.windows.first?.minimized, false)
        XCTAssertEqual(loaded.windows.first?.windowTitle, "Documents")
    }

    private func record(_ bundle: String, _ title: String, _ index: Int, x: Double) -> WindowRecord {
        WindowRecord(
            bundleIdentifier: bundle,
            windowTitle: title,
            windowIndex: index,
            frame: WMRect(x: x, y: 0, width: 100, height: 80)
        )
    }

    private func candidate(
        _ bundle: String,
        pid: Int32 = 42,
        hidden: Bool = false,
        terminated: Bool = false,
        policy: AppActivationKind = .regular
    ) -> ScanCandidate {
        ScanCandidate(
            processIdentifier: pid,
            bundleIdentifier: bundle,
            isHidden: hidden,
            isTerminated: terminated,
            activationPolicy: policy
        )
    }

    private func window(
        subrole: String?,
        title: String,
        role: String? = "AXWindow",
        minimized: Bool = false,
        frame: WMRect? = WMRect(x: 0, y: 0, width: 10, height: 10)
    ) -> ScannedWindowAttributes {
        ScannedWindowAttributes(
            role: role,
            subrole: subrole,
            title: title,
            frame: frame,
            minimized: minimized,
            fullscreen: false
        )
    }

    func testLandingComparesReadBackFrame() {
        let target = WMRect(x: 100, y: 200, width: 800, height: 600)
        XCTAssertEqual(RestoreFramePlan.landing(target: target, actual: target), .exact)
        XCTAssertEqual(
            RestoreFramePlan.landing(target: target, actual: WMRect(x: 101, y: 199, width: 801, height: 600)),
            .exact
        )
        XCTAssertEqual(
            RestoreFramePlan.landing(target: target, actual: WMRect(x: 100, y: 200, width: 1000, height: 700)),
            .positionOnly
        )
        XCTAssertEqual(
            RestoreFramePlan.landing(target: target, actual: WMRect(x: 3108, y: 200, width: 800, height: 600)),
            .missed
        )
        XCTAssertEqual(RestoreFramePlan.landing(target: target, actual: nil), .missed)
    }

    func testWindowThatMissedIsRetried() {
        let landed = WindowRecord(bundleIdentifier: "com.apple.Safari", windowTitle: "A", windowIndex: 0, frame: WMRect(x: 0, y: 0, width: 10, height: 10), minimized: false)
        let missed = WindowRecord(bundleIdentifier: "com.apple.mail", windowTitle: "Inbox", windowIndex: 0, frame: WMRect(x: 0, y: 0, width: 10, height: 10), minimized: false)
        let retry = LateWindowRetry.windowsToRetry(saved: [landed, missed], matched: [landed])
        XCTAssertEqual(retry, [missed])
    }

    func testEqualCountStoreKeepsUnmatchedSavedWindows() {
        let saved = [
            record("com.apple.Safari", "Mail", 0, x: 10),
            record("com.apple.Safari", "Docs", 1, x: 20),
            record("com.apple.finder", "Documents", 0, x: 30),
        ]
        let captured = [
            record("com.apple.Safari", "Mail", 0, x: 11),
            record("com.apple.finder", "Documents", 0, x: 31),
            record("com.apple.finder", "Downloads", 1, x: 40),
        ]
        let prepared = LayoutOverwrite.prepareStore(
            existing: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.apple.Safari", "com.apple.finder"],
            unseenWindowCountByBundle: ["com.apple.Safari": 1]
        )
        XCTAssertTrue(prepared.shouldSave)
        XCTAssertEqual(prepared.keptWindowCount, 1)
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Docs" }?.frame.x, 20)
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Mail" }?.frame.x, 11)
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Downloads" }?.frame.x, 40)
        XCTAssertEqual(prepared.windows.count, 4)
    }

    func testSnapshotKeepsAnUnseenSiblingWindow() {
        let saved = [
            record("com.apple.Safari", "Mail", 0, x: 10),
            record("com.apple.Safari", "Docs", 1, x: 20),
        ]
        let captured = [
            record("com.apple.Safari", "Mail", 0, x: 11),
        ]
        let merged = SnapshotMerge.merging(
            saved: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.apple.Safari"],
            unseenWindowCountByBundle: ["com.apple.Safari": 1]
        )
        XCTAssertEqual(merged.first { $0.windowTitle == "Docs" }?.frame.x, 20)
        XCTAssertEqual(merged.first { $0.windowTitle == "Mail" }?.frame.x, 11)
    }

    func testSnapshotsStayPausedUntilTheLateRetryFinishes() {
        XCTAssertFalse(SnapshotRestoreGate.shouldAcceptSnapshots(restoreInFlight: true, lateRetryRunning: false))
        XCTAssertFalse(SnapshotRestoreGate.shouldAcceptSnapshots(restoreInFlight: false, lateRetryRunning: true))
        XCTAssertTrue(SnapshotRestoreGate.shouldAcceptSnapshots(restoreInFlight: false, lateRetryRunning: false))
        let placed = [record("com.apple.Safari", "Start Page", 0, x: 100)]
        let unrestored = [record("com.apple.Safari", "Start Page", 0, x: 900)]
        let preserved = SnapshotMerge.preservingPending(snapshot: unrestored, pending: placed)
        XCTAssertEqual(preserved.first?.frame.x, 100)
    }

    func testPreservingPendingDoesNotOverwriteSettledAppOrResurrectPrunedSiblings() {
        let staleSafari0 = record("com.apple.Safari", "Old Tab", 0, x: 849)
        let staleSafari1 = record("com.apple.Safari", "Popup", 1, x: 29)
        let settledSafari = record("com.apple.Safari", "YouTube", 2, x: 1472)
        let pendingTerminal = record("com.apple.Terminal", "Shell", 0, x: 400)

        let liveSnapshot = [
            record("com.apple.Safari", "GitHub", 0, x: 1472),
        ]
        let preserved = SnapshotMerge.preservingPending(
            snapshot: liveSnapshot,
            pending: [staleSafari0, staleSafari1, pendingTerminal],
            settled: [settledSafari]
        )
        let safariWindows = preserved.filter { $0.bundleIdentifier == "com.apple.Safari" }
        XCTAssertEqual(safariWindows.count, 1)
        XCTAssertEqual(safariWindows.first?.frame.x, 1472)
        XCTAssertEqual(safariWindows.first?.windowTitle, "GitHub")
        XCTAssertEqual(preserved.first { $0.bundleIdentifier == "com.apple.Terminal" }?.frame.x, 400)

        // Small off-screen popover/toolbar helper windows are ignored by ServerWindowCensus.
        XCTAssertFalse(ServerWindowCensus.isPlausibleDocumentWindow(width: 290, height: 272, layer: 0))
        XCTAssertFalse(ServerWindowCensus.isPlausibleDocumentWindow(width: 608, height: 161, layer: 0))
        XCTAssertTrue(ServerWindowCensus.isPlausibleDocumentWindow(width: 230, height: 408, layer: 0))
    }

    func testUnchangedDisplaySignalDoesNotCancelLateRetries() {
        XCTAssertFalse(LateRetryCancel.shouldCancel(newRestoreStarting: false, displayKeyChanged: false))
        XCTAssertTrue(LateRetryCancel.shouldCancel(newRestoreStarting: true, displayKeyChanged: false))
        XCTAssertTrue(LateRetryCancel.shouldCancel(newRestoreStarting: false, displayKeyChanged: true))
    }

    func testLaunchBaselineUsesTheLastSavedSetupWhenNoSnapshotExists() {
        let laptop = DisplayDescriptor(
            uuid: "laptop",
            frame: WMRect(x: 0, y: 0, width: 1512, height: 982),
            pixelWidth: 3024,
            pixelHeight: 1964
        )
        let external = DisplayDescriptor(
            uuid: "external",
            frame: WMRect(x: 1512, y: 0, width: 2560, height: 1440),
            pixelWidth: 3840,
            pixelHeight: 2160
        )
        let saved = SavedLayout(
            version: SavedLayout.currentVersion,
            key: "desk",
            savedAt: Date(timeIntervalSince1970: 10),
            displays: [laptop, external],
            windows: [record("com.apple.finder", "Documents", 0, x: 10)]
        )
        let baseline = LaunchDisplayBaseline.displays(snapshotDisplays: nil, savedLayoutsNewestFirst: [saved])
        XCTAssertEqual(baseline.count, 2)
        XCTAssertTrue(
            DisplaySubset.isStrictSubset(
                current: LaunchDisplayBaseline.tokens(from: [laptop]),
                of: LaunchDisplayBaseline.tokens(from: baseline)
            )
        )
        XCTAssertEqual(
            LaunchDisplayBaseline.displays(snapshotDisplays: [laptop], savedLayoutsNewestFirst: [saved]).map(\.uuid),
            ["laptop"]
        )
    }

    func testMinimizedWindowIsStoredAndRestoreLeavesItMinimized() {
        let classified = WindowCaptureRules.classify([
            window(subrole: "AXStandardWindow", title: "Safari", minimized: true),
        ])
        XCTAssertEqual(classified.first?.includeInStore, true)
        let saved = WindowRecord(
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Safari",
            windowIndex: 0,
            frame: WMRect(x: 10, y: 10, width: 100, height: 80),
            minimized: true
        )
        let captured = [saved]
        let prepared = LayoutOverwrite.prepareStore(
            existing: [
                WindowRecord(
                    bundleIdentifier: "com.apple.Safari",
                    windowTitle: "Safari",
                    windowIndex: 0,
                    frame: WMRect(x: 10, y: 10, width: 100, height: 80),
                    minimized: false
                ),
            ],
            captured: captured
        )
        XCTAssertEqual(prepared.windows.first?.minimized, true)
        XCTAssertEqual(
            RestoreFramePlan.action(savedMinimized: true, liveMinimized: true, liveFullscreen: false),
            .skipMinimized
        )
    }

    func testWindowsFromTwoProcessesOfOneBundleAreReindexed() {
        let windows = [
            record("com.apple.finder", "Documents", 0, x: 10),
            record("com.apple.finder", "Downloads", 0, x: 20),
        ]
        let reindexed = WindowBundleIndex.reindexing(windows)
        XCTAssertEqual(reindexed.map(\.windowIndex), [0, 1])
        XCTAssertEqual(Set(reindexed.map(\.windowTitle)), ["Documents", "Downloads"])
    }

    func testAppOpenedAfterRetryRestoresOnceAndSkipsAWindowTheUserPlaced() {
        let pending = [
            record("com.apple.Safari", "Start Page", 0, x: 100),
            record("com.apple.finder", "Documents", 0, x: 200),
        ]
        XCTAssertEqual(
            LateAppLaunchRestore.windowsToRestore(
                launchedBundleIdentifier: "com.apple.Safari",
                pending: pending,
                alreadyHandledBundles: []
            ).map(\.windowTitle),
            ["Start Page"]
        )
        XCTAssertTrue(
            LateAppLaunchRestore.windowsToRestore(
                launchedBundleIdentifier: "com.apple.Safari",
                pending: pending,
                alreadyHandledBundles: ["com.apple.Safari"]
            ).isEmpty
        )
        XCTAssertTrue(
            LateAppLaunchRestore.userHasPlaced(
                firstSeen: WMRect(x: 40, y: 40, width: 100, height: 80),
                current: WMRect(x: 300, y: 40, width: 100, height: 80)
            )
        )
        XCTAssertFalse(
            LateAppLaunchRestore.userHasPlaced(
                firstSeen: WMRect(x: 40, y: 40, width: 100, height: 80),
                current: WMRect(x: 41, y: 40, width: 100, height: 80)
            )
        )
    }

    func testTimedOutStoreKeepsUnreadAppWindowsWhenTheCountDoesNotDrop() {
        let saved = [
            record("com.apple.Safari", "Start Page", 0, x: 100),
            record("com.apple.finder", "Documents", 0, x: 200),
            record("com.apple.finder", "Downloads", 1, x: 300),
        ]
        let captured = [
            record("com.apple.finder", "Documents", 0, x: 201),
            record("com.apple.finder", "Downloads", 1, x: 301),
            record("com.apple.Terminal", "Term", 0, x: 400),
        ]
        let prepared = LayoutOverwrite.prepareStore(
            existing: saved,
            captured: captured,
            unreadBundleIdentifiers: ["com.apple.Safari"]
        )
        XCTAssertEqual(prepared.windows.first { $0.bundleIdentifier == "com.apple.Safari" }?.frame.x, 100)
        XCTAssertEqual(prepared.windows.first { $0.windowTitle == "Documents" }?.frame.x, 201)
        let pending = TimedOutRestore.windowsStillPending(
            saved: saved,
            timedOutBundleIdentifiers: ["com.apple.Safari"],
            matched: captured.filter { $0.bundleIdentifier == "com.apple.finder" }
        )
        XCTAssertEqual(pending.filter { $0.bundleIdentifier == "com.apple.Safari" }.map(\.windowTitle), ["Start Page"])
        XCTAssertTrue(pending.contains { $0.bundleIdentifier == "com.apple.Safari" })
    }

    func testRepeatedSnapshotAndStoreCyclesDoNotAccumulateClosedWindows() {
        var snapshot = [
            record("com.apple.Safari", "Tab 0", 0, x: 40),
        ]
        var stored = snapshot
        var snapshotCounts: [Int] = []
        var storeCounts: [Int] = []
        for cycle in 1...24 {
            // Close the front window and open a new one whose title does not match.
            let captured = [
                record("com.apple.Safari", "Tab \(cycle)", 0, x: 40 + Double(cycle)),
            ]
            snapshot = SnapshotMerge.merging(
                saved: snapshot,
                captured: captured,
                runningBundleIdentifiers: ["com.apple.Safari"]
            )
            snapshotCounts.append(snapshot.count)
            stored = LayoutOverwrite.prepareStore(
                existing: stored,
                captured: captured,
                runningBundleIdentifiers: ["com.apple.Safari"]
            ).windows
            storeCounts.append(stored.count)
        }
        XCTAssertEqual(snapshotCounts.last, 1, "snapshot counts: \(snapshotCounts)")
        XCTAssertEqual(storeCounts.last, 1, "store counts: \(storeCounts)")
        XCTAssertEqual(snapshotCounts.max(), 1, "snapshot counts: \(snapshotCounts)")
        XCTAssertEqual(storeCounts.max(), 1, "store counts: \(storeCounts)")
    }

    func testSnapshotGrowthWhenAClosedWindowIsReindexedThenANewWindowOpens() {
        // Two on-screen windows. Close the front one, keep the other, open a new
        // window. The survivor moves to index 0, so the closed record no longer
        // matches by title or index and is kept under a new index.
        var snapshot = [
            record("com.apple.Safari", "Inbox", 0, x: 40),
            record("com.apple.Safari", "Calendar", 1, x: 800),
        ]
        var stored = snapshot
        var snapshotCounts: [Int] = [snapshot.count]
        var storeCounts: [Int] = [stored.count]
        var survivor = "Calendar"
        for cycle in 1...12 {
            let opened = "New \(cycle)"
            let captured = [
                record("com.apple.Safari", survivor, 0, x: 800),
                record("com.apple.Safari", opened, 1, x: 40),
            ]
            snapshot = SnapshotMerge.merging(
                saved: snapshot,
                captured: captured,
                runningBundleIdentifiers: ["com.apple.Safari"]
            )
            stored = LayoutOverwrite.prepareStore(
                existing: stored,
                captured: captured,
                runningBundleIdentifiers: ["com.apple.Safari"]
            ).windows
            snapshotCounts.append(snapshot.count)
            storeCounts.append(stored.count)
            survivor = opened
        }
        XCTAssertEqual(snapshotCounts, Array(repeating: 2, count: 13), "snapshot counts: \(snapshotCounts) titles: \(snapshot.map { "\($0.windowTitle)#\($0.windowIndex)" })")
        XCTAssertEqual(storeCounts, Array(repeating: 2, count: 13), "store counts: \(storeCounts) titles: \(stored.map { "\($0.windowTitle)#\($0.windowIndex)" })")
    }

    func testStaleSavedRecordDoesNotClaimAnUnrelatedNewWindow() {
        // Restore matches like main: a leftover record can still claim a new
        // window by index. Store and snapshots prune that leftover once the app
        // returns a readable window, so the next Restore does not see it.
        let stale = record("com.apple.Safari", "Closed Tab", 1, x: 40)
        let current = record("com.apple.Safari", "Calendar", 0, x: 800)
        let opened = record("com.apple.Safari", "Unrelated", 1, x: 400)
        let pruned = LayoutOverwrite.prepareStore(
            existing: [current, stale],
            captured: [current, opened],
            runningBundleIdentifiers: ["com.apple.Safari"]
        )
        XCTAssertNil(pruned.windows.first { $0.windowTitle == "Closed Tab" })
        let matches = WindowMatcher.match(saved: pruned.windows, live: [current, opened])
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Calendar" }?.live.windowTitle, "Calendar")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Unrelated" }?.saved.frame.x, 400)
        XCTAssertNil(matches.first { $0.saved.windowTitle == "Closed Tab" })
    }

    func testRunningAppWithNoCapturedWindowsKeepsSavedWindows() {
        let saved = [
            record("com.apple.mail", "Inbox", 0, x: 40),
            record("com.apple.finder", "Documents", 0, x: 200),
        ]
        let captured = [
            record("com.apple.finder", "Documents", 0, x: 210),
        ]
        let stored = LayoutOverwrite.prepareStore(
            existing: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.apple.mail", "com.apple.finder"],
            unseenWindowCountByBundle: ["com.apple.mail": 0, "com.apple.finder": 0]
        )
        XCTAssertEqual(stored.windows.first { $0.bundleIdentifier == "com.apple.mail" }?.windowTitle, "Inbox")
        XCTAssertEqual(stored.keptWindowCount, 1)

        let snapshot = SnapshotMerge.merging(
            saved: saved,
            captured: captured,
            runningBundleIdentifiers: ["com.apple.mail", "com.apple.finder"],
            unseenWindowCountByBundle: ["com.apple.mail": 0, "com.apple.finder": 0]
        )
        XCTAssertEqual(snapshot.first { $0.bundleIdentifier == "com.apple.mail" }?.windowTitle, "Inbox")
        XCTAssertEqual(snapshot.count, 2)
    }

    func testTwoWindowTitleChurnDoesNotGrowTheSnapshot() {
        var snapshot = [
            record("com.apple.Safari", "Inbox", 0, x: 40),
            record("com.apple.Safari", "Calendar", 1, x: 800),
        ]
        var counts: [Int] = []
        for cycle in 1...20 {
            let captured = [
                record("com.apple.Safari", "Inbox \(cycle)", 0, x: 40),
                record("com.apple.Safari", "Calendar \(cycle)", 1, x: 800),
            ]
            snapshot = SnapshotMerge.merging(
                saved: snapshot,
                captured: captured,
                runningBundleIdentifiers: ["com.apple.Safari"]
            )
            counts.append(snapshot.count)
        }
        XCTAssertEqual(counts.max(), 2, "counts: \(counts) titles: \(snapshot.map { "\($0.windowTitle)#\($0.windowIndex)" })")
    }
}
