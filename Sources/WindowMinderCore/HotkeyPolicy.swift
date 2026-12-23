import Foundation

/// Carbon modifier bits. The values match `Carbon.HIToolbox` so this file stays
/// free of Carbon and can be tested on its own.
public enum HotkeyModifierBits {
    public static let command: UInt32 = 0x0100
    public static let shift: UInt32 = 0x0200
    public static let option: UInt32 = 0x0800
    public static let control: UInt32 = 0x1000
    public static let controlOptionCommand: UInt32 = control | option | command
}

/// A global shortcut as Carbon stores it. `modifiers == 0` means no shortcut.
public struct HotkeyCombo: Equatable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public static let cleared = HotkeyCombo(keyCode: 0, modifiers: 0)

    /// Control-Option-Command-S
    public static let storeDefault = HotkeyCombo(
        keyCode: 0x01,
        modifiers: HotkeyModifierBits.controlOptionCommand
    )

    /// Control-Option-Command-R
    public static let restoreDefault = HotkeyCombo(
        keyCode: 0x0F,
        modifiers: HotkeyModifierBits.controlOptionCommand
    )

    public var isCleared: Bool {
        modifiers == 0
    }
}

public enum HotkeyRecorderDecision: Equatable, Sendable {
    case cancel
    case clear
    case reject(String)
    case accept(HotkeyCombo)
}

/// Which shortcut a Settings change is for.
public enum HotkeySlot: Equatable, Sendable {
    case store
    case restore
}

/// Rules for recording, saving, and keeping global shortcuts.
public enum HotkeyPolicy {
    public static let deleteKeyCode: UInt32 = 0x33
    public static let escapeKeyCode: UInt32 = 0x35

    public static let needsModifier = "Add Control, Option, or Command."
    public static let shiftOnly = "Shift alone is not enough. Add Control, Option, or Command."
    public static let reservedShortcut = "That combination is a standard app shortcut. Choose another one."
    public static let duplicateShortcut = "Store Windows and Restore Windows need different shortcuts."
    public static let clearedDisplay = "None"
    public static let recorderHint =
        "Activate, then press a combination that includes Control, Option, or Command. Delete clears the shortcut. Escape cancels."

    public static func recorderDecision(keyCode: UInt32, modifiers: UInt32) -> HotkeyRecorderDecision {
        if keyCode == escapeKeyCode {
            return .cancel
        }
        if keyCode == deleteKeyCode, modifiers == 0 {
            return .clear
        }
        let combo = HotkeyCombo(keyCode: keyCode, modifiers: modifiers)
        if let reason = rejectionReason(forNewShortcut: combo) {
            return .reject(reason)
        }
        return .accept(combo)
    }

    /// Why a newly recorded shortcut is refused. A cleared shortcut is not a new recording.
    public static func rejectionReason(forNewShortcut combo: HotkeyCombo) -> String? {
        if combo.isCleared {
            return needsModifier
        }
        if !hasRequiredModifier(combo.modifiers) {
            if combo.modifiers & HotkeyModifierBits.shift != 0 {
                return shiftOnly
            }
            return needsModifier
        }
        if isReservedAppShortcut(combo) {
            return reservedShortcut
        }
        return nil
    }

    /// Control, Option, or Command. Shift may accompany them.
    public static func hasRequiredModifier(_ modifiers: UInt32) -> Bool {
        let required = HotkeyModifierBits.control | HotkeyModifierBits.option | HotkeyModifierBits.command
        return modifiers & required != 0
    }

    /// Command, or Command-Shift, with no Control or Option, on a key apps already use.
    public static func isReservedAppShortcut(_ combo: HotkeyCombo) -> Bool {
        let command = HotkeyModifierBits.command
        let shift = HotkeyModifierBits.shift
        let extra = combo.modifiers & ~(command | shift)
        guard combo.modifiers & command != 0, extra == 0 else { return false }
        return reservedCommandKeys.contains(combo.keyCode)
    }

    public static func conflicts(_ lhs: HotkeyCombo, _ rhs: HotkeyCombo) -> Bool {
        !lhs.isCleared && !rhs.isCleared && lhs == rhs
    }

    /// A saved shortcut the recorder would now refuse. It stays in place until
    /// the user records a replacement.
    public static func isUnsafeSavedShortcut(_ combo: HotkeyCombo) -> Bool {
        !combo.isCleared && rejectionReason(forNewShortcut: combo) != nil
    }

    public static func unsafeSavedMessage(store: HotkeyCombo, restore: HotkeyCombo) -> String? {
        let storeUnsafe = isUnsafeSavedShortcut(store)
        let restoreUnsafe = isUnsafeSavedShortcut(restore)
        switch (storeUnsafe, restoreUnsafe) {
        case (false, false):
            return nil
        case (true, false):
            return unsafeSavedMessage(for: "Store Windows")
        case (false, true):
            return unsafeSavedMessage(for: "Restore Windows")
        case (true, true):
            return "The saved Store Windows and Restore Windows shortcuts can run while you type or use other apps. Record new shortcuts that include Control, Option, or Command, and that are not standard app shortcuts such as Command-S. The saved shortcuts stay in place until you change them."
        }
    }

    /// Why a proposed change is refused before Carbon is asked to register it.
    /// An unchanged saved shortcut is left alone, including an unsafe one.
    public static func rejectionReason(
        changing slot: HotkeySlot,
        to proposed: HotkeyCombo,
        currentStore: HotkeyCombo,
        currentRestore: HotkeyCombo
    ) -> String? {
        let current = slot == .store ? currentStore : currentRestore
        let other = slot == .store ? currentRestore : currentStore
        if proposed == current {
            return nil
        }
        if !proposed.isCleared, let reason = rejectionReason(forNewShortcut: proposed) {
            return reason
        }
        if conflicts(proposed, other) {
            return duplicateShortcut
        }
        return nil
    }

    public static func settingsMessage(registrationError: String?, store: HotkeyCombo, restore: HotkeyCombo) -> String? {
        let unsafe = unsafeSavedMessage(store: store, restore: restore)
        switch (registrationError, unsafe) {
        case (nil, nil):
            return nil
        case (let error?, nil):
            return error
        case (nil, let warning?):
            return warning
        case (let error?, let warning?):
            return error + " " + warning
        }
    }

    private static func unsafeSavedMessage(for action: String) -> String {
        "The saved \(action) shortcut can run while you type or use other apps. Record a new shortcut that includes Control, Option, or Command, and that is not a standard app shortcut such as Command-S. The saved shortcut stays in place until you change it."
    }

    /// ANSI key codes for shortcuts macOS apps use with Command or Command-Shift.
    private static let reservedCommandKeys: Set<UInt32> = [
        0x00, // A Select All
        0x01, // S Save
        0x03, // F Find
        0x04, // H Hide
        0x06, // Z Undo
        0x07, // X Cut
        0x08, // C Copy
        0x09, // V Paste
        0x0C, // Q Quit
        0x0D, // W Close
        0x0F, // R Reload
        0x11, // T New Tab
        0x1F, // O Open
        0x23, // P Print
        0x2B, // , Settings
        0x2D, // N New
        0x2E, // M Minimize
        0x30, // Tab App switcher
        0x31, // Space Spotlight
    ]
}

/// Result of trying to install a new shortcut pair.
public struct HotkeyCommitResult: Equatable, Sendable {
    public var store: HotkeyCombo
    public var restore: HotkeyCombo
    public var registrationError: String?
    public var didRevert: Bool

    public init(store: HotkeyCombo, restore: HotkeyCombo, registrationError: String?, didRevert: Bool) {
        self.store = store
        self.restore = restore
        self.registrationError = registrationError
        self.didRevert = didRevert
    }
}

/// Keeps the last working shortcuts until the new pair actually registers.
public enum HotkeyRegistration {
    /// `register` returns an error string when Carbon rejects the pair, or nil on success.
    /// A failed proposal registers the previous pair again.
    public static func commit(
        previousStore: HotkeyCombo,
        previousRestore: HotkeyCombo,
        proposedStore: HotkeyCombo,
        proposedRestore: HotkeyCombo,
        register: (HotkeyCombo, HotkeyCombo) -> String?
    ) -> HotkeyCommitResult {
        if proposedStore != previousStore,
           let reason = HotkeyPolicy.rejectionReason(
            changing: .store,
            to: proposedStore,
            currentStore: previousStore,
            currentRestore: previousRestore
           ) {
            return HotkeyCommitResult(
                store: previousStore,
                restore: previousRestore,
                registrationError: reason,
                didRevert: true
            )
        }
        if proposedRestore != previousRestore,
           let reason = HotkeyPolicy.rejectionReason(
            changing: .restore,
            to: proposedRestore,
            currentStore: previousStore,
            currentRestore: previousRestore
           ) {
            return HotkeyCommitResult(
                store: previousStore,
                restore: previousRestore,
                registrationError: reason,
                didRevert: true
            )
        }
        if let error = register(proposedStore, proposedRestore) {
            let restored = register(previousStore, previousRestore)
            return HotkeyCommitResult(
                store: previousStore,
                restore: previousRestore,
                registrationError: restored ?? error,
                didRevert: true
            )
        }
        return HotkeyCommitResult(
            store: proposedStore,
            restore: proposedRestore,
            registrationError: nil,
            didRevert: false
        )
    }
}
