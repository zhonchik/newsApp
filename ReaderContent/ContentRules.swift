import Foundation
import SwiftSoup

public enum ContentRules {
    public static let revision = 13

    public static let adSelector = ".ad, .ads, .advertisement, .ad-banner, .adv-banner, [id^=ad-banner-], [id^=adv-banner-], [data-ad], [data-ad-client], [data-ad-slot], [data-erid], [data-ad-unit], [data-ad-placement], ins.adsbygoogle, ad-banner, ad-slot"
    public static let adLabels = ["advertisement", "реклама"]
    public static let adDisclosureSelector = "small, span, p, div, figcaption"
    public static let adBlockSelector = "aside, [role=complementary], figure, section, div"
    public static let bannerLinkPattern = #"^[^?#]*\?(?:[^&#]*&)*(?:utm_medium=[^&#]*banner[^&#]*|erid=[^&#]+)(?:[&#]|$)"#

    public static func isTelegram(_ url: String) -> Bool { URL(string: url)?.host?.lowercased() == "t.me" }

    public static func clean(_ document: Document, hiddenText: String) throws {
        try removeAds(from: document)
        try removeLeadPhotoPlaceholder(from: document)
        for phrase in hiddenText.components(separatedBy: .newlines) where !phrase.trimmingCharacters(in: .whitespaces).isEmpty {
            try removeText(phrase, from: document)
        }
    }

    // A standalone placeholder immediately before the lead photo can survive
    // extraction as either image alt text or an ordinary block of text.
    private static func removeLeadPhotoPlaceholder(from document: Document) throws {
        for photo in try document.select("img[src]") {
            var container: Element? = photo
            while let element = container {
                if let previous = try element.previousElementSibling() {
                    let images = try previous.select("img")
                    let text = try previous.text()
                    let marker: Bool
                    if images.isEmpty {
                        let hasMedia = try !previous.select("video, iframe, svg, figcaption").isEmpty()
                        marker = text == "as" && !hasMedia && ["div", "p", "span", "aside"].contains(previous.tagName())
                    } else {
                        let alt = try images.first()?.attr("alt")
                        marker = images.size() == 1 && text.isEmpty && alt == "as"
                    }
                    if marker { try previous.remove() }
                    break
                }
                container = element.parent()
            }
            // The marker itself may be the first image.
            if try photo.attr("alt") != "as" { break }
        }
    }

    public static func removeAds(from document: Document) throws {
        try document.select(adSelector).remove()
        for element in try document.select("[aria-label]") {
            let label = try element.attr("aria-label").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if adLabels.contains(label) { try element.remove() }
        }
        let banner = try NSRegularExpression(pattern: bannerLinkPattern, options: .caseInsensitive)
        for label in try document.select(adDisclosureSelector) {
            guard let block = label.parent(), try block.iS(adBlockSelector),
                  adLabels.contains(try label.text().lowercased()),
                  try block.select("a[href]").contains(where: { link in
                      guard try !link.select("img, video, picture").isEmpty() else { return false }
                      let href = try link.attr("href")
                      return banner.firstMatch(in: href, range: NSRange(href.startIndex..., in: href)) != nil
                  }) else { continue }
            try block.remove()
        }
        for link in try document.select("a[href]:has(img)") where try link.text().isEmpty {
            let href = try link.attr("href")
            if banner.firstMatch(in: href, range: NSRange(href.startIndex..., in: href)) != nil {
                try link.remove()
            }
        }
    }

    // Remove only matching text across inline tags, retaining all surrounding markup.
    private static func removeText(_ phrase: String, from document: Document) throws {
        var nodes: [TextNode] = []
        func visit(_ node: Node) {
            if let text = node as? TextNode { nodes.append(text) }
            for child in node.getChildNodes() { visit(child) }
        }
        visit(document)
        let strings = nodes.map { $0.getWholeText() }
        let joined = strings.joined()
        let pattern = phrase.split(whereSeparator: { $0.isWhitespace }).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
        guard !pattern.isEmpty else { return }
        let matches = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]).matches(in: joined, range: NSRange(location: 0, length: (joined as NSString).length))
        var offset = 0
        for (index, node) in nodes.enumerated() {
            let text = NSMutableString(string: strings[index])
            let originalLength = text.length
            let range = NSRange(location: offset, length: originalLength)
            for match in matches.reversed() {
                let intersection = NSIntersectionRange(range, match.range)
                if intersection.length > 0 { text.deleteCharacters(in: NSRange(location: intersection.location - offset, length: intersection.length)) }
            }
            try node.text(text as String)
            offset += originalLength
        }
    }
}
