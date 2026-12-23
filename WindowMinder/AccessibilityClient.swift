import AppKit
import ApplicationServices
import CoreGraphics
import os

private let trustLogger = Logger(subsystem: WindowMinderIdentity.bundleIdentifier, category: "accessibility")

enum AccessibilityClientError: LocalizedError {
    case notTrusted

    var errorDescription: String? {
        "Accessibility access is not granted."
    }
}

/// Inputs for a live Accessibility trust probe. Built on the main thread.
struct AccessibilityProbeInput: Sendable {
    var processTrusted: Bool
    var pids: [pid_t]
    var frontmostPID: pid_t?
}

/// Result of the live window copies. Produced off the main thread.
struct AccessibilityProbeResult: Sendable {
    var probeError: Int32
    var onscreenAppsWithWindows: Int
    var axWindowCount: Int
    var axReadFailed: Bool
}

/// Trust prompts and the list of apps worth scanning. Window reads run in `AXWindowWork`.
@MainActor
final class AccessibilityClient {
    /// Last combined decision. Layout reads use this so they do not call
    /// `AXIsProcessTrusted` again and pick up a stale cache.
    private var trusted = false
    /// Store and restore are inside an Accessibility call. A live trust probe
    /// must not run at the same time: the two calls can stall each other and
    /// leave the hourglass up.
    private var windowWorkDepth = 0

    func beginWindowWork() {
        windowWorkDepth += 1
    }

    func endWindowWork() {
        windowWorkDepth = max(0, windowWorkDepth - 1)
    }

    var isPerformingWindowWork: Bool {
        windowWorkDepth > 0
    }

    /// Shows the system prompt once. The returned bool is not the source of truth:
    /// `AXIsProcessTrusted` can stay cached for the life of the process.
    @discardableResult
    func promptForTrust() -> Bool {
        let options = [trustedPromptKey(kAXTrustedCheckOptionPrompt): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Cached `AXIsProcessTrusted` plus a live window read.
    /// Apps that already have on-screen windows must return those windows.
    /// An empty or failed read is not trusted, even when the cache says true.
    func currentTrust(source: AccessibilityTrustCheckSource) -> Bool {
        let input = makeProbeInput()
        let probe = Self.executeProbe(input)
        return applyProbe(source: source, input: input, probe: probe)
    }

    /// Snapshot of the process flag and the apps worth probing. Gathered on the
    /// main thread so the Accessibility copies can run elsewhere.
    func makeProbeInput() -> AccessibilityProbeInput {
        AccessibilityProbeInput(
            processTrusted: AXIsProcessTrusted(),
            pids: onscreenRegularAppPIDs(),
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
    }

    /// Live Accessibility copies. Safe to call off the main thread.
    nonisolated static func executeProbe(_ input: AccessibilityProbeInput) -> AccessibilityProbeResult {
        let pids = input.pids
        guard !pids.isEmpty else {
            return AccessibilityProbeResult(
                probeError: liveProbeError(frontmostPID: input.frontmostPID),
                onscreenAppsWithWindows: 0,
                axWindowCount: 0,
                axReadFailed: false
            )
        }
        var windows = 0
        var sawEmpty = false
        var hardError: Int32?
        for pid in pids.prefix(6) {
            let application = AXUIElementCreateApplication(pid)
            let (error, count) = copyWindowCount(application)
            if error == AccessibilityAPIErrorCode.apiDisabled {
                trustLogger.error(
                    "AX windows probe apiDisabled pid=\(pid, privacy: .public)"
                )
                return AccessibilityProbeResult(
                    probeError: error,
                    onscreenAppsWithWindows: pids.count,
                    axWindowCount: 0,
                    axReadFailed: true
                )
            }
            if error == AccessibilityAPIErrorCode.success || error == AccessibilityAPIErrorCode.noValue {
                if count > 0 {
                    windows += count
                    break
                }
                sawEmpty = true
                continue
            }
            if error == AccessibilityAPIErrorCode.cannotComplete {
                trustLogger.error(
                    "AX windows probe timed out pid=\(pid, privacy: .public) error=\(error, privacy: .public)"
                )
                continue
            }
            trustLogger.error(
                "AX windows probe failed pid=\(pid, privacy: .public) error=\(error, privacy: .public)"
            )
            hardError = error
        }
        let probeError: Int32
        if windows > 0 {
            probeError = AccessibilityAPIErrorCode.success
        } else if let hardError {
            probeError = hardError
        } else if sawEmpty {
            probeError = AccessibilityAPIErrorCode.success
        } else {
            probeError = AccessibilityAPIErrorCode.cannotComplete
        }
        return AccessibilityProbeResult(
            probeError: probeError,
            onscreenAppsWithWindows: pids.count,
            axWindowCount: windows,
            axReadFailed: hardError != nil && windows == 0
        )
    }

    func applyProbe(
        source: AccessibilityTrustCheckSource,
        input: AccessibilityProbeInput,
        probe: AccessibilityProbeResult
    ) -> Bool {
        let line = AccessibilityTrustDecision.logLine(
            source: source,
            processTrusted: input.processTrusted,
            probeError: probe.probeError
        )
        trustLogger.info("\(line, privacy: .public)")
        let effective = AccessibilityTrustDecision.isEffective(
            processTrusted: input.processTrusted,
            probeError: probe.probeError,
            onscreenAppsWithWindows: probe.onscreenAppsWithWindows,
            axWindowCount: probe.axWindowCount,
            axReadFailed: probe.axReadFailed
        )
        let readFailed = probe.axReadFailed ? "true" : "false"
        let effectiveText = effective ? "true" : "false"
        trustLogger.info(
            "Window probe source=\(source.rawValue, privacy: .public) onscreenApps=\(probe.onscreenAppsWithWindows, privacy: .public) axWindows=\(probe.axWindowCount, privacy: .public) axReadFailed=\(readFailed, privacy: .public) effective=\(effectiveText, privacy: .public)"
        )
        trusted = effective
        return trusted
    }

    var isTrusted: Bool {
        trusted
    }


    /// Regular apps, other than Window Minder, that own an on-screen layer-0 window.
    /// The frontmost app is first so a working grant returns on the first read.
    private func onscreenRegularAppPIDs() -> [pid_t] {
        guard let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var owners = Set<pid_t>()
        for window in info {
            let layer = integer(window[kCGWindowLayer as String]) ?? 0
            guard layer == 0 else { continue }
            guard let pid = integer(window[kCGWindowOwnerPID as String]), pid > 0 else { continue }
            if let bounds = window[kCGWindowBounds as String] as? [String: Any] {
                let width = cgFloat(bounds["Width"]) ?? 0
                let height = cgFloat(bounds["Height"]) ?? 0
                if width < 2 || height < 2 { continue }
            }
            owners.insert(pid_t(pid))
        }
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular
                && !app.isTerminated
                && owners.contains(app.processIdentifier)
                && !isOwnApp(app)
        }
        var ordered: [pid_t] = []
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           apps.contains(where: { $0.processIdentifier == front }) {
            ordered.append(front)
        }
        for app in apps where app.processIdentifier != ordered.first {
            ordered.append(app.processIdentifier)
        }
        return ordered
    }

    private func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let number = value as? Int { return number }
        return nil
    }

    private func cgFloat(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let number = value as? Double { return number }
        return nil
    }

    private func isOwnApp(_ app: NSRunningApplication) -> Bool {
        if app.processIdentifier == NSRunningApplication.current.processIdentifier {
            return true
        }
        let bundle = app.bundleIdentifier ?? ""
        return bundle == WindowMinderIdentity.bundleIdentifier || bundle == Bundle.main.bundleIdentifier
    }

    nonisolated private static func copyWindowCount(_ element: AXUIElement) -> (error: Int32, count: Int) {
        AXUIElementSetMessagingTimeout(element, Float(AccessibilityTrustPolling.probeTimeout))
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value)
        guard error == .success, let value else {
            return (error.rawValue, 0)
        }
        if let elements = value as? [AXUIElement] {
            return (error.rawValue, elements.count)
        }
        guard CFGetTypeID(value) == CFArrayGetTypeID() else {
            return (error.rawValue, 0)
        }
        return (error.rawValue, CFArrayGetCount(value as! CFArray))
    }

    /// System-wide focused application, then the frontmost app's windows if that
    /// copy is API-disabled. API-disabled fails immediately; the timeout only
    /// bounds a trusted-but-unresponsive call.
    nonisolated private static func liveProbeError(frontmostPID: pid_t?) -> Int32 {
        // These kAX constants are String in Swift. Cast both to CFString the same way.
        var errors = [copyAttributeError(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString)]
        if errors[0] == AccessibilityAPIErrorCode.apiDisabled,
           let frontmostPID, frontmostPID > 0 {
            errors.append(copyAttributeError(AXUIElementCreateApplication(frontmostPID), kAXWindowsAttribute as CFString))
        }
        return AccessibilityTrustDecision.preferredProbeError(errors)
    }

    nonisolated private static func copyAttributeError(_ element: AXUIElement, _ name: CFString) -> Int32 {
        AXUIElementSetMessagingTimeout(element, Float(AccessibilityTrustPolling.probeTimeout))
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name, &value)
        _ = value
        return error.rawValue
    }

    func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func scanTargets(ignoredBundleIdentifiers: Set<String>) -> [ScanCandidate] {
        WindowScanFilter.appsToScan(
            runningScanCandidates(),
            ignoredBundleIdentifiers: ignoredBundleIdentifiers
        )
    }

    func restoreTargets(
        for saved: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>
    ) -> [ScanCandidate] {
        WindowScanFilter.appsToRestore(
            runningScanCandidates(),
            saved: saved,
            ignoredBundleIdentifiers: ignoredBundleIdentifiers
        )
    }

    private func runningScanCandidates() -> [ScanCandidate] {
        NSWorkspace.shared.runningApplications.map { app in
            ScanCandidate(
                processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier ?? "",
                isHidden: app.isHidden,
                isTerminated: app.isTerminated,
                activationPolicy: Self.kind(app.activationPolicy)
            )
        }
    }

    private static func kind(_ policy: NSApplication.ActivationPolicy) -> AppActivationKind {
        switch policy {
        case .regular:
            return .regular
        case .accessory:
            return .accessory
        case .prohibited:
            return .prohibited
        @unknown default:
            return .unknown
        }
    }

    /// The prompt option is `Unmanaged<CFString>` in some SDKs and `CFString` in others.
    private func trustedPromptKey(_ value: CFString) -> String {
        value as String
    }

    private func trustedPromptKey(_ value: Unmanaged<CFString>) -> String {
        value.takeUnretainedValue() as String
    }
}
