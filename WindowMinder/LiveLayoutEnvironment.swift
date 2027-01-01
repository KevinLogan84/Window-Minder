import AppKit
import CoreGraphics
import Foundation
import os

private let layoutLogger = Logger(subsystem: WindowMinderIdentity.bundleIdentifier, category: "layout")

extension AccessibilityClient: LayoutAccessibility {}
extension DisplayCatalog: LayoutDisplays {}

struct LiveWindowWork: LayoutWindowWork {
    func capture(targets: [ScanCandidate], primaryHeight: Double, trace: AXTrace) async -> AXCaptureReport {
        await AXWindowWork.capture(targets: targets, primaryHeight: primaryHeight, trace: trace)
    }

    func restore(
        targets: [ScanCandidate],
        saved: [WindowRecord],
        alreadySettled: [WindowRecord],
        ignoredBundleIdentifiers: Set<String>,
        primaryHeight: Double,
        expectedLiveFrames: [Int: WMRect]?
    ) async -> AXRestoreReport {
        await AXWindowWork.restore(
            targets: targets,
            saved: saved,
            alreadySettled: alreadySettled,
            ignoredBundleIdentifiers: ignoredBundleIdentifiers,
            primaryHeight: primaryHeight,
            expectedLiveFrames: expectedLiveFrames
        )
    }
}

/// Forwards display, wake, unlock, and app launch notifications to the coordinator.
@MainActor
final class LiveLayoutSystem: LayoutSystem {
    private var observers: [NSObjectProtocol] = []
    private static let screenIsUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    var pressedMouseButtons: Int { NSEvent.pressedMouseButtons }

    func observe(_ handler: @escaping @MainActor (LayoutSystemEvent) -> Void) {
        func forward(_ center: NotificationCenter, _ name: Notification.Name, _ event: LayoutSystemEvent) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler(event) }
            })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        forward(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, .screenParametersChanged)
        DisplayReconfigurationMonitor.shared.onReconfigure = { handler(.screenParametersChanged) }
        DisplayReconfigurationMonitor.shared.start()
        forward(workspace, NSWorkspace.didWakeNotification, .wake)
        forward(workspace, NSWorkspace.screensDidWakeNotification, .screensWake)
        forward(DistributedNotificationCenter.default(), Self.screenIsUnlocked, .sessionUnlock)
        observers.append(workspace.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let bundle = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            MainActor.assumeIsolated { handler(.appLaunched(bundle)) }
        })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let bundle = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            MainActor.assumeIsolated { handler(.appActivated(bundle)) }
        })
    }

    /// Only the time since the last input is read, never its content.
    func userInput() -> UserInputState {
        let kinds: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
        let idle = kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min()
        return UserInputState(
            frontmostBundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            secondsSinceInput: idle ?? .infinity,
            secondsSinceDrag: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged)
        )
    }

    func log(_ message: String, isError: Bool) {
        if isError {
            layoutLogger.error("\(message, privacy: .public)")
        } else {
            layoutLogger.notice("\(message, privacy: .public)")
        }
    }
}
