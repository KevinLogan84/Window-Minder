import Foundation

extension LateAppLaunchRestore {
    /// How long a newly launched app is watched for its windows.
    public static let watchDuration: TimeInterval = 30
    /// After a held window first appears, frame changes are the app settling.
    public static let holdSettleDuration: TimeInterval = 5
    /// After this long, a frame change that follows any input in the app, such as
    /// a tiling shortcut or a double-click on the title bar, counts as the user's.
    public static let holdInputSettleDuration: TimeInterval = 15

    /// Pairs for a guarded move. Only live windows at an expected frame take part,
    /// so a window handled earlier is never moved again.
    public static func guardedMatches(
        saved: [WindowRecord],
        live: [WindowRecord],
        expected: [Int: WMRect],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [WindowMatch] {
        let open = live.filter { window in
            expected[window.windowIndex].map { !userHasPlaced(firstSeen: $0, current: window.frame) } ?? false
        }
        let direct = WindowMatcher.match(saved: saved, live: open, ignoredBundleIdentifiers: ignoredBundleIdentifiers)
        if direct.count == saved.count || open.count != expected.count { return direct }
        let ranked = saved.sorted { $0.windowIndex < $1.windowIndex }
        return WindowMatcher.match(
            saved: WindowBundleIndex.reindexing(ranked),
            live: WindowBundleIndex.reindexing(open),
            ignoredBundleIdentifiers: ignoredBundleIdentifiers
        ).map { WindowMatch(saved: ranked[$0.saved.windowIndex], live: open[$0.live.windowIndex]) }
    }

    /// True when the user may already be working in the app: it is frontmost and
    /// a key, click, or scroll arrived after `windowMayHaveAppeared`.
    public static func userMayBeUsing(
        bundleIdentifier: String,
        frontmostBundleIdentifier: String?,
        secondsSinceInput: TimeInterval,
        secondsSinceWindowMayHaveAppeared: TimeInterval
    ) -> Bool {
        guard frontmostBundleIdentifier == bundleIdentifier else { return false }
        return secondsSinceInput < secondsSinceWindowMayHaveAppeared
    }

    /// The same window in an earlier read of one app. A window is paired by its
    /// place in the list only when no window opened or closed in between.
    public static func earlierRead(of window: WindowRecord, in earlier: [WindowRecord], now: [WindowRecord]) -> WindowRecord? {
        let titled = earlier.filter { $0.windowTitle == window.windowTitle }
        if let same = titled.first(where: { $0.windowIndex == window.windowIndex }) { return same }
        if titled.count == 1, now.filter({ $0.windowTitle == window.windowTitle }).count == 1 { return titled[0] }
        guard earlier.count == now.count,
              let same = earlier.first(where: { $0.windowIndex == window.windowIndex }),
              !now.contains(where: { $0.windowTitle == same.windowTitle })
        else { return nil }
        return same
    }
}

/// Saved positions of windows that were never restored. Snapshots keep writing
/// the saved frame until the user moves that window somewhere else. An app that
/// is still loading, timed out, closed, or moving its own windows keeps them.
struct HeldPlacements {
    private struct Hold {
        var saved: WindowRecord
        var baseline: WMRect?
        var seenAt: TimeInterval = 0
    }

    private struct Group {
        var holds: [Hold]
        /// Siblings of the same app whose live frames are already trusted.
        var released: [WindowRecord] = []
        var observedAt: TimeInterval = 0
        var appQuit = false
    }

    struct Evidence {
        var now: TimeInterval
        var settle: TimeInterval = LateAppLaunchRestore.holdSettleDuration
        /// When the user last dragged in each app while it was frontmost.
        var lastDrag: [String: TimeInterval] = [:]
        var inputSettle: TimeInterval = LateAppLaunchRestore.holdInputSettleDuration
        /// When the user last typed, clicked, or scrolled in each app.
        var lastUse: [String: TimeInterval] = [:]
    }

    private var groups: [String: Group] = [:]

    var isEmpty: Bool { groups.isEmpty }

    func isHolding(_ bundle: String) -> Bool { groups[bundle] != nil }

    func awaitsFirstSight(_ bundle: String) -> Bool {
        groups[bundle]?.holds.contains { $0.baseline == nil } ?? false
    }

    /// True when the held app has no other running process, so a launch is a fresh start.
    func canRewatch(_ bundle: String, runningProcesses: Int) -> Bool {
        guard let group = groups[bundle], group.released.isEmpty else { return false }
        return group.appQuit || runningProcesses <= 1
    }

    var records: [WindowRecord] {
        groups.keys.sorted().flatMap { groups[$0]?.holds.map(\.saved) ?? [] }
    }

    /// The baseline is always taken from the next snapshot, after any failed move.
    mutating func hold(_ records: [WindowRecord], released: [WindowRecord] = []) {
        for (bundle, saved) in Dictionary(grouping: records, by: \.bundleIdentifier) {
            groups[bundle] = Group(holds: saved.map { Hold(saved: $0) }, released: released)
        }
    }

    mutating func release(_ bundle: String) {
        groups[bundle] = nil
    }

    mutating func removeAll() {
        groups = [:]
    }

    private static func same(_ lhs: WMRect, _ rhs: WMRect) -> Bool {
        !LateAppLaunchRestore.userHasPlaced(firstSeen: lhs, current: rhs)
    }

    /// Live windows that belong to held records. A window still at a baseline is
    /// that hold's window whatever its title or order. The rest are shared out
    /// after the released siblings have claimed theirs.
    private static func assign(_ group: Group, live: [WindowRecord]) -> [Int: WindowRecord] {
        var open = live
        var result: [Int: WindowRecord] = [:]
        for (index, hold) in group.holds.enumerated() {
            guard let baseline = hold.baseline,
                  let found = open.firstIndex(where: { same($0.frame, baseline) }) else { continue }
            result[index] = open.remove(at: found)
        }
        let waiting = group.holds.indices.filter { result[$0] == nil }
        guard !waiting.isEmpty, !open.isEmpty else { return result }
        // Released siblings claim first, by title and then by nearness.
        var siblings = group.released
        for sibling in group.released {
            guard let found = open.firstIndex(where: { $0.windowTitle == sibling.windowTitle }) else { continue }
            let heldClaims = waiting.contains { group.holds[$0].saved.windowTitle == sibling.windowTitle }
            if heldClaims { continue }
            open.remove(at: found)
            siblings.removeAll { $0 == sibling }
        }
        let spare = max(0, open.count - siblings.count)
        guard spare > 0 else { return result }
        if !siblings.isEmpty {
            func distance(_ window: WindowRecord) -> Double {
                siblings.map { abs($0.frame.x - window.frame.x) + abs($0.frame.y - window.frame.y) }.min() ?? 0
            }
            open = Array(open.sorted { distance($0) > distance($1) }.prefix(spare))
        }
        open.sort { $0.windowIndex < $1.windowIndex }
        var unassigned = waiting
        for index in waiting {
            if let found = open.firstIndex(where: { $0.windowTitle == group.holds[index].saved.windowTitle }) {
                result[index] = open.remove(at: found)
                unassigned.removeAll { $0 == index }
            }
        }
        for (index, window) in zip(unassigned, open) {
            result[index] = window
        }
        return result
    }

    /// Updates holds from a fresh capture. `running` includes hidden apps.
    mutating func observe(captured: [WindowRecord], running: Set<String>, unread: Set<String>, evidence: Evidence) {
        for bundle in groups.keys.sorted() {
            guard var group = groups[bundle] else { continue }
            if !running.contains(bundle) {
                // The next launch opens wherever the app chooses, so start over.
                for index in group.holds.indices { group.holds[index].baseline = nil }
                group.appQuit = true
                groups[bundle] = group
                continue
            }
            group.appQuit = false
            groups[bundle] = group
            guard !unread.contains(bundle) else { continue }
            let live = captured.filter { $0.bundleIdentifier == bundle }
            guard !live.isEmpty else { continue }
            // A released sibling that was closed no longer claims a window.
            let anchored = group.holds.filter { hold in
                hold.baseline.map { base in live.contains { Self.same($0.frame, base) } } ?? false
            }.count
            if group.released.count > live.count - anchored {
                let titles = Set(live.map(\.windowTitle))
                let ordered = group.released.filter { titles.contains($0.windowTitle) }
                    + group.released.filter { !titles.contains($0.windowTitle) }
                group.released = Array(ordered.prefix(max(0, live.count - anchored)))
            }
            let assigned = Self.assign(group, live: live)
            let dragged = evidence.lastDrag[bundle].map { $0 > group.observedAt } ?? false
            let used = evidence.lastUse[bundle].map { $0 > group.observedAt } ?? false
            var kept: [Hold] = []
            for (index, var hold) in group.holds.enumerated() {
                guard let window = assigned[index] else {
                    kept.append(hold)
                    continue
                }
                guard let baseline = hold.baseline else {
                    hold.baseline = window.frame
                    hold.seenAt = evidence.now
                    kept.append(hold)
                    continue
                }
                if !Self.same(baseline, window.frame) {
                    let age = evidence.now - hold.seenAt
                    if (dragged && age >= evidence.settle) || (used && age >= evidence.inputSettle) {
                        group.released.append(window)
                        continue
                    }
                    // The app moved its own window.
                    hold.baseline = window.frame
                }
                kept.append(hold)
            }
            group.holds = kept
            group.observedAt = evidence.now
            groups[bundle] = kept.isEmpty ? nil : group
        }
    }

    /// `snapshot` with held windows written at their saved frames.
    func protecting(_ snapshot: [WindowRecord], captured: [WindowRecord]) -> [WindowRecord] {
        var result = snapshot
        for bundle in groups.keys.sorted() {
            guard let group = groups[bundle] else { continue }
            let live = captured.filter { $0.bundleIdentifier == bundle }
            let assigned = Self.assign(group, live: live)
            var written = Set<Int>()
            var missing: [WindowRecord] = []
            for (index, hold) in group.holds.enumerated() {
                if let window = assigned[index],
                   let found = result.indices.first(where: { !written.contains($0) && result[$0] == window }) {
                    result[found] = hold.saved
                    written.insert(found)
                } else {
                    missing.append(hold.saved)
                }
            }
            for saved in missing {
                // An earlier snapshot's copy of this record.
                let copy = result.indices.first {
                    !written.contains($0) && result[$0].bundleIdentifier == bundle
                        && result[$0].frame == saved.frame && !live.contains(result[$0])
                }
                if let copy {
                    result[copy] = saved
                    written.insert(copy)
                } else if group.released.isEmpty || !result.contains(where: { $0.bundleIdentifier == bundle }) {
                    // Like any settled app, a sibling that is gone is not added back.
                    written.insert(result.count)
                    result.append(saved)
                }
            }
            var used = Set(result.indices.filter { !written.contains($0) && result[$0].bundleIdentifier == bundle }
                .map { result[$0].windowIndex })
            for index in written.sorted() {
                if used.contains(result[index].windowIndex) {
                    result[index].windowIndex = (used.max() ?? -1) + 1
                }
                used.insert(result[index].windowIndex)
            }
        }
        return result
    }
}
