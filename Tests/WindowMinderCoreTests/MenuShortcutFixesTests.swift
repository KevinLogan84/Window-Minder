import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class MenuShortcutFixesTests: XCTestCase {
    func testIdleStatusItemUsesTheFailureTextAndAWarningGlyph() {
        XCTAssertEqual(MenuBarPresentation.accessibilityLabel(statusMessage: nil), "Window Minder")
        XCTAssertEqual(
            MenuBarPresentation.accessibilityLabel(statusMessage: MenuStatusLine.accessibilityNeeded),
            MenuStatusLine.accessibilityNeeded
        )
        XCTAssertEqual(
            MenuBarPresentation.accessibilityLabel(statusMessage: MenuBarPresentation.stillStarting),
            MenuBarPresentation.stillStarting
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(isBusy: false, isSuccess: false, statusMessage: nil),
            MenuBarPresentation.idleSymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(
                isBusy: false,
                isSuccess: false,
                statusMessage: MenuStatusLine.accessibilityNeeded
            ),
            MenuBarPresentation.warningSymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(
                isBusy: false,
                isSuccess: false,
                statusMessage: MenuBarPresentation.stillStarting
            ),
            MenuBarPresentation.warningSymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(isBusy: true, isSuccess: false, statusMessage: MenuStatusLine.storing),
            MenuBarPresentation.busySymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(isBusy: false, isSuccess: true, statusMessage: "Stored 1 window from 1 app"),
            MenuBarPresentation.successSymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.symbol(isBusy: false, isSuccess: false, statusMessage: "Ignoring Safari."),
            MenuBarPresentation.idleSymbol
        )
        XCTAssertEqual(
            MenuBarPresentation.accessibilityLabel(statusMessage: "Ignoring Safari."),
            "Ignoring Safari."
        )
    }

    func testLoginMessageClearsWhenApprovalIsNoLongerRequired() {
        let approval = LoginItemPresentation.message(for: .requiresApproval)
        XCTAssertEqual(
            LoginItemPresentation.messageAfterRefresh(previous: approval, state: .requiresApproval),
            approval
        )
        XCTAssertNil(LoginItemPresentation.messageAfterRefresh(previous: approval, state: .enabled))
        XCTAssertNil(LoginItemPresentation.messageAfterRefresh(previous: approval, state: .notRegistered))
        XCTAssertNil(LoginItemPresentation.messageAfterRefresh(previous: approval, state: .notFound))

        let failure = LoginItemPresentation.registrationFailureMessage(
            errorDescription: "Operation not permitted.",
            bundlePath: "/Applications/Window Minder.app",
            homeDirectory: "/Users/kevin"
        )
        XCTAssertEqual(
            LoginItemPresentation.messageAfterRefresh(previous: failure, state: .notRegistered),
            failure
        )
        XCTAssertNil(LoginItemPresentation.messageAfterRefresh(previous: failure, state: .enabled))
        XCTAssertEqual(
            LoginItemPresentation.messageAfterRefresh(previous: failure, state: .requiresApproval),
            approval
        )
    }

    func testIgnoreFrontmostReportsWhyItFailed() {
        let own: Set<String> = ["com.kevinlogan.WindowMinder"]
        XCTAssertEqual(
            IgnoreFrontmost.decide(
                frontmostBundleID: nil,
                recordedExternalBundleID: nil,
                ownBundleIDs: own
            ),
            .noApp
        )
        XCTAssertEqual(
            IgnoreFrontmost.decide(
                frontmostBundleID: "com.kevinlogan.WindowMinder",
                recordedExternalBundleID: nil,
                ownBundleIDs: own
            ),
            .noApp
        )
        XCTAssertEqual(
            IgnoreFrontmost.decide(
                frontmostBundleID: "com.kevinlogan.WindowMinder",
                recordedExternalBundleID: "com.kevinlogan.WindowMinder",
                ownBundleIDs: own
            ),
            .cannotIgnoreSelf
        )
        XCTAssertEqual(
            IgnoreFrontmost.decide(
                frontmostBundleID: "com.kevinlogan.WindowMinder",
                recordedExternalBundleID: "com.apple.Safari",
                ownBundleIDs: own
            ),
            .ignore("com.apple.Safari")
        )
        XCTAssertEqual(
            IgnoreFrontmost.decide(
                frontmostBundleID: "com.apple.Safari",
                recordedExternalBundleID: nil,
                ownBundleIDs: own
            ),
            .ignore("com.apple.Safari")
        )
        XCTAssertEqual(IgnoreFrontmost.message(for: .noApp, appName: ""), IgnoreFrontmost.noAppMessage)
        XCTAssertEqual(
            IgnoreFrontmost.message(for: .cannotIgnoreSelf, appName: "Window Minder"),
            IgnoreFrontmost.cannotIgnoreSelfMessage
        )
        XCTAssertEqual(
            IgnoreFrontmost.message(for: .ignore("com.apple.Safari"), appName: "Safari"),
            "Ignoring Safari."
        )
    }

    func testIdleAccessibilityProbesLeaveTheMainThread() {
        XCTAssertTrue(AccessibilityTrustPolling.runsProbeOffMainThread(.poll))
        XCTAssertTrue(AccessibilityTrustPolling.runsProbeOffMainThread(.menuOpen))
        XCTAssertTrue(AccessibilityTrustPolling.runsProbeOffMainThread(.activation))
        XCTAssertTrue(AccessibilityTrustPolling.runsProbeOffMainThread(.notification))
        XCTAssertFalse(AccessibilityTrustPolling.runsProbeOffMainThread(.launch))
        XCTAssertTrue(AccessibilityTrustPolling.runsProbeOffMainThread(.frontmost))
        XCTAssertFalse(AccessibilityTrustPolling.runsProbeOffMainThread(.action))
        XCTAssertTrue(AccessibilityTrustPolling.shouldStartProbe(inFlight: false))
        XCTAssertFalse(AccessibilityTrustPolling.shouldStartProbe(inFlight: true))
        XCTAssertEqual(AccessibilityTrustPolling.probeTimeout, 0.25)
        XCTAssertTrue(AccessibilityTrustPolling.shouldPoll(isTrusted: false))
    }
}
