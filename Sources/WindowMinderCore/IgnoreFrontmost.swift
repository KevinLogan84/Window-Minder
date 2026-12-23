import Foundation

public enum IgnoreFrontmostDecision: Equatable, Sendable {
    case ignore(String)
    case noApp
    case cannotIgnoreSelf
}

/// Chooses which app Ignore Frontmost App should add, without AppKit.
public enum IgnoreFrontmost {
    public static let noAppMessage = "There is no frontmost app to ignore."
    public static let cannotIgnoreSelfMessage = "Window Minder cannot ignore itself."

    public static func decide(
        frontmostBundleID: String?,
        recordedExternalBundleID: String?,
        ownBundleIDs: Set<String>
    ) -> IgnoreFrontmostDecision {
        let candidate: String?
        if let frontmost = normalized(frontmostBundleID), !ownBundleIDs.contains(frontmost) {
            candidate = frontmost
        } else {
            candidate = normalized(recordedExternalBundleID)
        }
        guard let candidate else {
            return .noApp
        }
        if ownBundleIDs.contains(candidate) {
            return .cannotIgnoreSelf
        }
        return .ignore(candidate)
    }

    public static func message(for decision: IgnoreFrontmostDecision, appName: String) -> String {
        switch decision {
        case .ignore:
            return "Ignoring \(appName)."
        case .noApp:
            return noAppMessage
        case .cannotIgnoreSelf:
            return cannotIgnoreSelfMessage
        }
    }

    private static func normalized(_ bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
