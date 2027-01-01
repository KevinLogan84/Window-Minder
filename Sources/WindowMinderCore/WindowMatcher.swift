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
        match(saved: saved, live: live, ignoredBundleIdentifiers: ignoredBundleIdentifiers, census: nil)
    }

    /// Pairing for merging a capture into saved records. For an app that has
    /// windows Accessibility cannot see, position decides before list order, so
    /// the record kept for another Space is the window that is really there.
    static func matchForMerge(
        saved: [WindowRecord],
        live: [WindowRecord],
        census: MergeCensus
    ) -> [WindowMatch] {
        match(saved: saved, live: live, ignoredBundleIdentifiers: [], census: census)
    }

    struct MergeCensus {
        var counts: [String: Int]
        var frames: [String: [WMRect]]
    }

    private static func match(
        saved: [WindowRecord],
        live: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        census: MergeCensus?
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
            if let census, census.counts[bundleID, default: 0] > 0 {
                let pairs = mergePairs(
                    savedIndexes: stillUnmatched,
                    liveIndexes: unusedAtFallback,
                    savedWindows: savedWindows,
                    liveWindows: liveWindows,
                    unseenFrames: census.frames[bundleID] ?? [],
                    allLive: liveIndexes.map { liveWindows[$0].frame },
                    fewerLive: liveIndexes.count < savedIndexes.count
                )
                for pair in pairs {
                    matches.append(WindowMatch(saved: savedWindows[pair.saved], live: liveWindows[pair.live]))
                    usedLive.insert(pair.live)
                }
                continue
            }
            // Frames are used only when every unmatched live window is still
            // essentially at a saved frame, as in a reorder. Windows moved far
            // keep index order, and the pairing does not depend on visit order.
            if framesAreStrongEvidence(
                savedIndexes: stillUnmatched,
                liveIndexes: unusedAtFallback,
                savedWindows: savedWindows,
                liveWindows: liveWindows
            ) {
                let paired = pairByNearestFrame(
                    savedIndexes: stillUnmatched,
                    liveIndexes: unusedAtFallback,
                    savedWindows: savedWindows,
                    liveWindows: liveWindows
                )
                for pair in paired {
                    matches.append(WindowMatch(saved: savedWindows[pair.saved], live: liveWindows[pair.live]))
                    usedLive.insert(pair.live)
                }
            }
            let remainingSaved = stillUnmatched.filter { savedIndex in
                !matches.contains { $0.saved == savedWindows[savedIndex] }
            }
            for savedIndex in remainingSaved {
                let record = savedWindows[savedIndex]
                let candidates = liveIndexes
                    .filter { !usedLive.contains($0) && liveWindows[$0].windowIndex == record.windowIndex }
                    .sorted { liveWindows[$0].windowTitle < liveWindows[$1].windowTitle }
                guard let liveIndex = candidates.first else { continue }
                matches.append(WindowMatch(saved: record, live: liveWindows[liveIndex]))
                usedLive.insert(liveIndex)
            }

            // The pairs above are final. One window left on each side, each of whose
            // places in the list went to another window, has a single possible pairing.
            guard savedIndexes.count == liveIndexes.count else { continue }
            let leftoverSaved = remainingSaved.filter { savedIndex in
                !matches.contains { $0.saved == savedWindows[savedIndex] }
            }
            let leftoverLive = liveIndexes.filter { !usedLive.contains($0) }
            guard leftoverSaved.count == 1, leftoverLive.count == 1 else { continue }
            let savedIndex = leftoverSaved[0]
            let liveIndex = leftoverLive[0]
            let savedSlotTaken = liveIndexes.contains {
                usedLive.contains($0) && liveWindows[$0].windowIndex == savedWindows[savedIndex].windowIndex
            }
            let liveSlotTaken = savedIndexes.contains {
                $0 != savedIndex && savedWindows[$0].windowIndex == liveWindows[liveIndex].windowIndex
            }
            if savedSlotTaken, liveSlotTaken {
                matches.append(WindowMatch(saved: savedWindows[savedIndex], live: liveWindows[liveIndex]))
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

    /// Live windows are still essentially where they were saved. A display move
    /// of hundreds of points is not strong enough to override index order.
    private static let strongFrameTolerance: Double = 40

    private static func framesAreStrongEvidence(
        savedIndexes: [Int],
        liveIndexes: [Int],
        savedWindows: [WindowRecord],
        liveWindows: [WindowRecord]
    ) -> Bool {
        guard savedIndexes.count >= 2, liveIndexes.count >= 2 else { return false }
        for liveIndex in liveIndexes {
            let live = liveWindows[liveIndex]
            let nearSaved = savedIndexes.contains { savedIndex in
                framesAreNear(savedWindows[savedIndex].frame, live.frame)
            }
            if !nearSaved { return false }
        }
        for savedIndex in savedIndexes {
            let saved = savedWindows[savedIndex]
            let nearLive = liveIndexes.contains { liveIndex in
                framesAreNear(saved.frame, liveWindows[liveIndex].frame)
            }
            if !nearLive { return false }
        }
        return true
    }

    /// Order: a live window alone at one saved frame; then saved records that sit
    /// where an unseen window is are set aside, one per unseen window; then list
    /// order; then whatever is left, so a live window is never added beside its
    /// own unclaimed record.
    private static func mergePairs(
        savedIndexes: [Int],
        liveIndexes: [Int],
        savedWindows: [WindowRecord],
        liveWindows: [WindowRecord],
        unseenFrames: [WMRect],
        allLive: [WMRect],
        fewerLive: Bool
    ) -> [(saved: Int, live: Int)] {
        var openSaved = savedIndexes
        var openLive = liveIndexes.sorted { liveWindows[$0].windowIndex < liveWindows[$1].windowIndex }
        var pairs: [(saved: Int, live: Int)] = []
        func take(_ saved: Int, _ live: Int) {
            pairs.append((saved, live))
            openSaved.removeAll { $0 == saved }
            openLive.removeAll { $0 == live }
        }
        func near(_ saved: Int, _ live: Int) -> Bool {
            framesAreNear(savedWindows[saved].frame, liveWindows[live].frame)
        }
        if !unseenFrames.isEmpty {
            // Cascaded windows overlap, so an exact spot is claimed before a near one.
            for live in openLive {
                let frame = liveWindows[live].frame
                let exact = openSaved.filter { !LateAppLaunchRestore.userHasPlaced(firstSeen: savedWindows[$0].frame, current: frame) }
                guard exact.count == 1, let saved = exact.first,
                      openLive.filter({ !LateAppLaunchRestore.userHasPlaced(firstSeen: frame, current: liveWindows[$0].frame) }).count == 1,
                      !unseenFrames.contains(where: { !LateAppLaunchRestore.userHasPlaced(firstSeen: $0, current: frame) })
                else { continue }
                take(saved, live)
            }
        }
        if fewerLive || !unseenFrames.isEmpty {
            for live in openLive {
                let candidates = openSaved.filter { near($0, live) }
                guard candidates.count == 1, let saved = candidates.first else { continue }
                guard openLive.filter({ near(saved, $0) }).count == 1 else { continue }
                guard !unseenFrames.contains(where: { framesAreNear(savedWindows[saved].frame, $0) }) else { continue }
                take(saved, live)
            }
        } else if framesAreStrongEvidence(
            savedIndexes: openSaved, liveIndexes: openLive, savedWindows: savedWindows, liveWindows: liveWindows
        ) {
            for pair in pairByNearestFrame(
                savedIndexes: openSaved, liveIndexes: openLive, savedWindows: savedWindows, liveWindows: liveWindows
            ) {
                take(pair.saved, pair.live)
            }
        }
        var reserved: [Int] = []
        var claims: [(saved: Int, unseen: Int, distance: Double)] = []
        // A hidden window under a visible one is often an inactive tab or helper.
        // It may claim only surplus records, or it would duplicate the visible window.
        let overlapping = Set(unseenFrames.indices.filter { offset in
            allLive.contains { framesAreNear($0, unseenFrames[offset]) }
        })
        for saved in openSaved {
            for (offset, frame) in unseenFrames.enumerated() where framesAreNear(savedWindows[saved].frame, frame) {
                let sizeGap = abs(savedWindows[saved].frame.width - frame.width) + abs(savedWindows[saved].frame.height - frame.height)
                claims.append((saved, offset, frameDistance(savedWindows[saved].frame, frame) + sizeGap * sizeGap))
            }
        }
        claims.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.saved != rhs.saved { return lhs.saved < rhs.saved }
            return lhs.unseen < rhs.unseen
        }
        var usedUnseen = Set<Int>()
        let surplus = max(0, openSaved.count - openLive.count)
        for claim in claims where !reserved.contains(claim.saved) && !usedUnseen.contains(claim.unseen) {
            if overlapping.contains(claim.unseen), reserved.count >= surplus { continue }
            reserved.append(claim.saved)
            usedUnseen.insert(claim.unseen)
        }
        openSaved.removeAll { reserved.contains($0) }
        for saved in openSaved {
            if let live = openLive.first(where: { liveWindows[$0].windowIndex == savedWindows[saved].windowIndex }) {
                take(saved, live)
            }
        }
        for (saved, live) in zip(openSaved, openLive) {
            take(saved, live)
        }
        return pairs
    }

    /// True when `frame` is close enough to `other` to be the same window.
    static func isSameSpot(_ frame: WMRect, _ other: WMRect) -> Bool {
        framesAreNear(frame, other)
    }

    /// Assigns nearest frames globally, shortest distance first, so the result
    /// does not depend on the order saved windows are visited.
    private static func pairByNearestFrame(
        savedIndexes: [Int],
        liveIndexes: [Int],
        savedWindows: [WindowRecord],
        liveWindows: [WindowRecord]
    ) -> [(saved: Int, live: Int)] {
        var candidates: [(saved: Int, live: Int, distance: Double)] = []
        for savedIndex in savedIndexes {
            for liveIndex in liveIndexes {
                candidates.append((
                    savedIndex,
                    liveIndex,
                    frameDistance(savedWindows[savedIndex].frame, liveWindows[liveIndex].frame)
                ))
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.saved != rhs.saved { return lhs.saved < rhs.saved }
            return lhs.live < rhs.live
        }
        var usedSaved = Set<Int>()
        var usedLive = Set<Int>()
        var pairs: [(saved: Int, live: Int)] = []
        for candidate in candidates {
            if usedSaved.contains(candidate.saved) || usedLive.contains(candidate.live) { continue }
            usedSaved.insert(candidate.saved)
            usedLive.insert(candidate.live)
            pairs.append((candidate.saved, candidate.live))
        }
        return pairs
    }

    private static func framesAreNear(_ saved: WMRect, _ live: WMRect) -> Bool {
        abs(saved.x - live.x) <= strongFrameTolerance
            && abs(saved.y - live.y) <= strongFrameTolerance
            && abs(saved.width - live.width) <= strongFrameTolerance
            && abs(saved.height - live.height) <= strongFrameTolerance
    }

    private static func frameDistance(_ lhs: WMRect, _ rhs: WMRect) -> Double {
        let dx = lhs.x - rhs.x
        let dy = lhs.y - rhs.y
        return dx * dx + dy * dy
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
