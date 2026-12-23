import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class SettingsWindowPlannerTests: XCTestCase {
    func testMenuAndWindowShareTheSettingsName() {
        XCTAssertEqual(SettingsWindowPlanner.windowTitle, "Settings")
        XCTAssertEqual(SettingsWindowPlanner.menuTitle, "Settings\u{2026}")
        XCTAssertTrue(SettingsWindowPlanner.menuTitle.hasPrefix(SettingsWindowPlanner.windowTitle))
        XCTAssertEqual(SettingsWindowPlanner.settingsTitles, Set(["Settings", "Preferences"]))
    }

    func testNoWindowOpensSettings() {
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: []), .openNew)
        XCTAssertEqual(
            SettingsWindowPlanner.presentation(for: [candidate(title: "Documents", isVisible: true)]),
            .openNew
        )
    }

    func testVisibleOrMinimizedSettingsWindowIsOrderedFront() {
        for identifier in SettingsWindowPlanner.settingsIdentifiers {
            let visible = candidate(identifier: identifier, title: "", isVisible: true)
            XCTAssertEqual(SettingsWindowPlanner.presentation(for: [visible]), .orderFront)
        }

        let titled = candidate(title: "Settings", isVisible: true)
        let padded = candidate(title: "  Settings  ", isVisible: true)
        let legacy = candidate(title: "Preferences", isVisible: true)
        let minimized = candidate(identifier: "com_apple_SwiftUI_Settings_window", title: "Settings", isMiniaturized: true)
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [titled]), .orderFront)
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [padded]), .orderFront)
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [legacy]), .orderFront)
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [minimized]), .orderFront)
        XCTAssertEqual(
            SettingsWindowPlanner.presentation(for: [
                candidate(title: "Documents", isVisible: true),
                titled,
            ]),
            .orderFront
        )
    }

    func testClosedSettingsWindowOpensAgain() {
        let closed = candidate(
            identifier: "com_apple_SwiftUI_Settings_window",
            title: "Settings",
            isVisible: false,
            isMiniaturized: false
        )
        XCTAssertTrue(SettingsWindowPlanner.isSettingsWindow(closed))
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [closed]), .openNew)
        XCTAssertEqual(
            SettingsWindowPlanner.presentation(for: [
                closed,
                candidate(title: "Preferences", isVisible: false),
            ]),
            .openNew
        )
        XCTAssertNil(SettingsWindowPlanner.indexOfWindowToOrderFront(in: [closed]))
        XCTAssertNil(
            SettingsWindowPlanner.indexOfWindowToOrderFront(in: [
                closed,
                candidate(title: "Preferences", isVisible: false),
            ])
        )
    }

    func testOrderFrontPicksAVisibleOrMinimizedSettingsWindow() {
        let closed = candidate(
            identifier: "com_apple_SwiftUI_Settings_window",
            title: "Settings",
            isVisible: false
        )
        let visible = candidate(title: "Settings", isVisible: true)
        let minimized = candidate(
            identifier: "com.apple.SwiftUI.Settings",
            title: "Settings",
            isMiniaturized: true
        )
        let host = candidate(title: "Settings", isVisible: true, isActionHost: true)
        XCTAssertEqual(SettingsWindowPlanner.indexOfWindowToOrderFront(in: [closed, visible]), 1)
        XCTAssertEqual(SettingsWindowPlanner.indexOfWindowToOrderFront(in: [closed, minimized]), 1)
        XCTAssertEqual(SettingsWindowPlanner.indexOfWindowToOrderFront(in: [host, visible]), 1)
        XCTAssertNil(SettingsWindowPlanner.indexOfWindowToOrderFront(in: [host, closed]))
        XCTAssertNil(SettingsWindowPlanner.indexOfWindowToOrderFront(in: []))
    }

    func testActionHostIsNeverTheSettingsWindow() {
        let host = candidate(
            identifier: "com.apple.SwiftUI.Settings",
            title: "Settings",
            isVisible: true,
            isActionHost: true
        )
        XCTAssertFalse(SettingsWindowPlanner.isSettingsWindow(host))
        XCTAssertEqual(SettingsWindowPlanner.presentation(for: [host]), .openNew)
        XCTAssertEqual(
            SettingsWindowPlanner.presentation(for: [
                host,
                candidate(title: "Settings", isVisible: true),
            ]),
            .orderFront
        )
    }

    /// On Linux the package compiles `WindowMinder/*.swift` into this module.
    /// The presenter entry point stays on the main actor, so this only names the type.
    func testSettingsPresenterIsTypecheckedOnLinux() {
        #if os(Linux)
        XCTAssertNotNil(SettingsWindowPresenter.self as Any.Type)
        #endif
    }

    private func candidate(
        identifier: String? = nil,
        title: String,
        isVisible: Bool = false,
        isMiniaturized: Bool = false,
        isActionHost: Bool = false
    ) -> SettingsWindowCandidate {
        SettingsWindowCandidate(
            identifier: identifier,
            title: title,
            isVisible: isVisible,
            isMiniaturized: isMiniaturized,
            isActionHost: isActionHost
        )
    }
}
