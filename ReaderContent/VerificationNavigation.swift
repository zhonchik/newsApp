import Foundation

/// Browser checks can create blank child frames before navigating them to HTTPS.
public enum VerificationNavigation {
    public static func allows(_ url: URL?, isMainFrame: Bool) -> Bool {
        guard let url else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        return !isMainFrame && ["about:blank", "about:srcdoc"].contains(url.absoluteString.lowercased())
    }
}

public struct VerificationAttempts {
    public private(set) var challenges = 0
    public init() {}
    /// A successful response resets the consecutive challenge budget.
    public mutating func record(isChallenge: Bool) -> Bool {
        if isChallenge { challenges += 1 } else { challenges = 0 }
        return challenges < 3
    }
}
