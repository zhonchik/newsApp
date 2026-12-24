#if SWIFT_PACKAGE
import ReaderContent
#endif
import Foundation
import SwiftSoup
import SwiftUI

struct ReaderPage: Sendable {
    let input: Input
    enum Content: Sendable {
        case native(NativeArticleBody)
        case web(String)
    }
    let content: Content
    var nativeBody: NativeArticleBody? {
        if case .native(let body) = content { return body }
        return nil
    }
    let reusedBody: Bool
    var displayBody: NativeArticleBody? = nil
    var displayTitle: String? = nil
    var displayText: [Int: AttributedString] = [:]
    var imageRatios: [URL: Double] = [:]

    struct Input: Equatable, Sendable {
        let article: ReaderDocument
        let hiddenText: String
        let palette: ReaderPalette
        let version: Int
    }
    static func visible(for input: Input, launch: Self?, prepared: Self?) -> Self? {
        if let launch, launch.input == input { return launch }
        guard let prepared else { return nil }
        if prepared.input.article.key == input.article.key && prepared.input.hiddenText != input.hiddenText { return nil }
        return prepared
    }
    static func imageAspectRatios(html: String) -> [URL: Double] {
        guard let images = try? SwiftSoup.parse(html).select("img[width][height]") else { return [:] }
        var ratios: [URL: Double] = [:]
        for image in images.array() {
            let original = (try? image.attr("data-reader-src")) ?? ""
            guard let raw = try? image.attr("src"), let url = URL(string: original.isEmpty ? raw : original),
                  let w = try? image.attr("width"), let width = Double(w),
                  let h = try? image.attr("height"), let height = Double(h),
                  width.isFinite, height.isFinite, width > 0, height > 0,
                  (width / height).isFinite else { continue }
            ratios[MediaRequest.remoteURL(url) ?? url] = width / height
        }
        return ratios
    }

    func webLayers(neighbors: [Self]) -> [Self] {
        var layers = nativeBody == nil ? [self] : []
        for page in neighbors where page.nativeBody == nil && page.input.article.key != input.article.key {
            layers.append(page)
        }
        return layers
    }

    private(set) var firstYouTubeID: String? = nil

    static func youtubeLookahead(_ input: Input, cache: MediaCache = .shared) async -> Self? {
        let article = input.article
        guard [article.html, article.feedHTML].contains(where: {
            $0.localizedCaseInsensitiveContains("youtu")
        }), !Task.isCancelled else { return nil }
        var page = await prepare(input, cache: cache, speculative: true)
        guard !Task.isCancelled else { return nil }
        if let native = page.nativeBody {
            for case .youtube(let id) in native.blocks {
                page.firstYouTubeID = id
                return page
            }
            return nil
        }
        guard case .web(let html) = page.content,
              // Mixed pages need fresh direct-video and poster cache decisions at selection.
              !html.contains("<video"), html.contains("data-reader-src=\"https://www.youtube-nocookie.com/embed/") else { return nil }
        return page
    }

    static func prepare(_ input: Input, cache: MediaCache = .shared, leadImageWidth: Int = 0, speculative: Bool = false) async -> ReaderPage {
        let article = input.article
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let formatted = try? await cache.formattedBody(article, hiddenText: input.hiddenText, speculative: speculative)
        if let formatted, let blocks = formatted.nativeBody {
            // A leading photo can start loading while the paragraphs are prepared.
            if leadImageWidth > 0, case let .image(url, _, _, _)? = blocks.blocks.first, !Task.isCancelled {
                Task(priority: .userInitiated) {
                    _ = try? await cache.preparedDisplayImage(for: url, pixelWidth: leadImageWidth)
                }
            }
            // Prepare once away from the main actor, never during SwiftUI updates.
            let display = await Task.detached(priority: speculative ? .utility : .userInitiated) {
                let title = ReaderHyphenation.text(article.title,
                    language: ReaderHyphenation.language(for: article.title + " " + article.text))
                let body = NativeArticleBody(blocks: blocks.blocks.map { block in
                    guard case .text(let style, let runs) = block else { return block }
                    let language = ReaderHyphenation.language(for: runs.map(\.text).joined())
                    return .text(style, runs.map { run in
                        var displayed = run
                        displayed.text = ReaderHyphenation.text(run.text, language: language)
                        return displayed
                    })
                })
                var text: [Int: AttributedString] = [:]
                for (index, block) in body.blocks.enumerated() {
                    guard case .text(_, let runs) = block else { continue }
                    var result = AttributedString()
                    for run in runs {
                        var span = AttributedString(run.text)
                        var intent: InlinePresentationIntent = []
                        if run.bold { intent.insert(.stronglyEmphasized) }
                        if run.italic { intent.insert(.emphasized) }
                        span.inlinePresentationIntent = intent
                        span.link = run.link
                        if run.link != nil { span.underlineStyle = .single }
                        result.append(span)
                    }
                    text[index] = result
                }
                let ratios = imageAspectRatios(html: formatted.html)
                return (title, body, text, ratios)
            }.value
            return ReaderPage(input: input, content: .native(blocks), reusedBody: formatted.reused,
                              displayBody: display.1, displayTitle: display.0, displayText: display.2, imageRatios: display.3)
        }
        let body = formatted?.html ?? "<p>" + escape(article.text).replacingOccurrences(of: "\n", with: "<br>") + "</p>"
        let language = ReaderHyphenation.language(for: article.title + " " + ((try? SwiftSoup.parse(body).text()) ?? article.text))
        let headline = ContentRules.isTelegram(article.url) ? "" : "<h1>\(escape(article.title))</h1>"
        let html = """
        <!doctype html><html lang="\(escape(language))" data-reader-key="\(escape(article.key))"><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: data: reader-media: reader-image:; media-src https: reader-media:; frame-src https://www.youtube-nocookie.com; style-src 'unsafe-inline'; script-src \(speculative ? ReaderPresentation.playerScripts : "'none'"); base-uri 'none'; form-action 'none'">
        <style>
        \(ReaderAppearance.stylesheet(input.palette))
        body { margin:0 auto; padding:0 24px 24px; max-width:680px; overflow-wrap:anywhere; }
        /* Fit large photos to the column without enlarging small originals. */
        img { display:block; width:auto; max-width:100%; margin-inline:auto; height:auto; border-radius:6px; }
        img[data-reader-original] { width:auto; height:auto; }
        video, iframe { display:block; width:100%; height:auto; border:0; background:#181818; object-fit:contain; }
        iframe, .reader-player { width:100%; aspect-ratio:16/9; min-width:200px; min-height:200px; }
        .reader-player iframe { height:100%; }
        /* Reserve space while loading, then use the photo’s intrinsic proportions. */
        img:not([width][height]) { aspect-ratio:auto 16/9; }
        .reader-photo { display:block; width:fit-content; max-width:100%; margin-inline:auto; position:relative; }
        .reader-photo > button { position:absolute; top:6px; right:6px; width:44px; height:44px; cursor:pointer;
          appearance:none; border:0; border-radius:50%; background:rgba(0,0,0,.65); color:white; }
        .reader-photo > button::before, .reader-photo > button::after { content:""; position:absolute;
          width:8px; height:8px; border:solid currentColor; }
        .reader-photo > button::before { top:13px; right:13px; border-width:2px 2px 0 0; }
        .reader-photo > button::after { bottom:13px; left:13px; border-width:0 0 2px 2px; }
        figure { margin:1.5em 0; }
        figcaption { font-size:0.8em; color:inherit; }
        body > header, body > footer { font: -apple-system-caption1; font-family:inherit; font-weight:inherit; color:inherit; }
        a { color: inherit; text-underline-offset:0.16em; } blockquote { border-left:3px solid #298c81; margin:1em 0; padding-left:1em; }
        button[popovertarget] { appearance:none; border:0; padding:0; background:none; color:inherit; font:inherit; text-align:inherit; text-decoration:underline dotted; text-underline-offset:0.16em; cursor:pointer; }
        [popover] { box-sizing:border-box; max-width:min(26em, calc(100% - 48px)); max-height:calc(100% - 48px); overflow:auto; padding:0.75em 1em; border:1px solid currentColor; border-radius:8px; color:CanvasText; background:Canvas; }
        pre { overflow-x:auto; padding:12px; background:light-dark(#f3f3f3,#252525); } table { display:block; overflow-x:auto; border-collapse:collapse; }
        td,th { border:1px solid GrayText; padding:8px; } footer { margin-top:32px; }
        </style></head><body><header>\(escape(article.source)) · \(escape(article.published.formatted(date: .abbreviated, time: .shortened)))</header>
        \(headline)<article>\(body)</article>
        <footer><a data-reader-original-link href="\(escape(article.url))">Original article</a></footer></body></html>
        """
        return ReaderPage(input: input, content: .web(html), reusedBody: formatted?.reused == true)
    }
}
