import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class WindowMatcherTests: XCTestCase {
    func testTitleMatch() {
        let saved = [window("com.apple.finder", "Documents", 0, x: 10)]
        let live = [window("com.apple.finder", "Documents", 3, x: 90)]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].saved.frame.x, 10)
        XCTAssertEqual(matches[0].live.windowIndex, 3)
        XCTAssertEqual(matches[0].live.windowTitle, "Documents")
    }

    func testSameTitleIsDisambiguatedByIndex() {
        let saved = [
            window("com.apple.TextEdit", "Untitled", 0, x: 1),
            window("com.apple.TextEdit", "Untitled", 1, x: 2),
        ]
        let live = [
            window("com.apple.TextEdit", "Untitled", 1, x: 20),
            window("com.apple.TextEdit", "Untitled", 0, x: 10),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(identityPairs(matches), [
            "com.apple.TextEdit#0#Untitled->0",
            "com.apple.TextEdit#1#Untitled->1",
        ])
        let first = try? XCTUnwrap(matches.first { $0.saved.windowIndex == 0 })
        XCTAssertEqual(first?.saved.frame.x, 1)
        XCTAssertEqual(first?.live.frame.x, 10)
    }

    func testTitleChangeFallsBackToIndex() {
        let saved = [window("com.apple.TextEdit", "Report", 0)]
        let live = [
            window("com.apple.TextEdit", "Other", 1),
            window("com.apple.TextEdit", "Report Final", 0),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].saved.windowTitle, "Report")
        XCTAssertEqual(matches[0].live.windowTitle, "Report Final")
        XCTAssertEqual(matches[0].live.windowIndex, 0)
    }

    func testTitleMatchIsPreferredOverIndexFallback() {
        let saved = [
            window("com.example.Editor", "X", 0),
            window("com.example.Editor", "Y", 1),
        ]
        let live = [
            window("com.example.Editor", "Y", 0),
            window("com.example.Editor", "X", 1),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(identityPairs(matches), [
            "com.example.Editor#0#X->1",
            "com.example.Editor#1#Y->0",
        ])
    }

    func testNoCrossAppMatch() {
        let saved = [window("com.alpha.App", "Hello", 0)]
        let live = [
            window("com.beta.App", "Hello", 0),
            window("com.beta.App", "Hello Renamed", 0),
        ]
        XCTAssertTrue(WindowMatcher.match(saved: saved, live: live).isEmpty)
    }

    func testNoDoubleAssignment() {
        let saved = [
            window("com.apple.finder", "Keep", 0),
            window("com.apple.finder", "Other", 0),
        ]
        let live = [window("com.apple.finder", "Keep", 0)]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].saved.windowTitle, "Keep")
        XCTAssertEqual(matches[0].live.windowTitle, "Keep")
    }

    func testIgnoredBundleIdentifiersAreSkipped() {
        let saved = [
            window("com.skip.App", "A", 0),
            window("com.keep.App", "B", 1),
        ]
        let live = [
            window("com.skip.App", "A", 0),
            window("com.keep.App", "B", 1),
        ]
        let matches = WindowMatcher.match(
            saved: saved,
            live: live,
            ignoredBundleIdentifiers: ["com.skip.App"]
        )
        XCTAssertEqual(matches.map(\.saved.bundleIdentifier), ["com.keep.App"])
    }

    func testOwnBundleIdentifierIsAlwaysIgnored() {
        let saved = [
            window(WindowMinderIdentity.bundleIdentifier, "Preferences", 0),
            window("com.apple.finder", "Desktop", 0),
        ]
        let live = [
            window(WindowMinderIdentity.bundleIdentifier, "Preferences", 0),
            window("com.apple.finder", "Desktop", 0),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.map(\.saved.bundleIdentifier), ["com.apple.finder"])
    }

    func testBundleAndTitleMatchIgnoresProcessAndWindowID() {
        let saved = [window("com.apple.finder", "Documents", 0, x: 10)]
        let other = LiveWindow(
            record: window("com.apple.finder", "Other", 0, x: 1),
            processIdentifier: 10,
            accessibilityWindowID: 100,
            role: "AXWindow",
            subrole: "AXStandardWindow"
        )
        let documents = LiveWindow(
            record: window("com.apple.finder", "Documents", 7, x: 2),
            processIdentifier: 99,
            accessibilityWindowID: 5,
            role: "AXWindow",
            subrole: "AXStandardWindow"
        )
        let matches = WindowMatcher.match(saved: saved, live: [other, documents])
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].live.windowTitle, "Documents")
        XCTAssertEqual(matches[0].live.windowIndex, 7)
        XCTAssertEqual(matches[0].saved.frame.x, 10)

        let swapped = [
            LiveWindow(
                record: documents.record,
                processIdentifier: other.processIdentifier,
                accessibilityWindowID: other.accessibilityWindowID,
                role: "AXWindow",
                subrole: "AXStandardWindow"
            ),
            LiveWindow(
                record: other.record,
                processIdentifier: documents.processIdentifier,
                accessibilityWindowID: documents.accessibilityWindowID,
                role: "AXWindow",
                subrole: "AXStandardWindow"
            ),
        ]
        let swappedMatches = WindowMatcher.match(saved: saved, live: swapped)
        XCTAssertEqual(swappedMatches.map(\.live.windowTitle), ["Documents"])
        XCTAssertNotEqual(other.processIdentifier, documents.processIdentifier)
        XCTAssertNotEqual(other.accessibilityWindowID, documents.accessibilityWindowID)
    }

    func testIndexFallbackIgnoresProcessAndWindowID() {
        let saved = [window("com.apple.TextEdit", "Report", 0)]
        let live = [
            LiveWindow(
                record: window("com.apple.TextEdit", "Notes", 1),
                processIdentifier: 1,
                accessibilityWindowID: 50,
                role: "AXWindow",
                subrole: "AXStandardWindow"
            ),
            LiveWindow(
                record: window("com.apple.TextEdit", "Report Final", 0),
                processIdentifier: 2,
                accessibilityWindowID: 60,
                role: "AXWindow",
                subrole: "AXStandardWindow"
            ),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].live.windowIndex, 0)
        XCTAssertEqual(matches[0].live.windowTitle, "Report Final")
    }

    func testNonStandardRoleIsNotMatched() {
        let saved = [window("com.apple.finder", "Open", 0)]
        let dialog = LiveWindow(
            record: window("com.apple.finder", "Open", 0),
            processIdentifier: 4,
            accessibilityWindowID: 9,
            role: "AXWindow",
            subrole: "AXDialog"
        )
        XCTAssertTrue(WindowMatcher.match(saved: saved, live: [dialog]).isEmpty)
    }

    func testSameAccessibilityWindowIDDoesNotCrossApps() {
        let saved = [window("com.alpha.App", "Hello", 0)]
        let live = [
            LiveWindow(
                record: window("com.beta.App", "Hello", 0),
                processIdentifier: 8,
                accessibilityWindowID: 42,
                role: "AXWindow",
                subrole: "AXStandardWindow"
            ),
        ]
        XCTAssertTrue(WindowMatcher.match(saved: saved, live: live).isEmpty)
    }

    func testMissingAppsAreSkippedAndRetried() {
        let saved = [
            window("com.apple.finder", "Documents", 0),
            window("com.apple.Safari", "Start Page", 0),
            window(WindowMinderIdentity.bundleIdentifier, "Preferences", 0),
        ]
        let live = [window("com.apple.finder", "Documents", 3)]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.map(\.saved.bundleIdentifier), ["com.apple.finder"])
        let awaiting = LateWindowRetry.bundlesAwaitingWindows(
            saved: saved,
            liveBundleIdentifiers: Set(live.map(\.bundleIdentifier))
        )
        XCTAssertEqual(awaiting, ["com.apple.Safari"])
        XCTAssertFalse(LateWindowRetry.isFailedRestore(restored: matches.count, failed: 0, awaitingBundleIdentifiers: awaiting))
        XCTAssertFalse(LateWindowRetry.isFailedRestore(restored: 0, failed: 0, awaitingBundleIdentifiers: awaiting))
        XCTAssertTrue(LateWindowRetry.shouldRetry(awaiting: awaiting, elapsed: 0))
        XCTAssertTrue(LateWindowRetry.shouldRetry(awaiting: awaiting, elapsed: 29.9))
        XCTAssertFalse(LateWindowRetry.shouldRetry(awaiting: awaiting, elapsed: 30))
        XCTAssertFalse(LateWindowRetry.shouldRetry(awaiting: [], elapsed: 0))
        XCTAssertTrue(LateWindowRetry.isFailedRestore(restored: 0, failed: 2, awaitingBundleIdentifiers: []))
        XCTAssertEqual(LateWindowRetry.interval, 1)
        XCTAssertEqual(LateWindowRetry.duration, 30)

        let later = live + [window("com.apple.Safari", "Start Page", 4)]
        let retried = WindowMatcher.match(
            saved: saved.filter { $0.bundleIdentifier == "com.apple.Safari" },
            live: later
        )
        XCTAssertEqual(retried.map(\.live.windowTitle), ["Start Page"])
        XCTAssertTrue(LateWindowRetry.bundlesAwaitingWindows(
            saved: saved,
            liveBundleIdentifiers: Set(later.map(\.bundleIdentifier))
        ).isEmpty)
    }

    func testFirstRestorePassRunsWhenTheDisplayKeyFlickers() {
        XCTAssertTrue(RestoreDrive.shouldRunPass(index: 0, displayKeyChanged: false))
        XCTAssertTrue(RestoreDrive.shouldRunPass(index: 0, displayKeyChanged: true))
        XCTAssertTrue(RestoreDrive.shouldRunPass(index: 1, displayKeyChanged: false))
        XCTAssertFalse(RestoreDrive.shouldRunPass(index: 1, displayKeyChanged: true))
    }

    func testAFailedMoveIsRetried() {
        let saved = [
            window("com.apple.finder", "Documents", 0),
            window("com.apple.Safari", "Start Page", 0),
        ]
        // The move failed, so the window is not settled and stays in the retry.
        let settled = [window("com.apple.finder", "Documents", 0)]
        let retry = LateWindowRetry.windowsToRetry(saved: saved, matched: settled)
        XCTAssertEqual(retry.map(\.windowTitle), ["Start Page"])
    }

    func testSkippedWindowsOfARunningAppAreRetried() {
        let saved = [
            window("com.apple.finder", "A", 0),
            window("com.apple.finder", "B", 1),
            window("com.apple.Safari", "Start Page", 0),
            window(WindowMinderIdentity.bundleIdentifier, "Preferences", 0),
        ]
        let matched = [window("com.apple.finder", "A", 0)]
        let retry = LateWindowRetry.windowsToRetry(saved: saved, matched: matched)
        XCTAssertEqual(retry.map(\.windowTitle), ["B", "Start Page"])
        XCTAssertTrue(LateWindowRetry.shouldRetry(awaiting: retry.map(\.bundleIdentifier), elapsed: 29))
        XCTAssertFalse(LateWindowRetry.shouldRetry(awaiting: retry.map(\.bundleIdentifier), elapsed: 30))
    }

    func testMissingWindowsAreSkipped() {
        let saved = [
            window("com.apple.finder", "A", 0),
            window("com.apple.finder", "Gone", 1),
        ]
        let live = [
            window("com.apple.finder", "A", 0),
            window("com.apple.finder", "Extra", 2),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].saved.windowTitle, "A")
        XCTAssertEqual(matches[0].live.windowTitle, "A")
    }

    func testLateRetryDoesNotOverwriteAlreadyRestoredWindow() {
        let popup = window("com.example.WebApp", "Post / X", 0, x: 821)
        let main = window("com.example.WebApp", "X", 1, x: 792)
        // First pass matched the single live window ("X") to `main` (x: 792) and left `popup` (idx 0, x: 821) pending.
        let stillOneWindow = [LiveWindow(record: window("com.example.WebApp", "X", 0, x: 792))]
        XCTAssertTrue(
            LateWindowRetry.matchPending(pending: [popup], settled: [main], live: stillOneWindow).isEmpty
        )
        // Even if the live window's title changes, no new window opened, so it must not be moved to `popup`.
        let renamedWindow = [LiveWindow(record: window("com.example.WebApp", "Home / X", 0, x: 792))]
        XCTAssertTrue(
            LateWindowRetry.matchPending(pending: [popup], settled: [main], live: renamedWindow).isEmpty
        )
    }

    func testLateRetryRestoresSecondWindowOnceItOpensAndRetriesFailedMove() {
        let popup = window("com.example.WebApp", "Post / X", 0, x: 821)
        let main = window("com.example.WebApp", "X", 1, x: 792)
        // When a second window opens, `main` keeps claiming its window and only `popup` is matched.
        let twoWindows = [
            LiveWindow(record: window("com.example.WebApp", "X", 0, x: 792)),
            LiveWindow(record: window("com.example.WebApp", "Post / X", 1, x: 500)),
        ]
        let openedMatches = LateWindowRetry.matchPending(pending: [popup], settled: [main], live: twoWindows)
        XCTAssertEqual(openedMatches.count, 1)
        XCTAssertEqual(openedMatches[0].saved, popup)
        XCTAssertEqual(openedMatches[0].live.windowIndex, 1)

        // When one of two open windows failed to move on pass 1 (not in settled), late retry still retries it.
        let first = window("com.apple.Safari", "Docs", 0, x: 100)
        let second = window("com.apple.Safari", "Mail", 1, x: 900)
        let liveSafari = [
            LiveWindow(record: window("com.apple.Safari", "Docs", 0, x: 100)),
            LiveWindow(record: window("com.apple.Safari", "Mail", 1, x: 400)),
        ]
        let retryMatches = LateWindowRetry.matchPending(pending: [second], settled: [first], live: liveSafari)
        XCTAssertEqual(retryMatches.count, 1)
        XCTAssertEqual(retryMatches[0].saved, second)
        XCTAssertEqual(retryMatches[0].live.windowIndex, 1)
    }

    func testRenamedWindowMovedFarStillRestoresByIndex() {
        let saved = [window("com.apple.Safari", "Inbox", 0, x: 100)]
        let live = [window("com.apple.Safari", "News", 0, x: 1800)]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.saved.windowTitle, "Inbox")
        XCTAssertEqual(matches.first?.live.windowTitle, "News")
        XCTAssertEqual(matches.first?.saved.frame.x, 100)
    }

    func testTwoRenamedWindowsMovedFarStillRestore() {
        let saved = [
            window("com.apple.Safari", "Inbox", 0, x: 100),
            window("com.apple.Safari", "Calendar", 1, x: 900),
        ]
        let live = [
            window("com.apple.Safari", "News", 0, x: 1800),
            window("com.apple.Safari", "Mail", 1, x: 1860),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Inbox" }?.live.windowTitle, "News")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Calendar" }?.live.windowTitle, "Mail")
    }

    func testRetryAndLateLaunchRestoreRenamedWindowsMovedFar() {
        let saved = [window("com.apple.Safari", "Inbox", 0, x: 100)]
        let live = [LiveWindow(record: window("com.apple.Safari", "News", 0, x: 1800))]
        let retry = LateWindowRetry.matchPending(pending: saved, settled: [], live: live)
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry.first?.saved.windowTitle, "Inbox")
        XCTAssertEqual(retry.first?.live.windowTitle, "News")

        let launch = LateAppLaunchRestore.windowsToRestore(
            launchedBundleIdentifier: "com.apple.Safari",
            pending: saved,
            alreadyHandledBundles: []
        )
        let launchMatches = WindowMatcher.match(saved: launch, live: live.map(\.record))
        XCTAssertEqual(launchMatches.count, 1)
        XCTAssertEqual(launchMatches.first?.live.windowTitle, "News")

        let twoSaved = [
            window("com.apple.Safari", "Inbox", 0, x: 100),
            window("com.apple.Safari", "Calendar", 1, x: 900),
        ]
        let twoLive = [
            LiveWindow(record: window("com.apple.Safari", "News", 0, x: 1800)),
            LiveWindow(record: window("com.apple.Safari", "Mail", 1, x: 1860)),
        ]
        let twoRetry = LateWindowRetry.matchPending(pending: twoSaved, settled: [], live: twoLive)
        XCTAssertEqual(twoRetry.count, 2)
        XCTAssertEqual(twoRetry.first { $0.saved.windowTitle == "Inbox" }?.live.windowTitle, "News")
        XCTAssertEqual(twoRetry.first { $0.saved.windowTitle == "Calendar" }?.live.windowTitle, "Mail")
    }

    func testRenamedSiblingRestoresByIndexWhenAnotherTitleStillMatches() {
        let saved = [
            window("com.apple.Safari", "Inbox", 0, x: 100),
            window("com.apple.Safari", "News", 1, x: 900),
        ]
        let live = [
            window("com.apple.Safari", "Inbox", 0, x: 1800),
            window("com.apple.Safari", "Sports", 1, x: 1900),
        ]
        assertInboxAndNewsRestore(saved: saved, live: live)
    }

    func testNearestFrameDoesNotSwapWindowsMovedFar() {
        let saved = [
            window("com.apple.Safari", "Alpha", 0, x: 100),
            window("com.apple.Safari", "Beta", 1, x: 2000),
        ]
        let live = [
            window("com.apple.Safari", "Alpha renamed", 0, x: 900),
            window("com.apple.Safari", "Beta renamed", 1, x: 850),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Alpha" }?.live.windowIndex, 0)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Beta" }?.live.windowIndex, 1)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Alpha" }?.saved.frame.x, 100)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Beta" }?.saved.frame.x, 2000)

        let retry = LateWindowRetry.matchPending(
            pending: saved,
            settled: [],
            live: live.map { LiveWindow(record: $0) }
        )
        XCTAssertEqual(retry.first { $0.saved.windowTitle == "Alpha" }?.live.windowIndex, 0)
        XCTAssertEqual(retry.first { $0.saved.windowTitle == "Beta" }?.live.windowIndex, 1)

        let launch = LateAppLaunchRestore.windowsToRestore(
            launchedBundleIdentifier: "com.apple.Safari",
            pending: saved,
            alreadyHandledBundles: []
        )
        let launchMatches = WindowMatcher.match(saved: launch, live: live)
        XCTAssertEqual(launchMatches.first { $0.saved.windowTitle == "Alpha" }?.live.windowIndex, 0)
        XCTAssertEqual(launchMatches.first { $0.saved.windowTitle == "Beta" }?.live.windowIndex, 1)
    }

    func testSurvivingWindowsKeepTheirSavedFramesWhenIndexOrderIsUnchanged() {
        var failures: [String] = []
        for windowCount in 1...4 {
            for mask in 0..<(1 << windowCount) {
                let saved = (0..<windowCount).map { index in
                    window("com.apple.Safari", "Saved \(index)", index, x: Double(100 + index * 400))
                }
                var live: [WindowRecord] = []
                var survivors: [WindowRecord] = []
                for index in 0..<windowCount {
                    let closed = (mask & (1 << index)) != 0
                    if closed { continue }
                    let renamed = index % 2 == 1
                    let moved = index % 2 == 0
                    let title = renamed ? "Live \(index)" : "Saved \(index)"
                    let x = moved ? Double(1800 + index * 40) : Double(100 + index * 400)
                    live.append(window("com.apple.Safari", title, index, x: x))
                    survivors.append(saved[index])
                }
                if survivors.count < windowCount {
                    let newIndex = (0..<windowCount).first { (mask & (1 << $0)) != 0 } ?? windowCount
                    live.append(window("com.apple.Safari", "Brand New", newIndex, x: 2400))
                }
                let matches = WindowMatcher.match(saved: saved, live: live)
                for survivor in survivors {
                    guard let match = matches.first(where: { $0.saved.windowTitle == survivor.windowTitle }) else {
                        failures.append("count \(windowCount) mask \(mask) missed \(survivor.windowTitle)")
                        continue
                    }
                    if match.saved.frame != survivor.frame {
                        failures.append("count \(windowCount) mask \(mask) swapped \(survivor.windowTitle)")
                    }
                    let expected = live.first { $0.windowIndex == survivor.windowIndex && $0.windowTitle != "Brand New" }
                    if match.live.windowTitle != expected?.windowTitle {
                        failures.append("count \(windowCount) mask \(mask) \(survivor.windowTitle) -> \(match.live.windowTitle)")
                    }
                }
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
    }

    private func assertInboxAndNewsRestore(saved: [WindowRecord], live: [WindowRecord]) {
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Inbox" }?.live.windowTitle, "Inbox")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "News" }?.live.windowTitle, "Sports")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "News" }?.saved.frame.x, 900)

        let retry = LateWindowRetry.matchPending(
            pending: saved,
            settled: [],
            live: live.map { LiveWindow(record: $0) }
        )
        XCTAssertEqual(retry.count, 2)
        XCTAssertEqual(retry.first { $0.saved.windowTitle == "News" }?.live.windowTitle, "Sports")

        let launch = LateAppLaunchRestore.windowsToRestore(
            launchedBundleIdentifier: "com.apple.Safari",
            pending: saved,
            alreadyHandledBundles: []
        )
        let launchMatches = WindowMatcher.match(saved: launch, live: live)
        XCTAssertEqual(launchMatches.count, 2)
        XCTAssertEqual(launchMatches.first { $0.saved.windowTitle == "News" }?.live.windowTitle, "Sports")
    }

    func testReorderedTitleChangesMatchByNearestFrame() {
        let saved = [
            window("com.apple.Safari", "Inbox", 0, x: 10),
            window("com.apple.Safari", "Calendar", 1, x: 800),
        ]
        let live = [
            window("com.apple.Safari", "Calendar — today", 0, x: 800),
            window("com.apple.Safari", "Inbox — 3", 1, x: 10),
        ]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Inbox" }?.live.windowTitle, "Inbox — 3")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Inbox" }?.saved.frame.x, 10)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Calendar" }?.live.windowTitle, "Calendar — today")
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "Calendar" }?.live.frame.x, 800)
    }

    private func window(_ bundle: String, _ title: String, _ index: Int, x: Double = 0) -> WindowRecord {
        WindowRecord(
            bundleIdentifier: bundle,
            windowTitle: title,
            windowIndex: index,
            frame: WMRect(x: x, y: 0, width: 100, height: 80)
        )
    }

    private func identityPairs(_ matches: [WindowMatch]) -> [String] {
        matches.map {
            "\($0.saved.bundleIdentifier)#\($0.saved.windowIndex)#\($0.saved.windowTitle)->\($0.live.windowIndex)"
        }
        .sorted()
    }
}
