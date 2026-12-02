import Foundation
import NaturalLanguage
import CoreFoundation

struct ReaderPalette: Sendable, Equatable {
    let lightText: String
    let lightBackground: String
    let darkText: String
    let darkBackground: String
    static func saved(in defaults: UserDefaults = .standard) -> Self {
        Self(lightText: defaults.string(forKey: "lightText") ?? "#202020",
             lightBackground: defaults.string(forKey: "lightBackground") ?? "#FFFFFF",
             darkText: defaults.string(forKey: "darkText") ?? "#DEDCD8",
             darkBackground: defaults.string(forKey: "darkBackground") ?? "#181818")
    }
    static func valid(_ value: String, fallback: String) -> String {
        value.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) == nil ? fallback : value
    }
}

enum ReaderAppearance {
    static let articleFontFamily = "ui-serif, Georgia, serif"
    static let bodyScale = 1.15
    static let lineHeight = 1.7
    // WebKit rounds intermediate weights for ui-serif. Use the same platform
    // weight in both renderers so dark-mode text keeps the same appearance.
    static let darkWeight = 300
    static let regularWeight = 400

    static func bodyWeight(dark: Bool, increasedContrast: Bool) -> Int {
        dark && !increasedContrast ? darkWeight : regularWeight
    }

    static func stylesheet(_ palette: ReaderPalette) -> String {
        """
        :root { color-scheme: light dark; font: -apple-system-body; }
        body { font-family:\(articleFontFamily); color: \(ReaderPalette.valid(palette.lightText, fallback: "#202020")); background: \(ReaderPalette.valid(palette.lightBackground, fallback: "#FFFFFF")); }
        @media (prefers-color-scheme: dark) { body { color: \(ReaderPalette.valid(palette.darkText, fallback: "#DEDCD8")); background: \(ReaderPalette.valid(palette.darkBackground, fallback: "#181818")); } }
        article * { font-family:inherit; }
        article { font-size:\(bodyScale)em; line-height:\(lineHeight); font-weight:\(regularWeight); }
        article p { margin-block:0 1em; }
        article, h1 { -webkit-hyphens:auto; hyphens:auto; }
        pre, code, kbd, samp { -webkit-hyphens:none; hyphens:none; }
        @media (prefers-color-scheme: dark) {
            article { font-weight:\(darkWeight); }
            article :is(strong,b) { font-weight:700; }
        }
        @media (prefers-color-scheme: dark) and (prefers-contrast: more) {
            article { font-weight:\(regularWeight); }
        }
        h1 { font-size:1.4em; line-height:1.3; }
        h2,h3,h4 { line-height:1.3; }
        """
    }
}

/// Discretionary breaks affect layout only; persisted article text remains untouched.
enum ReaderHyphenation {
    static func language(for text: String) -> String {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
            ?? Locale.current.language.languageCode?.identifier ?? "und"
    }

    static func text(_ text: String, language: String) -> String {
        let locale = NSLocale(localeIdentifier: language) as CFLocale
        guard CFStringIsHyphenationAvailableForLocale(locale) else { return text }
        var insertions: [Int] = []
        // The API searches the word at the supplied index, not earlier words in
        // a paragraph. Tokenize first so punctuation or a short final word cannot
        // prevent the rest of the paragraph from being hyphenated.
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
            guard let word else { return }
            let length = (word as NSString).length
            let start = NSRange(range, in: text).location
            var before = length
            while before > 0 {
                let offset = CFStringGetHyphenationLocationBeforeIndex(
                    word as CFString, before, CFRange(location: 0, length: length), 0, locale, nil
                )
                guard offset != kCFNotFound, offset > 0, offset < before else { break }
                insertions.append(start + offset)
                before = offset
            }
        }
        let result = NSMutableString(string: text)
        // Insert backwards to preserve UTF-16 offsets, including after emoji.
        for offset in insertions.sorted(by: >) {
            result.insert("\u{00AD}", at: offset)
        }
        return result as String
    }

}
