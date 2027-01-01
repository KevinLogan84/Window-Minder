import ApplicationServices
import CoreGraphics
import Foundation
import os

private final class AXResultBox<T> {
    var values: [T?]
    init(count: Int) { values = [T?](repeating: nil, count: count) }
}

private let windowLogger = Logger(subsystem: WindowMinderIdentity.bundleIdentifier, category: "windows")
private let windowSignposter = OSSignposter(subsystem: WindowMinderIdentity.bundleIdentifier, category: "windows")

/// Accessibility reads and writes. Each app element is used on one task.
/// Callers keep AppKit and menu updates on the main actor.
///
/// Accessibility only returns windows on the current Space, and a window that
/// belongs to an app that is not running is skipped. Window Minder does not
/// launch apps or switch Spaces to find the rest.
enum AXWindowWork {
    static func capture(
        targets: [ScanCandidate],
        primaryHeight: Double,
        trace: AXTrace
    ) async -> AXCaptureReport {
        // Accessibility calls block. Keep them off the cooperative thread pool
        // so a stalled app cannot starve the deadline timer or UI tasks.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let report = captureOffMain(
                    targets: targets,
                    primaryHeight: primaryHeight,
                    trace: trace
                )
                continuation.resume(returning: report)
            }
        }
    }

    private static func captureOffMain(
        targets: [ScanCandidate],
        primaryHeight: Double,
        trace: AXTrace
    ) -> AXCaptureReport {
        let started = Date()
        let interval = trace == .store
            ? windowSignposter.beginInterval("Store Windows")
            : windowSignposter.beginInterval("Snapshot Windows")
        defer {
            if trace == .store {
                windowSignposter.endInterval("Store Windows", interval)
            } else {
                windowSignposter.endInterval("Snapshot Windows", interval)
            }
        }
        let timeout = Float(WindowScanPlan.timeout(interactive: trace == .store))
        setSystemWideTimeoutSync(timeout)
        let results = mapAppsSync(targets) { target in
            captureApp(target, primaryHeight: primaryHeight, timeout: timeout)
        }
        let windows = WindowBundleIndex.reindexing(
            results.flatMap(\.windows).sorted { lhs, rhs in
                if lhs.bundleIdentifier != rhs.bundleIdentifier {
                    return lhs.bundleIdentifier < rhs.bundleIdentifier
                }
                if lhs.windowIndex != rhs.windowIndex {
                    return lhs.windowIndex < rhs.windowIndex
                }
                return lhs.windowTitle < rhs.windowTitle
            }
        )
        let scannedBundles = Set(targets.map(\.bundleIdentifier))
        var answeredBundles = Set<String>()
        var timedOutBundles = Set<String>()
        for result in results {
            if result.timedOut {
                timedOutBundles.insert(result.bundleIdentifier)
            } else {
                answeredBundles.insert(result.bundleIdentifier)
            }
        }
        timedOutBundles.subtract(answeredBundles)
        let timedOut = timedOutBundles.count
        let elapsed = elapsedMilliseconds(since: started)
        let scanned = scannedBundles.count
        let stored = windows.count
        if trace == .store {
            windowLogger.info(
                "Store elapsedMs=\(elapsed, privacy: .public) appsScanned=\(scanned, privacy: .public) appsTimedOut=\(timedOut, privacy: .public) windowsStored=\(stored, privacy: .public)"
            )
        } else {
            windowLogger.debug(
                "Snapshot elapsedMs=\(elapsed, privacy: .public) appsScanned=\(scanned, privacy: .public) appsTimedOut=\(timedOut, privacy: .public) windowsStored=\(stored, privacy: .public)"
            )
        }
        let running = Set(targets.map(\.bundleIdentifier))
        let capturedByBundle = Dictionary(grouping: windows, by: \.bundleIdentifier)
        var unseen: [String: Int] = [:]
        var unseenFrames: [String: [WMRect]] = [:]
        let serverFrames = serverDocumentWindowFrames(targets: targets, primaryHeight: primaryHeight)
        for bundle in running {
            let frames = serverFrames[bundle, default: []]
            let captured = capturedByBundle[bundle, default: []]
            let count = ServerWindowCensus.unseenCount(serverCount: frames.count, captured: captured)
            unseen[bundle] = count
            if count > 0 {
                unseenFrames[bundle] = ServerWindowCensus.unseenFrames(server: frames, captured: captured)
            }
        }
        return AXCaptureReport(
            windows: windows,
            appsScanned: scanned,
            appsTimedOut: timedOut,
            timedOutBundleIdentifiers: timedOutBundles,
            runningBundleIdentifiers: running,
            unseenWindowCountByBundle: unseen,
            elapsedMilliseconds: elapsed,
            unseenFramesByBundle: unseenFrames
        )
    }

    static func restore(
        targets: [ScanCandidate],
        saved: [WindowRecord],
        alreadySettled: [WindowRecord] = [],
        ignoredBundleIdentifiers: Set<String>,
        primaryHeight: Double,
        expectedLiveFrames: [Int: WMRect]? = nil
    ) async -> AXRestoreReport {
        // Accessibility calls block. Keep them off the main thread so a trust
        // probe or the menu cannot sit behind them, and so a stuck call cannot
        // freeze the hourglass timer.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let report = restoreOffMain(
                    targets: targets,
                    saved: saved,
                    alreadySettled: alreadySettled,
                    ignoredBundleIdentifiers: ignoredBundleIdentifiers,
                    primaryHeight: primaryHeight,
                    expectedLiveFrames: expectedLiveFrames
                )
                continuation.resume(returning: report)
            }
        }
    }

    private static func restoreOffMain(
        targets: [ScanCandidate],
        saved: [WindowRecord],
        alreadySettled: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        primaryHeight: Double,
        expectedLiveFrames: [Int: WMRect]?
    ) -> AXRestoreReport {
        let started = Date()
        let interval = windowSignposter.beginInterval("Restore Windows")
        defer { windowSignposter.endInterval("Restore Windows", interval) }
        let timeout = Float(WindowScanPlan.interactiveTimeoutSeconds)
        let ignored = ignoredBundleIdentifiers.union([WindowMinderIdentity.bundleIdentifier])
        let wantedBundles = Set(
            saved.map(\.bundleIdentifier).filter { !$0.isEmpty && !ignored.contains($0) }
        )
        let relevantTargets = targets.filter { wantedBundles.contains($0.bundleIdentifier) }
        if !relevantTargets.isEmpty {
            setSystemWideTimeoutSync(timeout)
        }
        let grouped = Dictionary(grouping: relevantTargets, by: \.bundleIdentifier)
        let bundles = grouped.keys.sorted()
        let results = mapBundlesSync(bundles) { bundle in
            restoreBundle(
                grouped[bundle] ?? [],
                saved: saved,
                alreadySettled: alreadySettled,
                ignoredBundleIdentifiers: ignored,
                primaryHeight: primaryHeight,
                timeout: timeout,
                expectedLiveFrames: expectedLiveFrames
            )
        }
        let scanned = Set(relevantTargets.map(\.bundleIdentifier))
        let notRunning = saved.filter { record in
            !record.bundleIdentifier.isEmpty
                && !ignored.contains(record.bundleIdentifier)
                && !scanned.contains(record.bundleIdentifier)
        }.count
        let summary = RestoreSummary(
            restored: results.reduce(0) { $0 + $1.restored },
            skipped: results.reduce(0) { $0 + $1.skipped } + notRunning,
            failed: results.reduce(0) { $0 + $1.failed },
            unresponsiveAppCount: results.reduce(0) { $0 + ($1.timedOut ? 1 : 0) }
        )
        let elapsed = elapsedMilliseconds(since: started)
        let bundlesWithLiveWindows = results.filter(\.sawWindows).map(\.bundleIdentifier).sorted()
        let matchedSaved = results.flatMap(\.matchedSaved)
        let failedSaved = results.flatMap(\.failedSaved)
        windowLogger.notice(
            "Restore elapsedMs=\(elapsed, privacy: .public) appsScanned=\(scanned.count, privacy: .public) appsTimedOut=\(summary.unresponsiveAppCount, privacy: .public) restored=\(summary.restored, privacy: .public) skipped=\(summary.skipped, privacy: .public) failed=\(summary.failed, privacy: .public) matched=\(matchedSaved.count, privacy: .public)"
        )
        return AXRestoreReport(
            summary: summary,
            elapsedMilliseconds: elapsed,
            bundlesWithLiveWindows: bundlesWithLiveWindows,
            matchedSaved: matchedSaved,
            failedSaved: failedSaved,
            changedSaved: results.flatMap(\.changedSaved)
        )
    }

    private struct AppCapture: Sendable {
        var bundleIdentifier: String
        var windows: [WindowRecord]
        var timedOut: Bool
    }

    private struct AppRestore: Sendable {
        var bundleIdentifier: String
        var restored: Int
        var skipped: Int
        var failed: Int
        var timedOut: Bool
        var sawWindows: Bool
        var matchedSaved: [WindowRecord]
        var failedSaved: [WindowRecord]
        var changedSaved: [WindowRecord] = []
    }

    private static func captureApp(_ target: ScanCandidate, primaryHeight: Double, timeout: Float) -> AppCapture {
        let app = AXUIElementCreateApplication(target.processIdentifier)
        setTimeout(app, timeout)
        switch copyWindows(of: app) {
        case .timedOut:
            windowLogger.error(
                "Accessibility timed out bundle=\(target.bundleIdentifier, privacy: .public) pid=\(target.processIdentifier, privacy: .public)"
            )
            return AppCapture(bundleIdentifier: target.bundleIdentifier, windows: [], timedOut: true)
        case .windows(let elements):
            let attributes = elements.map { copyWindowAttributes($0, timeout: timeout) }
            let classified = WindowCaptureRules.classify(attributes)
            var windows: [WindowRecord] = []
            for item in classified where item.includeInStore {
                guard let index = item.windowIndex, let frame = item.attributes.frame else { continue }
                let cocoa = CoordinateConverter.cocoaFrame(fromAccessibility: frame, primaryHeight: primaryHeight)
                windows.append(
                    WindowRecord(
                        bundleIdentifier: target.bundleIdentifier,
                        windowTitle: item.attributes.title,
                        windowIndex: index,
                        frame: cocoa,
                        minimized: item.attributes.minimized
                    )
                )
            }
            return AppCapture(bundleIdentifier: target.bundleIdentifier, windows: windows, timedOut: false)
        }
    }

    private static func restoreBundle(
        _ targets: [ScanCandidate],
        saved: [WindowRecord],
        alreadySettled: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        primaryHeight: Double,
        timeout: Float,
        expectedLiveFrames: [Int: WMRect]?
    ) -> AppRestore {
        let bundleIdentifier = targets.first?.bundleIdentifier ?? ""
        let savedForApp = saved.filter { $0.bundleIdentifier == bundleIdentifier }
        guard !savedForApp.isEmpty, !targets.isEmpty else {
            return AppRestore(
                bundleIdentifier: bundleIdentifier,
                restored: 0,
                skipped: 0,
                failed: 0,
                timedOut: false,
                sawWindows: false,
                matchedSaved: [],
                failedSaved: []
            )
        }
        let settledForApp = alreadySettled.filter { $0.bundleIdentifier == bundleIdentifier }
        var live: [(window: LiveWindow, element: AXUIElement, fullscreen: Bool)] = []
        var timedOutProcesses = 0
        var answeredProcesses = 0
        var apps: [AXUIElement] = []
        for target in targets {
            let app = AXUIElementCreateApplication(target.processIdentifier)
            setTimeout(app, timeout)
            apps.append(app)
            switch copyWindows(of: app) {
            case .timedOut:
                timedOutProcesses += 1
                windowLogger.error(
                    "Accessibility timed out bundle=\(target.bundleIdentifier, privacy: .public) pid=\(target.processIdentifier, privacy: .public)"
                )
            case .windows(let elements):
                answeredProcesses += 1
                let attributes = elements.map { copyWindowAttributes($0, timeout: timeout) }
                let classified = WindowCaptureRules.classify(attributes)
                for (offset, item) in classified.enumerated() where item.includeInRestore {
                    guard item.windowIndex != nil, offset < elements.count else { continue }
                    let frame = item.attributes.frame ?? WMRect(x: 0, y: 0, width: 0, height: 0)
                    let cocoa = CoordinateConverter.cocoaFrame(fromAccessibility: frame, primaryHeight: primaryHeight)
                    let record = WindowRecord(
                        bundleIdentifier: target.bundleIdentifier,
                        windowTitle: item.attributes.title,
                        windowIndex: live.count,
                        frame: cocoa,
                        minimized: item.attributes.minimized
                    )
                    let window = LiveWindow(
                        record: record,
                        processIdentifier: target.processIdentifier,
                        role: item.attributes.role,
                        subrole: item.attributes.subrole
                    )
                    live.append((window: window, element: elements[offset], fullscreen: item.attributes.fullscreen))
                }
            }
        }
        if answeredProcesses == 0, timedOutProcesses > 0 {
            let skipped = savedForApp.filter { !ignoredBundleIdentifiers.contains($0.bundleIdentifier) }.count
            return AppRestore(
                bundleIdentifier: bundleIdentifier,
                restored: 0,
                skipped: skipped,
                failed: 0,
                timedOut: true,
                sawWindows: false,
                matchedSaved: [],
                failedSaved: []
            )
        }
        let matches: [WindowMatch]
        var changedSaved: [WindowRecord] = []
        if let expectedLiveFrames {
            matches = LateAppLaunchRestore.guardedMatches(
                saved: savedForApp,
                live: live.map(\.window.record),
                expected: expectedLiveFrames,
                ignoredBundleIdentifiers: ignoredBundleIdentifiers
            )
            changedSaved = savedForApp.filter { record in !matches.contains { $0.saved == record } }
        } else if settledForApp.isEmpty {
            matches = WindowMatcher.match(
                saved: savedForApp,
                live: live.map(\.window),
                ignoredBundleIdentifiers: ignoredBundleIdentifiers
            )
        } else {
            matches = LateWindowRetry.matchPending(
                pending: savedForApp,
                settled: settledForApp,
                live: live.map(\.window),
                ignoredBundleIdentifiers: ignoredBundleIdentifiers
            )
        }
        // With AXEnhancedUserInterface on (VoiceOver, some window tools, Chromium and
        // Electron apps), the app animates moves and answers with stale frames, so the
        // window lands short of its target. Turn it off only while moving windows.
        var enhancedApps: [AXUIElement] = []
        if !matches.isEmpty {
            for app in apps where boolAttribute("AXEnhancedUserInterface", of: app) == true {
                _ = setBoolean(false, attribute: "AXEnhancedUserInterface", on: app)
                enhancedApps.append(app)
            }
        }
        defer {
            for app in enhancedApps {
                _ = setBoolean(true, attribute: "AXEnhancedUserInterface", on: app)
            }
        }
        var pool = live
        var restored = 0
        var failed = 0
        var skipped = 0
        // Only windows that landed are done. One that could not be moved, or that
        // ended up somewhere else, stays pending so the next pass tries it again.
        var settled: [WindowRecord] = []
        var failedSaved: [WindowRecord] = []
        for match in matches {
            guard let found = pool.firstIndex(where: { candidate in
                candidate.window.record.bundleIdentifier == match.live.bundleIdentifier
                    && candidate.window.record.windowIndex == match.live.windowIndex
                    && candidate.window.record.windowTitle == match.live.windowTitle
                    && candidate.window.record.minimized == match.live.minimized
            }) else {
                failed += 1
                failedSaved.append(match.saved)
                continue
            }
            let liveWindow = pool.remove(at: found)
            let action = RestoreFramePlan.action(
                savedMinimized: match.saved.minimized,
                liveMinimized: match.live.minimized,
                liveFullscreen: liveWindow.fullscreen
            )
            switch action {
            case .skipMinimized:
                skipped += 1
                settled.append(match.saved)
            case .move(let exitFullscreen, let unminimize):
                let landing = apply(
                    frame: match.saved.frame,
                    to: liveWindow.element,
                    primaryHeight: primaryHeight,
                    exitFullscreen: exitFullscreen,
                    unminimize: unminimize
                )
                switch landing {
                case .exact, .positionOnly:
                    restored += 1
                    settled.append(match.saved)
                case .missed:
                    failed += 1
                    failedSaved.append(match.saved)
                    windowLogger.error(
                        "Could not move \(match.live.bundleIdentifier, privacy: .public) window \(match.live.windowIndex, privacy: .public)"
                    )
                }
            }
        }
        let eligible = savedForApp.filter { !ignoredBundleIdentifiers.contains($0.bundleIdentifier) }.count
        let notPresent = max(eligible - matches.count, 0)
        if notPresent > 0 {
            windowLogger.info(
                "Skipped \(notPresent, privacy: .public) windows not present yet bundle=\(bundleIdentifier, privacy: .public)"
            )
        }
        skipped += notPresent
        return AppRestore(
            bundleIdentifier: bundleIdentifier,
            restored: restored,
            skipped: skipped,
            failed: failed,
            timedOut: timedOutProcesses > 0 && answeredProcesses == 0,
            sawWindows: !live.isEmpty,
            matchedSaved: settled,
            failedSaved: failedSaved,
            changedSaved: changedSaved
        )
    }

    /// Writes the frame, reads it back, and writes again while it is off.
    private static func apply(
        frame: WMRect,
        to element: AXUIElement,
        primaryHeight: Double,
        exitFullscreen: Bool,
        unminimize: Bool
    ) -> RestoreFramePlan.Landing {
        if exitFullscreen, setBoolean(false, attribute: "AXFullScreen", on: element) {
            waitUntilFalse(
                attribute: "AXFullScreen",
                on: element,
                pollInterval: RestoreFramePlan.fullscreenExitPollInterval,
                timeout: RestoreFramePlan.fullscreenExitTimeout
            )
        }
        if unminimize {
            guard setBoolean(false, attribute: "AXMinimized", on: element) else {
                return .missed
            }
            waitUntilFalse(
                attribute: "AXMinimized",
                on: element,
                pollInterval: RestoreFramePlan.unminimizePollInterval,
                timeout: RestoreFramePlan.unminimizeTimeout
            )
        }
        let axFrame = CoordinateConverter.accessibilityFrame(fromCocoa: frame, primaryHeight: primaryHeight)
        var landing = RestoreFramePlan.Landing.missed
        for _ in 0...RestoreFramePlan.maxCorrectionPasses {
            for step in RestoreFramePlan.writeOrder {
                switch step {
                case .position:
                    _ = setPoint(CGPoint(x: axFrame.x, y: axFrame.y), on: element)
                case .size:
                    _ = setSize(CGSize(width: axFrame.width, height: axFrame.height), on: element)
                }
            }
            landing = RestoreFramePlan.landing(target: axFrame, actual: readFrame(of: element))
            if landing == .exact { break }
        }
        return landing
    }

    /// Runs on a worker thread off main while a fullscreen Space switch or
    /// unminimize animation settles, stopping as soon as the flag clears.
    private static func waitUntilFalse(
        attribute: String,
        on element: AXUIElement,
        pollInterval: TimeInterval,
        timeout: TimeInterval
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while boolAttribute(attribute, of: element) == true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(pollInterval, remaining))
        }
    }

    private static func readFrame(of element: AXUIElement) -> WMRect? {
        let values = copyMultiple(element, names: ["AXPosition", "AXSize"])
        guard let position = pointValue(values[0]), let size = sizeValue(values[1]) else { return nil }
        return WMRect(
            x: Double(position.x),
            y: Double(position.y),
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    private static func boolAttribute(_ name: String, of element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else {
            return nil
        }
        return boolValue(value)
    }

    private static func mapAppsSync<T>(
        _ targets: [ScanCandidate],
        _ body: @escaping (ScanCandidate) -> T
    ) -> [T] {
        mapSync(targets, body)
    }

    private static func mapBundlesSync<T>(
        _ bundles: [String],
        _ body: @escaping (String) -> T
    ) -> [T] {
        mapSync(bundles, body)
    }

    private static func mapSync<Item, T>(
        _ items: [Item],
        _ body: @escaping (Item) -> T
    ) -> [T] {
        guard !items.isEmpty else { return [] }
        let queue = DispatchQueue(label: "com.kevinlogan.WindowMinder.ax", attributes: .concurrent)
        let group = DispatchGroup()
        let lock = NSLock()
        let slots = DispatchSemaphore(value: WindowScanPlan.maxConcurrentApps)
        let results = AXResultBox<T>(count: items.count)
        for (index, item) in items.enumerated() {
            slots.wait()
            group.enter()
            queue.async {
                let value = body(item)
                lock.lock()
                results.values[index] = value
                lock.unlock()
                slots.signal()
                group.leave()
            }
        }
        group.wait()
        return results.values.compactMap { $0 }
    }

    private static func setSystemWideTimeoutSync(_ timeout: Float) {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
    }

    private static func setTimeout(_ element: AXUIElement, _ timeout: Float) {
        AXUIElementSetMessagingTimeout(element, timeout)
    }

    private enum WindowList {
        case timedOut
        case windows([AXUIElement])
    }

    private static func copyWindows(of app: AXUIElement) -> WindowList {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if error == .cannotComplete {
            return .timedOut
        }
        guard error == .success, let value else {
            windowLogger.error(
                "AX windows copy failed error=\(error.rawValue, privacy: .public)"
            )
            return .windows([])
        }
        return .windows(elements(from: value))
    }

    private static func elements(from value: CFTypeRef) -> [AXUIElement] {
        if let elements = value as? [AXUIElement] {
            return elements
        }
        guard CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let array = value as! CFArray
        return (0..<CFArrayGetCount(array)).compactMap { index in
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
            return Unmanaged<AXUIElement>.fromOpaque(pointer).takeUnretainedValue()
        }
    }

    private static let attributeNames = [
        "AXRole",
        "AXSubrole",
        "AXTitle",
        "AXPosition",
        "AXSize",
        "AXMinimized",
        "AXFullScreen",
    ]

    private static func copyWindowAttributes(_ element: AXUIElement, timeout: Float) -> ScannedWindowAttributes {
        setTimeout(element, timeout)
        let values = copyMultiple(element, names: attributeNames)
        let role = stringValue(values[0])
        let subrole = stringValue(values[1])
        let title = stringValue(values[2]) ?? ""
        let position = pointValue(values[3])
        let size = sizeValue(values[4])
        let frame: WMRect?
        if let position, let size {
            frame = WMRect(
                x: Double(position.x),
                y: Double(position.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        } else {
            frame = nil
        }
        return ScannedWindowAttributes(
            role: role,
            subrole: subrole,
            title: title,
            frame: frame,
            minimized: boolValue(values[5]),
            fullscreen: boolValue(values[6])
        )
    }

    private static func copyMultiple(_ element: AXUIElement, names: [String]) -> [CFTypeRef?] {
        let list = names as CFArray
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            list,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        if error == .cannotComplete {
            return Array(repeating: nil, count: names.count)
        }
        guard let values else { return Array(repeating: nil, count: names.count) }
        return (0..<names.count).map { value(at: $0, in: values) }
    }

    private static func value(at index: Int, in array: CFArray) -> CFTypeRef? {
        guard index < CFArrayGetCount(array) else { return nil }
        guard let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
        let value = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
        if CFGetTypeID(value) == CFNullGetTypeID() { return nil }
        if CFGetTypeID(value) == AXValueGetTypeID() {
            let ax = value as! AXValue
            if AXValueGetType(ax) == .axError { return nil }
        }
        return value
    }

    private static func stringValue(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let string = value as? String { return string }
        guard CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as! CFString as String
    }

    private static func boolValue(_ value: CFTypeRef?) -> Bool {
        guard let value else { return false }
        if let bool = value as? Bool { return bool }
        guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return CFBooleanGetValue(value as! CFBoolean)
    }

    private static func pointValue(_ value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private static func sizeValue(_ value: CFTypeRef?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    private static func setPoint(_ point: CGPoint, on element: AXUIElement) -> Bool {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    private static func setSize(_ size: CGSize, on element: AXUIElement) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    private static func setBoolean(_ bool: Bool, attribute: String, on element: AXUIElement) -> Bool {
        let value: CFBoolean = bool ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
    }

    private static func elapsedMilliseconds(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1_000).rounded())
    }

    /// Counts and bounds only. Window titles are not read.
    private static func serverDocumentWindowFrames(targets: [ScanCandidate], primaryHeight: Double) -> [String: [WMRect]] {
        var pidToBundle: [Int: String] = [:]
        for target in targets {
            pidToBundle[Int(target.processIdentifier)] = target.bundleIdentifier
        }
        guard let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var frames: [String: [WMRect]] = [:]
        for window in info {
            let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.intValue ?? 0
            guard let bundle = pidToBundle[pid] else { continue }
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            let bounds = window[kCGWindowBounds as String] as? [String: Any]
            let width = (bounds?["Width"] as? NSNumber)?.doubleValue ?? 0
            let height = (bounds?["Height"] as? NSNumber)?.doubleValue ?? 0
            guard ServerWindowCensus.isPlausibleDocumentWindow(width: width, height: height, layer: layer) else { continue }
            let x = (bounds?["X"] as? NSNumber)?.doubleValue ?? 0
            let y = (bounds?["Y"] as? NSNumber)?.doubleValue ?? 0
            let frame = CoordinateConverter.cocoaFrame(
                fromAccessibility: WMRect(x: x, y: y, width: width, height: height),
                primaryHeight: primaryHeight
            )
            frames[bundle, default: []].append(frame)
        }
        return frames
    }
}
