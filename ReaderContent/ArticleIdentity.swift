import Foundation

public enum ArticleIdentity {
    /// A publisher URL identifies a story independently of subscription instances.
    public static func key(url: String, fallback: String = "") -> String {
        guard var parts = URLComponents(string: url), parts.host != nil else { return fallback }
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        parts.queryItems = parts.queryItems?.filter {
            !$0.name.lowercased().hasPrefix("utm_") && !["fbclid", "gclid"].contains($0.name.lowercased())
        }.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        return parts.string ?? url
    }
    public static func imageKey(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw) else { return raw }
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        parts.percentEncodedPath = MediaURL.imagePath(parts.percentEncodedPath)
        return parts.string ?? raw
    }

    // A feed preview can mirror a publisher photo on a different CDN.
    static func previewKey(_ raw: String) -> String {
        guard let parts = URLComponents(string: imageKey(raw)) else { return raw }
        return parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    }
}
