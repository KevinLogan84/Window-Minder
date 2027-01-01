import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class AuditJanuaryTests: XCTestCase {
    private let app = "com.example.Browser"

    private func w(_ title: String, _ index: Int, x: Double, width: Double = 600, height: Double = 500) -> WindowRecord {
        WindowRecord(bundleIdentifier: app, windowTitle: title, windowIndex: index,
                     frame: WMRect(x: x, y: 100, width: width, height: height))
    }

    private func merge(_ saved: [WindowRecord], _ live: [WindowRecord], unseen: Int, frames: [WMRect] = []) -> [WindowRecord] {
        SnapshotMerge.merging(saved: saved, captured: live, runningBundleIdentifiers: [app],
                              unseenWindowCountByBundle: [app: unseen],
                              unseenFramesByBundle: frames.isEmpty ? [:] : [app: frames])
    }

    // MARK: M5

    func testRenamedWindowMatchesAfterReordering() {
        let saved = [w("Inbox", 0, x: 100), w("News", 1, x: 900)]
        let live = [w("Sports", 0, x: 1300), w("Inbox", 1, x: 1200)]
        let matches = WindowMatcher.match(saved: saved, live: live)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first { $0.saved.windowTitle == "News" }?.live.windowTitle, "Sports")
        let retry = LateWindowRetry.matchPending(pending: [saved[1]], settled: [saved[0]],
                                                 live: live.map { LiveWindow(record: $0) })
        XCTAssertEqual(retry.map(\.live.windowTitle), ["Sports"])
        XCTAssertEqual(merge(saved, live, unseen: 1).count, 2)
    }

    func testTwoAmbiguousLeftoversAreNotGuessed() {
        let saved = [w("A", 0, x: 0), w("B", 1, x: 700), w("C", 2, x: 1400), w("D", 3, x: 2100)]
        let live = [w("X", 0, x: 300), w("Y", 1, x: 1000), w("A", 2, x: 1700), w("B", 3, x: 2400)]
        XCTAssertEqual(WindowMatcher.match(saved: saved, live: live).count, 2)
    }

    // MARK: M6

    func testMergeKeepsTheWindowThatIsOnAnotherSpace() {
        let saved = [w("OtherTab", 0, x: 100), w("HereTab", 1, x: 900)]
        let live = [w("HereTab2", 0, x: 900)]
        for frames in [[], [saved[0].frame]] {
            let merged = merge(saved, live, unseen: 1, frames: frames)
            XCTAssertEqual(merged.map(\.windowTitle), ["HereTab2", "OtherTab"])
        }
    }

    func testMergeKeepsOtherSpaceWindowWhenVisibleOneMoved() {
        let saved = [w("OtherTab", 0, x: 100), w("HereTab", 1, x: 900)]
        let merged = merge(saved, [w("HereTab2", 0, x: 1500)], unseen: 1, frames: [saved[0].frame])
        XCTAssertEqual(merged.map(\.windowTitle), ["HereTab2", "OtherTab"])
    }

    func testSmallVisibleWindowDoesNotHideOtherSpaceWindow() {
        let small = w("Small", 0, x: 100, width: 442, height: 176)
        let big = w("Big", 1, x: 900)
        let unseen = ServerWindowCensus.unseenCount(serverCount: 1, captured: [small])
        XCTAssertEqual(unseen, 1)
        let frames = ServerWindowCensus.unseenFrames(server: [big.frame], captured: [small])
        XCTAssertEqual(frames, [big.frame])
        XCTAssertEqual(merge([small, big], [small], unseen: unseen, frames: frames).map(\.windowTitle), ["Small", "Big"])
        XCTAssertEqual(ServerWindowCensus.unseenFrames(server: [big.frame], captured: [w("Z", 0, x: 50)]), [])
    }

    // MARK: Generated comparison and growth

    private struct Seeded {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    private func near(_ l: WMRect, _ r: WMRect) -> Bool {
        abs(l.x - r.x) <= 40 && abs(l.y - r.y) <= 40 && abs(l.width - r.width) <= 40 && abs(l.height - r.height) <= 40
    }

    /// The matcher as of 7646e52, for unique titles and one app.
    private func previousMatcher(_ saved: [WindowRecord], _ live: [WindowRecord]) -> [String: String] {
        var result: [String: String] = [:]
        var open = live
        for s in saved {
            if let i = open.firstIndex(where: { $0.windowTitle == s.windowTitle }) {
                result[s.windowTitle] = open.remove(at: i).windowTitle
            }
        }
        var rest = saved.filter { result[$0.windowTitle] == nil }
        if rest.count >= 2, open.count >= 2,
           open.allSatisfy({ l in rest.contains { near($0.frame, l.frame) } }),
           rest.allSatisfy({ s in open.contains { near(s.frame, $0.frame) } }) {
            var candidates: [(Int, Int, Double)] = []
            for (i, s) in rest.enumerated() {
                for (j, l) in open.enumerated() { candidates.append((i, j, abs(s.frame.x - l.frame.x))) }
            }
            candidates.sort { ($0.2, $0.0, $0.1) < ($1.2, $1.0, $1.1) }
            var usedS = Set<Int>(), usedL = Set<Int>()
            for (i, j, _) in candidates where !usedS.contains(i) && !usedL.contains(j) {
                usedS.insert(i); usedL.insert(j)
                result[rest[i].windowTitle] = open[j].windowTitle
            }
            rest = rest.enumerated().filter { !usedS.contains($0.offset) }.map(\.element)
            open = open.enumerated().filter { !usedL.contains($0.offset) }.map(\.element)
        }
        for s in rest {
            if let i = open.firstIndex(where: { $0.windowIndex == s.windowIndex }) {
                result[s.windowTitle] = open.remove(at: i).windowTitle
            }
        }
        return result
    }

    func testGeneratedCasesNeverChangeExistingPairsOrLoseHiddenWindows() {
        var random = Seeded(state: 2027)
        var added = 0
        for _ in 0..<3000 {
            let count = 1 + random.next(5)
            let spacing = random.next(4) == 0 ? 20.0 : 700.0
            let saved = (0..<count).map { w("S\($0)", $0, x: Double($0) * spacing) }
            let moved = random.next(2) == 0
            var live: [WindowRecord] = [], hidden: [WindowRecord] = []
            for s in saved {
                if random.next(4) == 0 { hidden.append(s); continue }
                var l = s
                if random.next(2) == 0 { l.windowTitle = "R" + s.windowTitle }
                if moved { l.frame.x = Double(random.next(3000)) }
                live.append(l)
            }
            if random.next(4) == 0 { live.append(w("New", 0, x: Double(random.next(3000)))) }
            for j in live.indices.reversed() where j > 0 { live.swapAt(j, random.next(j + 1)) }
            live = WindowBundleIndex.reindexing(live)

            let before = previousMatcher(saved, live)
            let matches = WindowMatcher.match(saved: saved, live: live)
            let after = Dictionary(uniqueKeysWithValues: matches.map { ($0.saved.windowTitle, $0.live.windowTitle) })
            XCTAssertEqual(Set(after.values).count, after.count)
            for (s, l) in before { XCTAssertEqual(after[s], l) }
            XCTAssertLessThanOrEqual(after.count - before.count, 1)
            added += after.count - before.count

            guard !hidden.isEmpty, !live.isEmpty else { continue }
            let merged = merge(saved, live, unseen: hidden.count, frames: hidden.map(\.frame))
            let titles = Set(merged.map(\.windowTitle))
            let hasNew = live.contains { $0.windowTitle == "New" }
            for h in hidden where !hasNew || !live.contains(where: { near($0.frame, h.frame) }) {
                XCTAssertTrue(titles.contains(h.windowTitle))
            }
            XCTAssertLessThanOrEqual(merged.count, live.count + hidden.count)
            XCTAssertLessThanOrEqual(merge(saved, live, unseen: hidden.count).count, max(saved.count, live.count))
        }
        XCTAssertGreaterThan(added, 0)
    }

    func testHiddenHelperAtTheSameSpotDoesNotDuplicate() {
        let saved = [w("Tab1", 0, x: 100)]
        XCTAssertEqual(merge(saved, [w("Tab2", 0, x: 100)], unseen: 1, frames: [saved[0].frame]).map(\.windowTitle), ["Tab2"])
    }

    func testNewWindowDoesNotEvictOtherSpaceWindow() {
        let saved = [w("Here", 0, x: 100), w("Other", 1, x: 900)]
        let merged = merge(saved, [w("New", 0, x: 500), w("Here", 1, x: 100)], unseen: 1, frames: [saved[1].frame])
        XCTAssertEqual(merged.map(\.windowTitle), ["New", "Here", "Other"])
    }

    func testRepeatedCyclesDoNotGrowLayouts() {
        let hidden = w("Hidden", 2, x: 2000)
        var withHelper = [w("Inbox", 0, x: 100), w("News", 1, x: 900)]
        var withHidden = withHelper + [hidden]
        var stored = withHidden
        var churn = withHelper
        var apart = withHelper
        for cycle in 0..<40 {
            let renamed = w("Tab \(cycle)", 0, x: cycle % 3 == 0 ? 900 : 1300)
            let fixed = w("Inbox", 0, x: 100)
            let live = WindowBundleIndex.reindexing(cycle % 2 == 0 ? [renamed, fixed] : [fixed, renamed])
            withHelper = merge(withHelper, live, unseen: 1)
            XCTAssertEqual(withHelper.count, 2)
            withHidden = merge(withHidden, live, unseen: 1, frames: [hidden.frame])
            XCTAssertEqual(withHidden.count, 3)
            XCTAssertTrue(withHidden.contains { $0.windowTitle == "Hidden" })
            stored = LayoutOverwrite.prepareStore(existing: stored, captured: live, runningBundleIdentifiers: [app],
                                                  unseenWindowCountByBundle: [app: 1],
                                                  unseenFramesByBundle: [app: [hidden.frame]]).windows
            XCTAssertEqual(stored.count, 3)
            let busy = WindowBundleIndex.reindexing(cycle % 4 == 0 ? live + [w("Extra \(cycle)", 0, x: 2700)] : live)
            churn = merge(churn, busy, unseen: 1, frames: [w("", 0, x: 100).frame])
            XCTAssertLessThanOrEqual(churn.count, 3)
            apart = merge(apart, busy, unseen: 1, frames: [w("", 0, x: 2700).frame])
            XCTAssertLessThanOrEqual(apart.count, busy.count + 1)
        }
    }

    // MARK: M7

    private func panel(_ uuid: String, x: Double) -> DisplayDescriptor {
        DisplayDescriptor(uuid: uuid, frame: WMRect(x: x, y: 0, width: 1920, height: 1080),
                          pixelWidth: 1920, pixelHeight: 1080, vendorID: 1111, productID: 2222, serialNumber: 0)
    }

    func testIdenticalPanelsStaySeparateWhenIDsAndMainDisplayChange() {
        let saved = [panel("OLD-L", x: 0), panel("OLD-R", x: 1920)]
        let current = [panel("NEW-L", x: -1920), panel("NEW-R", x: 0)]
        XCTAssertEqual(WindowPlacement.frame(w("L", 0, x: 100).frame, savedDisplays: saved, currentDisplays: current).x, -1820)
        XCTAssertEqual(WindowPlacement.frame(w("R", 0, x: 2020).frame, savedDisplays: saved, currentDisplays: current).x, 100)
    }

    func testOneChangedIDDoesNotShareAPanel() {
        let saved = [panel("L", x: 0), panel("R", x: 1920)]
        let current = [panel("R", x: 0), panel("NEW", x: 1920)]
        XCTAssertEqual(WindowPlacement.frame(w("L", 0, x: 100).frame, savedDisplays: saved, currentDisplays: current).x, 2020)
        XCTAssertEqual(WindowPlacement.frame(w("R", 0, x: 2020).frame, savedDisplays: saved, currentDisplays: current).x, 100)
    }

    // MARK: M1 policy

    func testInputGuardOnlyCountsInputInThatApp() {
        XCTAssertTrue(LateAppLaunchRestore.userMayBeUsing(bundleIdentifier: app, frontmostBundleIdentifier: app,
                                                          secondsSinceInput: 0.2, secondsSinceWindowMayHaveAppeared: 1))
        XCTAssertFalse(LateAppLaunchRestore.userMayBeUsing(bundleIdentifier: app, frontmostBundleIdentifier: app,
                                                           secondsSinceInput: 2, secondsSinceWindowMayHaveAppeared: 1))
        XCTAssertFalse(LateAppLaunchRestore.userMayBeUsing(bundleIdentifier: app, frontmostBundleIdentifier: "other",
                                                           secondsSinceInput: 0.2, secondsSinceWindowMayHaveAppeared: 1))
    }

    func testHeldPlacementsSurviveReorderAndRelaunch() {
        var held = HeldPlacements()
        let saved = [w("A", 0, x: 0), w("B", 1, x: 700)]
        held.hold(saved)
        func see(_ live: [WindowRecord], _ now: Double, drag: Double? = nil, running: Bool = true, unread: Bool = false) {
            held.observe(captured: live, running: running ? [app] : [], unread: unread ? [app] : [],
                         evidence: .init(now: now, settle: 5, lastDrag: drag.map { [app: $0] } ?? [:]))
        }
        see([w("A1", 0, x: 300), w("B1", 1, x: 1000)], 0)
        see([w("A1", 0, x: 350), w("B1", 1, x: 1000)], 2, drag: 1)
        XCTAssertEqual(held.records.count, 2, "still settling")
        see([w("B2", 0, x: 1000), w("A2", 1, x: 350)], 10, drag: 9)
        see([w("B2", 0, x: 1000), w("A2", 1, x: 400)], 20)
        see([], 25, unread: true)
        XCTAssertEqual(held.records.count, 2)
        see([], 30, running: false)
        see([w("A", 0, x: 500), w("B", 1, x: 1200)], 40)
        XCTAssertEqual(held.records.count, 2)

        see([w("A", 0, x: 50), w("B", 1, x: 1200)], 50, drag: 49)
        XCTAssertEqual(held.records.map(\.windowTitle), ["B"])
        // Titles change and B comes forward: A's frame stays A's.
        let swapped = [w("B9", 0, x: 1200), w("A9", 1, x: 50)]
        see(swapped, 60)
        XCTAssertEqual(held.protecting(swapped, captured: swapped).map(\.frame.x), [700, 50])
        // A closes: B is still protected, then released by a drag.
        let alone = [w("B", 0, x: 1200)]
        see(alone, 70)
        XCTAssertEqual(held.protecting(alone, captured: alone).map(\.frame.x), [700])
        see([w("B", 0, x: 1500)], 80, drag: 79)
        XCTAssertTrue(held.isEmpty)

        // A tiling shortcut or menu command also releases, after a longer settle.
        held.hold([saved[0]])
        func tile(_ x: Double, _ now: Double) {
            held.observe(captured: [w("A", 0, x: x)], running: [app], unread: [],
                         evidence: .init(now: now, settle: 5, inputSettle: 15, lastUse: [app: now - 1]))
        }
        tile(300, 100)
        tile(400, 108)
        XCTAssertFalse(held.isEmpty)
        tile(500, 120)
        XCTAssertTrue(held.isEmpty)
    }

    func testEarlierReadDoesNotConfuseANewWindow() {
        let first = [w("A", 0, x: 100)]
        let now = [w("B", 0, x: 600), w("A", 1, x: 100)]
        XCTAssertNil(LateAppLaunchRestore.earlierRead(of: now[0], in: first, now: now))
        XCTAssertEqual(LateAppLaunchRestore.earlierRead(of: now[1], in: first, now: now), first[0])
    }
}
