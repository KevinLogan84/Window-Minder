import XCTest
#if canImport(WindowMinderCore)
@testable import WindowMinderCore
#endif

final class HotkeyPolicyTests: XCTestCase {
    func testDefaultsStayControlOptionCommandSAndR() {
        XCTAssertEqual(HotkeyCombo.storeDefault.keyCode, 0x01)
        XCTAssertEqual(HotkeyCombo.restoreDefault.keyCode, 0x0F)
        XCTAssertEqual(HotkeyCombo.storeDefault.modifiers, HotkeyModifierBits.controlOptionCommand)
        XCTAssertEqual(HotkeyCombo.restoreDefault.modifiers, HotkeyModifierBits.controlOptionCommand)
        XCTAssertNil(HotkeyPolicy.rejectionReason(forNewShortcut: .storeDefault))
        XCTAssertNil(HotkeyPolicy.rejectionReason(forNewShortcut: .restoreDefault))
        XCTAssertFalse(HotkeyPolicy.isUnsafeSavedShortcut(.storeDefault))
        XCTAssertFalse(HotkeyPolicy.isUnsafeSavedShortcut(.restoreDefault))
    }

    func testShiftOnlyAndBareKeysAreRejected() {
        let shiftS = HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.shift)
        XCTAssertEqual(HotkeyPolicy.rejectionReason(forNewShortcut: shiftS), HotkeyPolicy.shiftOnly)
        XCTAssertEqual(
            HotkeyPolicy.recorderDecision(keyCode: 0x01, modifiers: HotkeyModifierBits.shift),
            .reject(HotkeyPolicy.shiftOnly)
        )

        let bareS = HotkeyCombo(keyCode: 0x01, modifiers: 0)
        XCTAssertTrue(bareS.isCleared)
        XCTAssertEqual(HotkeyPolicy.rejectionReason(forNewShortcut: bareS), HotkeyPolicy.needsModifier)
        XCTAssertEqual(
            HotkeyPolicy.recorderDecision(keyCode: 0x01, modifiers: 0),
            .reject(HotkeyPolicy.needsModifier)
        )
    }

    func testCommandSAndOtherStandardAppShortcutsAreRejected() {
        let command = HotkeyModifierBits.command
        let commandShift = HotkeyModifierBits.command | HotkeyModifierBits.shift
        for key: UInt32 in [0x01, 0x0C, 0x0D, 0x08, 0x09, 0x00, 0x06] {
            let commandOnly = HotkeyCombo(keyCode: key, modifiers: command)
            let withShift = HotkeyCombo(keyCode: key, modifiers: commandShift)
            XCTAssertEqual(HotkeyPolicy.rejectionReason(forNewShortcut: commandOnly), HotkeyPolicy.reservedShortcut)
            XCTAssertEqual(HotkeyPolicy.rejectionReason(forNewShortcut: withShift), HotkeyPolicy.reservedShortcut)
        }
    }

    func testControlOptionOrCommandShortcutsAreAccepted() {
        let samples = [
            HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.control),
            HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.option),
            HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.control | HotkeyModifierBits.shift),
            HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.command | HotkeyModifierBits.option),
            HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.command | HotkeyModifierBits.control),
            HotkeyCombo.storeDefault,
        ]
        for combo in samples {
            XCTAssertNil(HotkeyPolicy.rejectionReason(forNewShortcut: combo), "\(combo)")
            XCTAssertEqual(
                HotkeyPolicy.recorderDecision(keyCode: combo.keyCode, modifiers: combo.modifiers),
                .accept(combo)
            )
        }
    }

    func testDeleteClearsAndEscapeCancels() {
        XCTAssertEqual(
            HotkeyPolicy.recorderDecision(keyCode: HotkeyPolicy.deleteKeyCode, modifiers: 0),
            .clear
        )
        XCTAssertEqual(
            HotkeyPolicy.recorderDecision(keyCode: HotkeyPolicy.escapeKeyCode, modifiers: 0),
            .cancel
        )
        let controlDelete = HotkeyCombo(
            keyCode: HotkeyPolicy.deleteKeyCode,
            modifiers: HotkeyModifierBits.control
        )
        XCTAssertEqual(
            HotkeyPolicy.recorderDecision(
                keyCode: HotkeyPolicy.deleteKeyCode,
                modifiers: HotkeyModifierBits.control
            ),
            .accept(controlDelete)
        )
        XCTAssertTrue(HotkeyCombo.cleared.isCleared)
        XCTAssertEqual(HotkeyPolicy.clearedDisplay, "None")
    }

    func testStoreAndRestoreCannotShareAShortcut() {
        XCTAssertTrue(HotkeyPolicy.conflicts(.storeDefault, .storeDefault))
        XCTAssertFalse(HotkeyPolicy.conflicts(.storeDefault, .restoreDefault))
        XCTAssertFalse(HotkeyPolicy.conflicts(.cleared, .cleared))
        XCTAssertEqual(
            HotkeyPolicy.rejectionReason(
                changing: .restore,
                to: .storeDefault,
                currentStore: .storeDefault,
                currentRestore: .restoreDefault
            ),
            HotkeyPolicy.duplicateShortcut
        )
        XCTAssertNil(
            HotkeyPolicy.rejectionReason(
                changing: .store,
                to: .storeDefault,
                currentStore: .storeDefault,
                currentRestore: .restoreDefault
            )
        )
    }

    func testUnsafeSavedShortcutIsReportedAndLeftUnchanged() {
        let shiftS = HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.shift)
        let commandS = HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.command)
        XCTAssertTrue(HotkeyPolicy.isUnsafeSavedShortcut(shiftS))
        XCTAssertTrue(HotkeyPolicy.isUnsafeSavedShortcut(commandS))
        XCTAssertNil(
            HotkeyPolicy.rejectionReason(
                changing: .store,
                to: shiftS,
                currentStore: shiftS,
                currentRestore: .restoreDefault
            )
        )
        let storeWarning = HotkeyPolicy.unsafeSavedMessage(store: shiftS, restore: .restoreDefault)
        XCTAssertNotNil(storeWarning)
        XCTAssertTrue(storeWarning?.contains("Store Windows") == true)
        XCTAssertTrue(storeWarning?.contains("stays in place") == true)
        XCTAssertNil(HotkeyPolicy.unsafeSavedMessage(store: .storeDefault, restore: .restoreDefault))
        XCTAssertNil(HotkeyPolicy.unsafeSavedMessage(store: .cleared, restore: .cleared))

        let both = HotkeyPolicy.unsafeSavedMessage(store: commandS, restore: shiftS)
        XCTAssertTrue(both?.contains("Store Windows and Restore Windows") == true)
    }

    func testFailedRegistrationRestoresThePreviousPair() {
        var registered: [(HotkeyCombo, HotkeyCombo)] = []
        let result = HotkeyRegistration.commit(
            previousStore: .storeDefault,
            previousRestore: .restoreDefault,
            proposedStore: HotkeyCombo(keyCode: 0x02, modifiers: HotkeyModifierBits.controlOptionCommand),
            proposedRestore: .restoreDefault
        ) { store, restore in
            registered.append((store, restore))
            if store.keyCode == 0x02 {
                return "Could not register the Store Windows shortcut (OSStatus -9878)."
            }
            return nil
        }
        XCTAssertTrue(result.didRevert)
        XCTAssertEqual(result.store, .storeDefault)
        XCTAssertEqual(result.restore, .restoreDefault)
        XCTAssertEqual(result.registrationError, "Could not register the Store Windows shortcut (OSStatus -9878).")
        XCTAssertEqual(registered.count, 2)
        XCTAssertEqual(registered[0].0.keyCode, 0x02)
        XCTAssertEqual(registered[1].0, .storeDefault)
        XCTAssertEqual(registered[1].1, .restoreDefault)
    }

    func testSuccessfulRegistrationKeepsTheNewPair() {
        let next = HotkeyCombo(keyCode: 0x02, modifiers: HotkeyModifierBits.controlOptionCommand)
        let result = HotkeyRegistration.commit(
            previousStore: .storeDefault,
            previousRestore: .restoreDefault,
            proposedStore: next,
            proposedRestore: .restoreDefault
        ) { _, _ in nil }
        XCTAssertFalse(result.didRevert)
        XCTAssertEqual(result.store, next)
        XCTAssertNil(result.registrationError)
    }

    func testDuplicateProposalDoesNotRegister() {
        var calls = 0
        let result = HotkeyRegistration.commit(
            previousStore: .storeDefault,
            previousRestore: .restoreDefault,
            proposedStore: .storeDefault,
            proposedRestore: .storeDefault
        ) { _, _ in
            calls += 1
            return nil
        }
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(result.didRevert)
        XCTAssertEqual(result.restore, .restoreDefault)
        XCTAssertEqual(result.registrationError, HotkeyPolicy.duplicateShortcut)
    }

    func testUnsafeProposalDoesNotRegister() {
        var calls = 0
        let shiftS = HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.shift)
        let result = HotkeyRegistration.commit(
            previousStore: .storeDefault,
            previousRestore: .restoreDefault,
            proposedStore: shiftS,
            proposedRestore: .restoreDefault
        ) { _, _ in
            calls += 1
            return nil
        }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(result.store, .storeDefault)
        XCTAssertEqual(result.registrationError, HotkeyPolicy.shiftOnly)
    }

    func testClearingAShortcutIsAllowed() {
        let result = HotkeyRegistration.commit(
            previousStore: .storeDefault,
            previousRestore: .restoreDefault,
            proposedStore: .cleared,
            proposedRestore: .restoreDefault
        ) { store, restore in
            XCTAssertTrue(store.isCleared)
            XCTAssertEqual(restore, .restoreDefault)
            return nil
        }
        XCTAssertFalse(result.didRevert)
        XCTAssertTrue(result.store.isCleared)
    }

    func testSavedUnsafeShortcutStillRegistersOnLaunch() {
        let commandS = HotkeyCombo(keyCode: 0x01, modifiers: HotkeyModifierBits.command)
        var registered: HotkeyCombo?
        let result = HotkeyRegistration.commit(
            previousStore: commandS,
            previousRestore: .restoreDefault,
            proposedStore: commandS,
            proposedRestore: .restoreDefault
        ) { store, _ in
            registered = store
            return nil
        }
        XCTAssertFalse(result.didRevert)
        XCTAssertEqual(registered, commandS)
        XCTAssertNotNil(HotkeyPolicy.settingsMessage(registrationError: nil, store: commandS, restore: .restoreDefault))
    }
}
