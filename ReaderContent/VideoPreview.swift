import Foundation
import SwiftSoup

public enum TelegramContent {
    /// User-selected heuristic: both a pin mention and a link to another saved story.
    public static func isPinNotification(text: String, html: String, url: String,
                                         isKnownArticle: (String) -> Bool) -> Bool {
        guard text.range(of: #"\bpinned\b"#, options: [.regularExpression, .caseInsensitive]) != nil,
              let document = try? SwiftSoup.parse(html, url),
              let links = try? document.select("a[href]") else { return false }
        let ownKey = ArticleIdentity.key(url: url)
        return links.contains { link in
            guard let target = try? link.absUrl("href"), let parsed = URL(string: target),
                  ["https", "http"].contains(parsed.scheme?.lowercased() ?? "") else { return false }
            let key = ArticleIdentity.key(url: target)
            return !key.isEmpty && key != ownKey && isKnownArticle(key)
        }
    }

    /// Telegram may include desktop/mobile copies. Keep one complete body,
    /// without deleting intentional repetitions inside the message itself.
    public static func message(in post: Element) throws -> (text: String, html: String) {
        let body = try post.select(".tgme_widget_message_text").array().first { element in
            !element.hasClass("js-message_reply_text") &&
                !element.parents().contains { $0.hasClass("tgme_widget_message_reply") }
        }
        return (try body?.text() ?? "", try forwardedAttribution(in: post) + (body?.html() ?? "") + replyContent(in: post))
    }

    private static func replyContent(in post: Element) throws -> String {
        guard let reply = try post.select(".tgme_widget_message_reply").first() else { return "" }
        let author = try reply.select(".tgme_widget_message_author_name").text()
        let label = author.isEmpty ? "Original message" : "Original message from " + author
        let paragraph = Element(try Tag.valueOf("p"), "")
        if let url = URL(string: try reply.absUrl("href")),
           ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            let link = Element(try Tag.valueOf("a"), "")
            try link.attr("href", url.absoluteString).text(label)
            try paragraph.appendChild(link)
        } else {
            try paragraph.text(label)
        }
        let quote = Element(try Tag.valueOf("blockquote"), "")
        if let text = try reply.select(".tgme_widget_message_text").first() {
            try quote.html(text.html())
        }
        return try paragraph.outerHtml() + quote.outerHtml()
    }

    /// Forwarding metadata belongs to the post, not its text or generated title.
    private static func forwardedAttribution(in post: Element) throws -> String {
        let header = try post.select(".tgme_widget_message_forwarded_from").first()
        let sourceName = try post.select(".tgme_widget_message_forwarded_from_name").first()
        guard let attribution = header ?? sourceName else { return "" }
        let text = try attribution.text().trimmingCharacters(in: .whitespacesAndNewlines)
        let label = header == nil && !text.isEmpty ? "Forwarded from " + text : text
        guard !label.isEmpty else { return "" }
        let paragraph = Element(try Tag.valueOf("p"), "")
        let source = attribution.tagName() == "a" ? attribution : try attribution.select("a[href]").first()
        if let source,
           let url = URL(string: try source.absUrl("href")),
           ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            let link = Element(try Tag.valueOf("a"), "")
            try link.attr("href", url.absoluteString).text(label)
            try paragraph.appendChild(link)
        } else {
            try paragraph.text(label)
        }
        return try paragraph.outerHtml()
    }
}

public enum VideoPreview {
    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
    }
    public static func youtubeID(_ raw: String) -> String? {
        guard let url = URL(string: raw), ["https", "http"].contains(url.scheme ?? "") else { return nil }
        let host = url.host?.lowercased() ?? ""
        let parts = url.path.split(separator: "/").map(String.init)
        var id: String?
        if host == "youtu.be" { id = parts.first }
        else if ["youtube.com", "www.youtube.com", "m.youtube.com", "youtube-nocookie.com", "www.youtube-nocookie.com"].contains(host) {
            if parts.first == "watch" { id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value }
            else if parts.count > 1, ["embed", "shorts", "live"].contains(parts[0]) { id = parts[1] }
        }
        guard let id, id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        return id
    }
    public static func youtube(in html: String, baseURL: String) throws -> String {
        let doc = try SwiftSoup.parse(html, baseURL)
        var seen = Set<String>(), cards = ""
        for element in try doc.select("a[href], iframe[src]") {
            let attribute = element.tagName() == "a" ? "href" : "src"
            guard let id = youtubeID(try element.absUrl(attribute)), seen.insert(id).inserted else { continue }
            cards += "<figure><iframe src=\"https://www.youtube-nocookie.com/embed/\(id)?playsinline=1\" title=\"YouTube video\" loading=\"lazy\" referrerpolicy=\"strict-origin-when-cross-origin\" allow=\"encrypted-media; fullscreen; picture-in-picture\" allowfullscreen></iframe></figure>"
        }
        return cards
    }
    /// Video links are represented by the generated player. Keep descriptive prose.
    public static func removeYouTubeLinks(in document: Document) throws {
        for link in try document.select("a[href]").array() {
            guard youtubeID(try link.absUrl("href")) != nil else { continue }
            let label = try link.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if youtubeID(label) != nil || ["youtube", "open on youtube", "watch on youtube"].contains(label.lowercased()) {
                try link.remove()
            } else {
                try link.unwrap()
            }
        }
    }

    public static func telegram(_ post: Element, url: String) throws -> String {
        var cards = ""
        var seenSources = Set<String>()
        for video in try post.select("video") {
            var poster = try video.attr("poster")
            if poster.isEmpty, let container = video.parent() { poster = try backgroundPoster(container) }
            let source = try video.attr("src").isEmpty ? video.select("source[src]").first()?.attr("src") ?? "" : video.attr("src")
            var width = Double(try video.attr("width")) ?? 0
            var height = Double(try video.attr("height")) ?? 0
            if !(width > 0 && height > 0), let container = video.parent(),
               let wrapper = try container.select(".tgme_widget_message_video_wrap[style]").first() {
                let style = try wrapper.attr("style")
                // Public previews describe the video box using percentage padding.
                let pattern = #"(?:^|;)\s*padding-top\s*:\s*([0-9]+(?:\.[0-9]+)?)%"#
                let expression = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
                if let match = expression.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)),
                   let range = Range(match.range(at: 1), in: style), let percentage = Double(style[range]), percentage > 0 {
                    width = 100
                    height = percentage
                }
            }
            let dimensions = width > 0 && height > 0 && width.isFinite && height.isFinite
                ? " width=\"\(width)\" height=\"\(height)\"" : ""
            if URL(string: source)?.scheme == "https" {
                // Public previews may repeat the same media for different layouts.
                guard seenSources.insert(source).inserted else { continue }
                cards += "<figure><video\(dimensions) controls playsinline preload=\"metadata\" src=\"\(escape(source))\" poster=\"\(escape(poster))\"></video><figcaption><a href=\"\(escape(url))\">Open on Telegram</a></figcaption></figure>"
            } else { cards += card(url: url, poster: poster, label: "Watch video on Telegram") }
        }
        if cards.isEmpty, !(try post.select(".tgme_widget_message_video_player, .tgme_widget_message_video_wrap")).isEmpty() {
            cards = card(url: url, poster: try backgroundPoster(post), label: "Watch video on Telegram")
        }
        return cards
    }
    private static func backgroundPoster(_ container: Element) throws -> String {
        for image in try container.select(".tgme_widget_message_video_thumb[style]") {
            let style = try image.attr("style")
            let expression = try NSRegularExpression(pattern: "url\\(['\"]?(.*?)['\"]?\\)")
            if let match = expression.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)),
               let range = Range(match.range(at: 1), in: style) { return String(style[range]) }
        }
        return ""
    }
    private static func card(url: String, poster: String, label: String) -> String {
        let image = URL(string: poster)?.scheme == "https" ? "<img src=\"\(escape(poster))\" alt=\"Video preview\">" : ""
        return "<figure><a href=\"\(escape(url))\">\(image)<br>▶ \(label)</a></figure>"
    }
}
