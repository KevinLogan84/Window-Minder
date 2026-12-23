import Foundation

public struct WindowMatch: Equatable, Sendable {
    public var saved: WindowRecord
    public var live: WindowRecord

    public init(saved: WindowRecord, live: WindowRecord) {
        self.saved = saved
        self.live = live
    }
}

/// A window that exists right now. Process id and the Accessibility window id are
/// recorded so callers can pass them through, and matching never reads them:
/// both change after a restart. `role` and `subrole` limit the match to standard windows.
public struct LiveWindow: Equatable, Sendable {
    public var record: WindowRecord
    public var processIdentifier: Int32
    public var accessibilityWindowID: UInt32?
    public var role: String?
    public var subrole: String?

    public init(
        record: WindowRecord,
        processIdentifier: Int32 = 0,
        accessibilityWindowID: UInt32? = nil,
        role: String? = nil,
        subrole: String? = nil
    ) {
        self.record = record
        self.processIdentifier = processIdentifier
        self.accessibilityWindowID = accessibilityWindowID
        self.role = role
        self.subrole = subrole
    }
}

/// Pairs saved windows with live windows of the same app.
///
/// Title plus bundle identifier wins. When several windows share a title, the
/// same window index is preferred. If the title no longer matches, the bundle
/// identifier and window index are the fallback. A live window is used at most
/// once. Ignored bundle identifiers, including Window Minder itself, are skipped.
public enum WindowMatcher {
    public static func match(
        saved: [WindowRecord],
        live: [LiveWindow],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [WindowMatch] {
        let records = live.filter(isStandard).map(\.record)
        return match(saved: saved, live: records, ignoredBundleIdentifiers: ignoredBundleIdentifiers)
    }

    public static func match(
        saved: [WindowRecord],
        live: [WindowRecord],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [WindowMatch] {
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        let savedWindows = saved.filter { isEligible($0, ignored: ignored) }
        let liveWindows = live.filter { isEligible($0, ignored: ignored) }
        let bundleIDs = Set(savedWindows.map(\.bundleIdentifier)).sorted()

        var matches: [WindowMatch] = []
        var usedLive = Set<Int>()

        for bundleID in bundleIDs {
            let savedIndexes = savedWindows.indices.filter { savedWindows[$0].bundleIdentifier == bundleID }
            let liveIndexes = liveWindows.indices.filter { liveWindows[$0].bundleIdentifier == bundleID }
            let orderedSaved = savedIndexes.sorted { lhs, rhs in
                let left = savedWindows[lhs]
                let right = savedWindows[rhs]
                if left.windowIndex != right.windowIndex {
                    return left.windowIndex < right.windowIndex
                }
                return left.windowTitle < right.windowTitle
            }

            var unmatchedSaved: [Int] = []
            for savedIndex in orderedSaved {
                let record = savedWindows[savedIndex]
                if let liveIndex = liveIndexes.first(where: { index in
                    !usedLive.contains(index)
                        && liveWindows[index].windowTitle == record.windowTitle
                        && liveWindows[index].windowIndex == record.windowIndex
                }) {
                    matches.append(WindowMatch(saved: record, live: liveWindows[liveIndex]))
                    usedLive.insert(liveIndex)
                } else {
                    unmatchedSaved.append(savedIndex)
                }
            }

            let titles = Set(unmatchedSaved.map { savedWindows[$0].windowTitle }).sorted()
            var matchedByTitle = Set<Int>()
            for title in titles {
                let savedGroup = unmatchedSaved
                    .filter { savedWindows[$0].windowTitle == title }
                    .sorted { savedWindows[$0].windowIndex < savedWindows[$1].windowIndex }
                let liveGroup = liveIndexes
                    .filter { !usedLive.contains($0) && liveWindows[$0].windowTitle == title }
                    .sorted { liveWindows[$0].windowIndex < liveWindows[$1].windowIndex }
                for (offset, savedIndex) in savedGroup.enumerated() where offset < liveGroup.count {
                    let liveIndex = liveGroup[offset]
                    matches.append(WindowMatch(saved: savedWindows[savedIndex], live: liveWindows[liveIndex]))
                    usedLive.insert(liveIndex)
                    matchedByTitle.insert(savedIndex)
                }
            }

            let stillUnmatched = unmatchedSaved.filter { !matchedByTitle.contains($0) }
            let unusedAtFallback = liveIndexes.filter { !usedLive.contains($0) }
            // Frames can tell windows apart only when more than one window is still
            // unmatched on both sides. A single leftover window keeps the index
            // fallback so a closed window is not paired with a newly opened one.
            let pairByFrame = stillUnmatched.count >= 2 && unusedAtFallback.count >= 2
            for savedIndex in stillUnmatched {
                let record = savedWindows[savedIndex]
                let unused = liveIndexes.filter { !usedLive.contains($0) }
                guard !unused.isEmpty else { continue }
                let liveIndex: Int
                if pairByFrame, let nearest = nearestLiveIndex(
                    to: record,
                    among: unused,
                    liveWindows: liveWindows
                ) {
                    liveIndex = nearest
                } else {
                    let candidates = unused
                        .filter { liveWindows[$0].windowIndex == record.windowIndex }
                        .filter { indexFallbackAllowed(saved: record, live: liveWindows[$0]) }
                        .sorted { liveWindows[$0].windowTitle < liveWindows[$1].windowTitle }
                    guard let fallback = candidates.first else { continue }
                    liveIndex = fallback
                }
                matches.append(WindowMatch(saved: record, live: liveWindows[liveIndex]))
                usedLive.insert(liveIndex)
            }
        }

        return matches
    }

    private static func isEligible(_ record: WindowRecord, ignored: Set<String>) -> Bool {
        !record.bundleIdentifier.isEmpty && !ignored.contains(record.bundleIdentifier)
    }

    /// A live window with no role information stays eligible. Callers that know the
    /// Accessibility role must pass a standard window; dialogs and sheets are not restored.
    private static func isStandard(_ window: LiveWindow) -> Bool {
        if window.role == nil && window.subrole == nil { return true }
        return WindowCaptureRules.isStandardWindow(role: window.role, subrole: window.subrole)
    }

    /// When titles no longer match, pair by nearest saved frame. Index is used
    /// only when two live windows are equally close, so a reorder cannot swap them.
    private static func nearestLiveIndex(
        to saved: WindowRecord,
        among liveIndexes: [Int],
        liveWindows: [WindowRecord]
    ) -> Int? {
        let scored = liveIndexes.map { index -> (Int, Double) in
            (index, frameDistance(saved.frame, liveWindows[index].frame))
        }
        guard let best = scored.map(\.1).min() else { return nil }
        let closest = scored.filter { abs($0.1 - best) < 0.0001 }
        if closest.count == 1 {
            return closest[0].0
        }
        if liveIndexes.count == 1 {
            return liveIndexes[0]
        }
        return nil
    }

    private static func frameDistance(_ lhs: WMRect, _ rhs: WMRect) -> Double {
        let dx = lhs.x - rhs.x
        let dy = lhs.y - rhs.y
        return dx * dx + dy * dy
    }

    /// Index fallback may update a renamed window. It must not let a leftover
    /// saved record claim a new window whose title and frame are both unrelated.
    private static func indexFallbackAllowed(saved: WindowRecord, live: WindowRecord) -> Bool {
        if titlesAreRelated(saved.windowTitle, live.windowTitle) { return true }
        return framesAreNear(saved.frame, live.frame)
    }

    private static func titlesAreRelated(_ saved: String, _ live: String) -> Bool {
        if saved == live { return true }
        if saved.isEmpty || live.isEmpty { return true }
        if live.hasPrefix(saved) || saved.hasPrefix(live) { return true }
        if live.contains(saved) || saved.contains(live) { return true }
        return false
    }

    private static func framesAreNear(_ saved: WMRect, _ live: WMRect, tolerance: Double = 80) -> Bool {
        abs(saved.x - live.x) <= tolerance
            && abs(saved.y - live.y) <= tolerance
            && abs(saved.width - live.width) <= tolerance
            && abs(saved.height - live.height) <= tolerance
    }
}

public enum RestoreDrive {
    /// The first pass always moves windows that are open now. A later pass
    /// stops when the display setup changed, so a flicker cannot skip that
    /// first move and cannot keep writing after the screens change.
    public static func shouldRunPass(index: Int, displayKeyChanged: Bool) -> Bool {
        if index == 0 { return true }
        return !displayKeyChanged
    }
}

public enum LateWindowRetry {
    public static let interval: TimeInterval = 1
    public static let duration: TimeInterval = 30

    /// Saved windows that were not matched on this pass. An app that already has
    /// other windows still retries the ones that are not open yet. A matched
    /// window, including one that could not be moved, is not returned.
    public static func windowsToRetry(
        saved: [WindowRecord],
        matched: [WindowRecord],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [WindowRecord] {
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        var pool = matched
        var retry: [WindowRecord] = []
        for record in saved {
            guard !record.bundleIdentifier.isEmpty, !ignored.contains(record.bundleIdentifier) else { continue }
            if let index = pool.firstIndex(of: record) {
                pool.remove(at: index)
            } else {
                retry.append(record)
            }
        }
        return retry
    }

    /// Matches only `pending` saved windows while letting `settled` saved windows
    /// keep claiming the live windows they already restored. If an app has no more
    /// live windows than were already settled, nothing is matched for that app, so
    /// an already-restored window cannot be overwritten with a different saved slot
    /// even if its title changed.
    public static func matchPending(
        pending: [WindowRecord],
        settled: [WindowRecord],
        live: [LiveWindow],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [WindowMatch] {
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        let pendingRecords = pending.filter {
            !$0.bundleIdentifier.isEmpty && !ignored.contains($0.bundleIdentifier)
        }
        guard !pendingRecords.isEmpty else { return [] }
        let pendingBundles = Set(pendingRecords.map(\.bundleIdentifier))
        let settledRecords = settled.filter { pendingBundles.contains($0.bundleIdentifier) }
        let eligibleLive = live.filter { window in
            let standard = (window.role == nil && window.subrole == nil)
                || WindowCaptureRules.isStandardWindow(role: window.role, subrole: window.subrole)
            return standard && pendingBundles.contains(window.record.bundleIdentifier)
        }
        var activeBundles = Set<String>()
        for bundle in pendingBundles {
            let liveCount = eligibleLive.filter { $0.record.bundleIdentifier == bundle }.count
            let settledCount = settledRecords.filter { $0.bundleIdentifier == bundle }.count
            if liveCount > settledCount {
                activeBundles.insert(bundle)
            }
        }
        guard !activeBundles.isEmpty else { return [] }
        let activePending = pendingRecords.filter { activeBundles.contains($0.bundleIdentifier) }
        let activeSettled = settledRecords.filter { activeBundles.contains($0.bundleIdentifier) }
        let activeLive = eligibleLive.filter { activeBundles.contains($0.record.bundleIdentifier) }
        let allMatches = WindowMatcher.match(
            saved: activeSettled + activePending,
            live: activeLive,
            ignoredBundleIdentifiers: ignored
        )
        var remainingSettled = activeSettled
        var result: [WindowMatch] = []
        for match in allMatches {
            if let index = remainingSettled.firstIndex(of: match.saved) {
                remainingSettled.remove(at: index)
                continue
            }
            result.append(match)
        }
        return result
    }

    /// Saved apps that do not have a live window yet. Window Minder waits for these
    /// bundle ids to appear. It does not launch the apps, and a missing app is not a failed restore.
    public static func bundlesAwaitingWindows(
        saved: [WindowRecord],
        liveBundleIdentifiers: Set<String>,
        ignoredBundleIdentifiers: Set<String> = []
    ) -> [String] {
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        let bundles = Set(saved.map(\.bundleIdentifier)).subtracting(ignored).subtracting([""])
        return bundles.filter { !liveBundleIdentifiers.contains($0) }.sorted()
    }

    public static func shouldRetry(awaiting: [String], elapsed: TimeInterval) -> Bool {
        !awaiting.isEmpty && elapsed < duration
    }

    /// Missing apps are skipped and retried. A restore fails only when a window was
    /// found and could not be moved, and nothing is left to wait for.
    public static func isFailedRestore(
        restored: Int,
        failed: Int,
        awaitingBundleIdentifiers: [String]
    ) -> Bool {
        awaitingBundleIdentifiers.isEmpty && restored == 0 && failed > 0
    }

    public static func eligibleWindowCount(
        saved: [WindowRecord],
        ignoredBundleIdentifiers: Set<String> = []
    ) -> Int {
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        return saved.filter { record in
            !record.bundleIdentifier.isEmpty && !ignored.contains(record.bundleIdentifier)
        }.count
    }
}
