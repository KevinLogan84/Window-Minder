import Foundation

extension LateAppLaunchRestore {
    /// How long a newly launched app is watched for its first window.
    public static let watchDuration: TimeInterval = 30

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
}

/// Saved positions of apps that were never restored. Snapshots keep writing the
/// saved frame until the user moves that window away from where it was first seen.
/// An app that is still loading, timed out, or closed keeps its saved frames.
struct HeldPlacements {
    private struct Hold {
        var saved: WindowRecord
        var baseline: WMRect?
    }

    private struct Group {
        var holds: [Hold]
        var released: [WindowRecord] = []
        var userVisited = false
        var appQuit = false
    }

    private var groups: [String: Group] = [:]

    var isEmpty: Bool { groups.isEmpty }

    /// True when the held app has no other running process, so a launch is a fresh start.
    func canRewatch(_ bundle: String, runningProcesses: Int) -> Bool {
        guard let group = groups[bundle], group.released.isEmpty else { return false }
        return group.appQuit || runningProcesses <= 1
    }

    var records: [WindowRecord] {
        groups.keys.sorted().flatMap { groups[$0]?.holds.map(\.saved) ?? [] }
    }

    /// Released siblings of apps that still have held windows.
    var released: [WindowRecord] {
        groups.keys.sorted().flatMap { groups[$0]?.released ?? [] }
    }

    mutating func hold(_ records: [WindowRecord], seen live: [WindowRecord], released: [WindowRecord] = []) {
        for (bundle, saved) in Dictionary(grouping: records, by: \.bundleIdentifier) {
            let matches = LateWindowRetry.matchPending(
                pending: saved,
                settled: released,
                live: live.filter { $0.bundleIdentifier == bundle }.map { LiveWindow(record: $0) }
            )
            groups[bundle] = Group(
                holds: saved.map { record in
                    Hold(saved: record, baseline: matches.first { $0.saved == record }?.live.frame)
                },
                released: released
            )
        }
    }

    /// The user brought this app forward, so a later frame change can be theirs.
    mutating func noteVisit(_ bundle: String) {
        groups[bundle]?.userVisited = true
    }

    mutating func release(_ bundle: String) {
        groups[bundle] = nil
    }

    mutating func removeAll() {
        groups = [:]
    }

    /// Updates holds from a fresh capture. `running` includes hidden apps.
    mutating func observe(captured: [WindowRecord], running: Set<String>, unread: Set<String>) {
        for bundle in groups.keys.sorted() {
            guard var group = groups[bundle] else { continue }
            if !running.contains(bundle) {
                // The next launch opens wherever the app chooses, so start over.
                for index in group.holds.indices { group.holds[index].baseline = nil }
                group.userVisited = false
                group.appQuit = true
                groups[bundle] = group
                continue
            }
            group.appQuit = false
            groups[bundle] = group
            guard !unread.contains(bundle) else { continue }
            let live = captured.filter { $0.bundleIdentifier == bundle }
            guard !live.isEmpty else { continue }
            let matches = LateWindowRetry.matchPending(
                pending: group.holds.map(\.saved),
                settled: group.released,
                live: live.map { LiveWindow(record: $0) }
            )
            let baselines = group.holds.compactMap(\.baseline)
            var kept: [Hold] = []
            for var hold in group.holds {
                guard let match = matches.first(where: { $0.saved == hold.saved }) else {
                    kept.append(hold)
                    continue
                }
                guard let baseline = hold.baseline else {
                    hold.baseline = match.live.frame
                    kept.append(hold)
                    continue
                }
                // A frame that equals another held window's first frame is a reorder.
                let stillAtSomeBaseline = baselines.contains {
                    !LateAppLaunchRestore.userHasPlaced(firstSeen: $0, current: match.live.frame)
                }
                if !stillAtSomeBaseline, LateAppLaunchRestore.userHasPlaced(firstSeen: baseline, current: match.live.frame) {
                    if group.userVisited {
                        group.released.append(hold.saved)
                        continue
                    }
                    // The app moved its own window while in the background.
                    hold.baseline = match.live.frame
                }
                kept.append(hold)
            }
            group.holds = kept
            groups[bundle] = kept.isEmpty ? nil : group
        }
    }
}
