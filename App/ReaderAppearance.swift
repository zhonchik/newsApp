import Foundation
import NaturalLanguage
import CoreFoundation
import CoreText
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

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
    static let articleFontDesign: Font.Design = .serif
    private static let fallbackSerif = "Georgia"
    static let bodyScale = 1.15
    static let lineHeight = 1.7
    static let darkWeight = 350
    static let regularWeight = 400
    private static let weightAxis = NSNumber(value: 0x77676874) // OpenType 'wght'

    static func bodyWeight(dark: Bool, increasedContrast: Bool) -> Int {
        dark && !increasedContrast ? darkWeight : regularWeight
    }

    static func regularTypeface(size: CGFloat, weight: Int) -> CTFont {
        if let serif = systemSerif(size: size) {
            // Apply the weight to New York itself. Resolving the weight on the
            // sans-serif font first can lose the weight or the family on conversion.
            let descriptor = CTFontDescriptorCreateCopyWithVariation(CTFontCopyFontDescriptor(serif), weightAxis, CGFloat(weight))
            return CTFontCreateCopyWithAttributes(serif, size, nil, descriptor)
        }
        #if os(iOS)
        let lightWeight = UIFont.Weight.light.rawValue
        #else
        let lightWeight = NSFont.Weight.light.rawValue
        #endif
        // Ask Core Text for the closest available weight in the same serif fallback used on the web.
        let platformWeight = lightWeight * CGFloat(regularWeight - weight) / 100
        let attributes: [String: Any] = [
            kCTFontFamilyNameAttribute as String: fallbackSerif,
            kCTFontTraitsAttribute as String: [kCTFontWeightTrait as String: platformWeight]
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    private static func systemSerif(size: CGFloat) -> CTFont? {
        #if os(iOS)
        let base = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
        return base.withDesign(.serif).map { UIFont(descriptor: $0, size: size) as CTFont }
        #else
        let base = NSFontDescriptor.preferredFontDescriptor(forTextStyle: .body)
        return base.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) }.map { $0 as CTFont }
        #endif
    }

    static func stylesheet(_ palette: ReaderPalette) -> String {
        """
        :root { color-scheme: light dark; font: -apple-system-body; font-family:ui-serif, \(fallbackSerif), serif; }
        body { font-weight:\(regularWeight); color: \(ReaderPalette.valid(palette.lightText, fallback: "#202020")); background: \(ReaderPalette.valid(palette.lightBackground, fallback: "#FFFFFF")); }
        @media (prefers-color-scheme: dark) {
            body { font-weight:\(darkWeight); color: \(ReaderPalette.valid(palette.darkText, fallback: "#DEDCD8")); background: \(ReaderPalette.valid(palette.darkBackground, fallback: "#181818")); }
        }
        @media (prefers-color-scheme: dark) and (prefers-contrast: more) {
            body { font-weight:\(regularWeight); }
        }
        body * { font-family:inherit; }
        article { font-size:\(bodyScale)em; line-height:\(lineHeight); }
        article p { margin-block:0 1em; }
        article, h1 { -webkit-hyphens:auto; hyphens:auto; }
        pre, code, kbd, samp { -webkit-hyphens:none; hyphens:none; }
        article :is(strong,b) { font-weight:700; }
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
