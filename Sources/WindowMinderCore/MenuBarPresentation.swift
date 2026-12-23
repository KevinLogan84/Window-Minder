import Foundation

/// Status-item glyph and VoiceOver label.
///
/// A shortcut that cannot run leaves the menu closed, so the status item itself
/// has to carry the failure. The idle window icon stays for ordinary status
/// lines such as "Ignoring Safari."
public enum MenuBarPresentation {
    public static let idleLabel = "Window Minder"
    public static let idleSymbol = "macwindow"
    public static let busySymbol = "hourglass"
    public static let successSymbol = "checkmark.circle"
    public static let warningSymbol = "exclamationmark.triangle"

    public static func accessibilityLabel(statusMessage: String?) -> String {
        let trimmed = statusMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? idleLabel : trimmed
    }

    public static func symbol(isBusy: Bool, isSuccess: Bool, statusMessage: String?) -> String {
        if isBusy {
            return busySymbol
        }
        if isSuccess {
            return successSymbol
        }
        if showsWarning(statusMessage: statusMessage) {
            return warningSymbol
        }
        return idleSymbol
    }

    public static func showsWarning(statusMessage: String?) -> Bool {
        guard let message = statusMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            return false
        }
        if message == MenuStatusLine.accessibilityNeeded {
            return true
        }
        if message == MenuStatusLine.couldNotStore || message == MenuStatusLine.couldNotRestore {
            return true
        }
        if message == stillStarting {
            return true
        }
        return false
    }

    public static let stillStarting = "Window Minder is still starting."
}
