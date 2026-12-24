import Foundation
import SwiftSoup

public enum ReaderContent {
    /// Preserve publisher feed photos when full-text extraction omits them.
    /// Resolve relative URLs before sanitizing so WebKit and the cleaner agree.
    public static func html(body: String, feed: String, baseURL: String, hiddenText: String = "") throws -> String {
        // The channel preview and embed are complete versions of one Telegram post.
        // Their signed photo URLs and surrounding markup may differ after a reload.
        let telegram = ContentRules.isTelegram(baseURL)
        let primary = telegram && body.isEmpty ? feed : body
        let document = try SwiftSoup.parse(primary, baseURL)
        try ContentRules.clean(document, hiddenText: hiddenText)
        if telegram {
            var videos = Set<String>()
            for video in try document.select("video") {
                let raw = try video.attr("src").isEmpty ? video.select("source[src]").first()?.attr("src") ?? "" : video.attr("src")
                guard let source = MediaURL.resolve(raw, baseURL: baseURL), !videos.insert(source).inserted else { continue }
                // Older saved extracts contain one generated figure per preview copy.
                if let figure = video.parent(), figure.tagName() == "figure",
                   figure.children().array().allSatisfy({ ["video", "figcaption"].contains($0.tagName()) }),
                   try figure.select("video").size() == 1 {
                    try figure.remove()
                } else { try video.remove() }
            }
        }
        let fallback = try SwiftSoup.parse(telegram || feed == body ? "" : feed, baseURL)
        try ContentRules.clean(fallback, hiddenText: hiddenText)
        // Resolve publisher-provided alternatives before sanitization drops srcset.
        try preferOriginalImages(in: document, baseURL: baseURL)
        try preferOriginalImages(in: fallback, baseURL: baseURL)
        let previews = try VideoPreview.youtube(in: (document.body()?.html() ?? "") + (fallback.body()?.html() ?? ""), baseURL: baseURL)
        try VideoPreview.removeYouTubeLinks(in: document)
        try VideoPreview.removeYouTubeLinks(in: fallback)
        let feedImages = try fallback.select("img[src]").compactMap { image -> (Element, String)? in
            guard let source = MediaURL.resolve(try image.attr("src"), baseURL: baseURL) else { return nil }
            return (image, source)
        }
        let feedSources = feedImages.map { $0.1 }
        for image in try document.select("img[src]") {
            guard let source = MediaURL.resolve(try image.attr("src"), baseURL: baseURL) else {
                try image.remove()
                continue
            }
            let original = MediaURL.originalImage(for: source, in: feedSources)
            let displaySource = original ?? source
            try image.attr("src", displaySource)
            if original != nil { try image.attr("data-reader-original", "") }
        }
        var photos = ""
        for (image, source) in feedImages {
            try image.attr("src", source)
            photos += try image.outerHtml()
        }
        if !photos.isEmpty, let body = document.body() {
            let firstBlock = try body.select("p, figure, img, video").first { block in
                !block.parents().contains { $0.tagName() == "header" }
            }
            if let firstBlock, firstBlock.tagName() == "figure", try firstBlock.select("figcaption").first() != nil {
                // Keep the article's captioned lead photo first. Feed-only media is supplementary.
                try body.append(photos)
            } else if let header = body.children().first(), header.tagName() == "header" {
                try header.after(photos)
            } else {
                try body.prepend(photos)
            }
        }
        // Publisher iframes/scripts are removed. Only our validated YouTube embeds
        // are appended after cleaning, and only HTTPS video sources survive.
        let whitelist = try Whitelist.relaxed()
        try whitelist.addTags("video", "source", "figure", "figcaption")
        try whitelist.addAttributes("img", "data-reader-original")
        try whitelist.addAttributes("video", "src", "poster", "controls", "playsinline", "preload", "width", "height")
        try whitelist.addAttributes("source", "src", "type")
        try whitelist.addProtocols("video", "src", "https")
        try whitelist.addProtocols("video", "poster", "https")
        try whitelist.addProtocols("source", "src", "https")
        try whitelist.addTags("dfn")
        try whitelist.addAttributes("dfn", "title")
        let clean = try SwiftSoup.clean(document.body()?.html() ?? body, baseURL, whitelist) ?? ""
        let safe = try SwiftSoup.parse(clean)
        // The cleaner unwraps picture elements, leaving their fallback img.
        // Keep source elements only for video so orphaned sources cannot force WebKit rendering.
        for source in try safe.select("source") where !source.parents().contains(where: { $0.tagName() == "video" }) {
            try source.remove()
        }
        for video in try safe.select("video") {
            try video.attr("controls", "").attr("playsinline", "").attr("preload", "metadata")
        }
        try renderDefinitions(in: safe)
        return (try safe.body()?.html() ?? "") + previews
    }

    private static func preferOriginalImages(in document: Document, baseURL: String) throws {
        for image in try document.select("img") {
            let source = MediaURL.resolve(try image.attr("src"), baseURL: baseURL)
            var selected: String?
            if let parent = image.parent(), parent.tagName() == "a",
               let target = MediaURL.resolve(try parent.attr("href"), baseURL: baseURL),
               let url = URL(string: target),
               ["jpg", "jpeg", "png", "webp", "gif", "avif", "heic", "tif", "tiff"].contains(url.pathExtension.lowercased()) {
                selected = target
            }
            if selected == nil {
                // Only compare candidates with the same descriptor type. A bare
                // candidate is 1x; malformed/mixed sets keep the existing source.
                let candidates = try image.attr("srcset").split(separator: ",").compactMap { candidate -> (String, Double, Character)? in
                    let parts = candidate.split(whereSeparator: { $0.isWhitespace })
                    guard parts.count == 1 || parts.count == 2,
                          let url = MediaURL.resolve(String(parts[0]), baseURL: baseURL) else { return nil }
                    if parts.count == 1 { return (url, 1, "x") }
                    guard let unit = parts[1].last, unit == "w" || unit == "x",
                          let size = Double(parts[1].dropLast()), size.isFinite, size > 0 else { return nil }
                    return (url, size, unit)
                }
                if Set(candidates.map { $0.2 }).count == 1,
                   let best = candidates.max(by: { $0.1 < $1.1 }), best.2 == "w" || best.1 >= 1 {
                    selected = best.0
                }
            }
            if let selected, selected != source {
                try image.attr("src", selected)
                try image.attr("data-reader-original", "")
                // Preview dimensions may describe a crop, not the original.
                try image.removeAttr("width"); try image.removeAttr("height")
            }
        }
    }

    private static func renderDefinitions(in document: Document) throws {
        for (index, note) in try document.select("dfn[title]").enumerated() {
            let definition = try note.attr("title").trimmingCharacters(in: .whitespacesAndNewlines)
            let term = try note.text()
            guard !term.isEmpty, !definition.isEmpty else { continue }
            let id = "reader-definition-\(index)"
            let trigger = Element(try Tag.valueOf("button"), "")
            try trigger.attr("type", "button").attr("popovertarget", id).text(term)
            let popup = Element(try Tag.valueOf("span"), "")
            try popup.attr("id", id).attr("popover", "auto").attr("role", "note").attr("aria-label", term).text(definition)
            try note.before(trigger)
            try note.replaceWith(popup)
        }
    }
}
