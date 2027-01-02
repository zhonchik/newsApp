import AppKit
import CoreText
import CryptoKit
import SwiftUI
import WebKit
import XCTest
import ReaderContent
@testable import ReaderRuntime

final class NativeLayoutTests: XCTestCase {
    func testLandscapeUsesAvailableWidthWhilePortraitKeepsColumnCap() {
        XCTAssertEqual(ReaderLayout.columnWidth(CGSize(width: 844, height: 390)), 820)
        XCTAssertEqual(ReaderLayout.sidePadding(CGSize(width: 844, height: 390)), 12)
        XCTAssertEqual(ReaderLayout.columnWidth(CGSize(width: 390, height: 844)), 342)
        XCTAssertEqual(ReaderLayout.columnWidth(CGSize(width: 820, height: 1180)), 680)
        XCTAssertEqual(ReaderLayout.columnWidth(CGSize(width: 1180, height: 820)), 1156)
    }

    @MainActor func testWebVideoFramesPreserveDeclaredProportions() async throws {
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let body = [(900, 1600), (800, 800), (1600, 900)].map { width, height in
            "<video width='\(width)' height='\(height)' src='https://example.org/\(width).mp4'></video>"
        }.joined()
        let document = ReaderDocument(url: URL(string: "https://example.org/story")!, title: "Videos", html: body)
        let page = await ReaderPage.prepare(.init(article: document, hiddenText: "", palette: .saved(), version: 0), cache: MediaCache(directory: cacheURL))
        guard case .web(let html) = page.content else { return XCTFail("Expected web videos") }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        web.loadHTMLString(html, baseURL: nil)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.querySelectorAll('video').length")) as? Int == 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('video'), v => v.getBoundingClientRect().width / v.getBoundingClientRect().height)")
        let ratios = try XCTUnwrap(result as? [Double])
        XCTAssertEqual(ratios.count, 3)
        for (actual, expected) in zip(ratios, [9.0 / 16, 1, 16.0 / 9]) {
            XCTAssertEqual(actual, expected, accuracy: 0.01)
        }
        web.setFrameSize(NSSize(width: 844, height: 390))
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("window.matchMedia('(orientation: landscape)').matches")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let padding = try await web.evaluateJavaScript("parseFloat(getComputedStyle(document.body).paddingLeft)")
        XCTAssertEqual(try XCTUnwrap(padding as? Double), 12)
        let width = try await web.evaluateJavaScript("document.querySelector('article').getBoundingClientRect().width")
        XCTAssertEqual(try XCTUnwrap(width as? Double), 820, accuracy: 1)
    }

    private let fontSample = "Hamburgefonts Мягкий греческий Ιστορία"

    private func fontSampleLine(_ font: CTFont) -> CTLine {
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        return CTLineCreateWithAttributedString(NSAttributedString(string: fontSample, attributes: attributes))
    }

    @MainActor func testWebArticleTypographyIsConsistentAcrossContentTypes() async throws {
        let view = WKWebView()
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = MediaCache(directory: cacheDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let body = """
        <p style="font: 12px monospace">English and русский текст <strong>Emphasis</strong> <em>Italic</em></p>
        <h2>Heading</h2><table><tr><td>Table text</td></tr></table>
        <figure><figcaption>Caption</figcaption></figure><blockquote>Quoted text</blockquote>
        <pre><code>Sample code</code></pre><dfn title="A definition">Term</dfn>
        """
        for url in ["https://publisher.example/story", "https://t.me/example/42"] {
            let document = ReaderDocument(url: try XCTUnwrap(URL(string: url)), title: "Headline", html: body)
            let page = await ReaderPage.prepare(.init(article: document, hiddenText: "", palette: .saved(), version: 0), cache: cache)
            guard case .web(let html) = page.content else { return XCTFail("Expected WebKit fallback") }
            view.appearance = NSAppearance(named: .aqua)
            view.loadHTMLString(html, baseURL: nil)
            let currentPage = "document.documentElement.dataset.readerKey === \(String(reflecting: document.key))"
            for (appearance, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
                view.appearance = NSAppearance(named: appearance)
                let ready = "\(currentPage) && matchMedia('(prefers-color-scheme: dark)').matches === \(dark)"
                for _ in 0..<100 {
                    if (try? await view.evaluateJavaScript(ready)) as? Bool == true { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let readyResult = try await view.evaluateJavaScript(ready)
                XCTAssertEqual(readyResult as? Bool, true)
                let styles = try await view.evaluateJavaScript("""
                    (() => {
                        const regular = ['body', 'header', 'footer a', 'article', 'p', 'td', 'figcaption',
                                         'blockquote', 'em', 'code', 'button[popovertarget]', '[popover]'];
                        const headings = document.querySelector('h1') ? ['h1', 'h2'] : ['h2'];
                        const style = selector => getComputedStyle(document.querySelector(selector));
                        const context = document.createElement('canvas').getContext('2d');
                        const paragraph = style('p');
                        context.font = paragraph.fontWeight + ' 20px ' + paragraph.fontFamily;
                        return {
                            family: [...regular, ...headings, 'strong'].map(selector => style(selector).fontFamily),
                            weight: regular.map(selector => style(selector).fontWeight),
                            bold: [...headings, 'strong'].map(selector => style(selector).fontWeight),
                            italic: style('em').fontStyle,
                            sampleWidth: context.measureText(\(String(reflecting: fontSample))).width,
                            increasedContrast: matchMedia('(prefers-contrast: more)').matches
                        };
                    })()
                    """)
                let values = try XCTUnwrap(styles as? [String: Any])
                let families = try XCTUnwrap(values["family"] as? [String])
                XCTAssertEqual(Set(families), ["system-ui"], "Every reader element must request the system font for \(url)")
                let contrast = try XCTUnwrap(values["increasedContrast"] as? Bool)
                let weight = ReaderAppearance.bodyWeight(dark: dark, increasedContrast: contrast)
                XCTAssertEqual(Set(try XCTUnwrap(values["weight"] as? [String])), [String(weight)], url)
                XCTAssertEqual(Set(try XCTUnwrap(values["bold"] as? [String])), ["700"])
                XCTAssertEqual(values["italic"] as? String, "italic")
                let nativeFont = ReaderAppearance.regularTypeface(size: 20, weight: weight)
                let expectedWidth = CTLineGetTypographicBounds(fontSampleLine(nativeFont), nil, nil, nil)
                XCTAssertEqual(try XCTUnwrap(values["sampleWidth"] as? Double), expectedWidth, accuracy: 0.5, url)
            }
        }
    }

    func testBodyWeightAcrossThemesAndContrastSettings() {
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: false, increasedContrast: false), 400)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: false, increasedContrast: true), 400)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: true, increasedContrast: false), 350)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: true, increasedContrast: true), 400)
    }

    func testNativeArticleUsesTheSystemFontAtTheRequestedWeight() throws {
        let weightAxis = NSNumber(value: 0x77676874)
        // Variable instances can add the chosen axes to the system face's name.
        func faceName(_ font: CTFont) -> Substring {
            (CTFontCopyPostScriptName(font) as String).prefix { $0 != "_" }
        }
        for size: CGFloat in [10, 13, 15, 19.55] {
            let expected = NSFont.systemFont(ofSize: size) as CTFont
            let systemFace = faceName(expected)
            for weight in [ReaderAppearance.regularWeight, ReaderAppearance.darkWeight] {
                let font = ReaderAppearance.regularTypeface(size: size, weight: weight)
                XCTAssertEqual(faceName(font), systemFace)
                XCTAssertEqual(CTFontGetSize(font), size, accuracy: 0.01)
                let variations = CTFontCopyVariation(font) as NSDictionary?
                let actualWeight = (variations?[weightAxis] as? NSNumber)?.intValue ?? 400
                XCTAssertEqual(actualWeight, weight)
                for item in CTLineGetGlyphRuns(fontSampleLine(font)) as NSArray {
                    let run = item as! CTRun
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    let renderedFont = try XCTUnwrap(attributes[kCTFontAttributeName]) as! CTFont
                    XCTAssertEqual(faceName(renderedFont), systemFace)
                }
            }
        }
    }

    @MainActor func testNativeReaderRestoresSavedScrollOffset() async throws {
        let html = (0..<80).map { "<p>Paragraph \($0). A long article keeps its reading position when reopened.</p>" }.joined()
        let document = ReaderDocument(url: URL(string: "https://publisher.example/story")!, title: "Long article", html: html)
        let page = await ReaderPage.prepare(.init(article: document, hiddenText: "", palette: .saved(), version: 0))
        let body = try XCTUnwrap(page.displayBody)
        let host = NSHostingView(rootView: NativeArticleView(content: body, article: document, palette: .saved(),
            onDisplay: {}, reload: {}, move: { _ in }, displayText: page.displayText, initialOffset: 420))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.compactMap(findScroll).first
        }
        var restored = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            if let scroll = findScroll(host), abs(scroll.contentView.bounds.minY - 420) < 1 {
                restored = true; break
            }
        }
        XCTAssertTrue(restored, "The native scroll view must restore the saved point offset")
    }

    @MainActor func testCachedPhotosAppearInNativeRSSAndTelegramLayouts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let imageURL = "https://example.org/photo.png"
        let file = root.appendingPathComponent(SHA256.hash(data: Data(imageURL.utf8)).map { String(format: "%02x", $0) }.joined())
        let img = NSImage(size: NSSize(width: 80, height: 32), flipped: false) { bounds in
            NSColor.green.setFill(); bounds.fill()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(img.tiffRepresentation)))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: file)
        try JSONEncoder().encode(MediaCache.Entry(file: file, mime: "image/png", size: data.count)).write(to: file.appendingPathExtension("json"))
        let distantURL = "https://example.org/distant.png"
        let distant = root.appendingPathComponent(SHA256.hash(data: Data(distantURL.utf8)).map { String(format: "%02x", $0) }.joined())
        try data.write(to: distant)
        try JSONEncoder().encode(MediaCache.Entry(file: distant, mime: "image/png", size: data.count))
            .write(to: distant.appendingPathExtension("json"))
        let untouched = Date(timeIntervalSince1970: 1000)
        try FileManager.default.setAttributes([.modificationDate: untouched], ofItemAtPath: distant.path)
        let cache = MediaCache(directory: root)

        for url in ["https://t.me/example/42", "https://example.org/rss/story"] {
            let subscription = Subscription(name: "Example", address: url, kind: url.contains("t.me") ? "telegram" : "rss")
            let item = RemoteArticle(id: "story", title: "A saved story", url: url, text: "", published: Date())
            let link = ArticleLink(Article(item: item, subscription: subscription), hiddenText: "")
            let html = "<p>Read the <a href='https://example.org/source'>original report</a>.</p><figure><img src='\(imageURL)' alt='Test photo'><figcaption>Photo caption</figcaption></figure>"
            let longArticle = html + String(repeating: "<p>More article text.</p>", count: 100)
                + "<img src='\(distantURL)' alt='Distant photo'>"
            let doc = ReaderDocument(link, content: CachedArticle(text: "", html: longArticle, feedHTML: longArticle))
            let input = ReaderPage.Input(article: doc, hiddenText: "", palette: .saved(), version: 0)
            let page = await ReaderPage.prepare(input, cache: cache)
            let laidOut = expectation(description: "Native article laid out")
            laidOut.assertForOverFulfill = false
            let view = NativeArticleView(content: try XCTUnwrap(page.displayBody), article: doc, palette: input.palette,
                                         onDisplay: { laidOut.fulfill() }, reload: {}, move: { _ in }, displayText: page.displayText, imageRatios: page.imageRatios, cache: cache)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            await fulfillment(of: [laidOut], timeout: 10)
            var foundPhoto = false
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                var photoColumns = Set<Int>()
                for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
                    for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                        if c.greenComponent > 0.75 && c.redComponent < 0.25 && c.blueComponent < 0.25 {
                            photoColumns.insert(x)
                        }
                    }
                }
                foundPhoto = !photoColumns.isEmpty
                if let first = photoColumns.min(), let last = photoColumns.max() {
                    let pointsPerPixel = host.bounds.width / CGFloat(rep.pixelsWide)
                    XCTAssertLessThanOrEqual(CGFloat(last - first + 1) * pointsPerPixel, 81,
                                             "The 80-point photo must not stretch to column width")
                    break
                }
            }
            XCTAssertTrue(foundPhoto, "Cached photo must be visible in the article")
            let attributes = try FileManager.default.attributesOfItem(atPath: distant.path)
            XCTAssertEqual(attributes[.modificationDate] as? Date, untouched, "Distant photo must not be loaded at article open")
            func containsWebView(_ v: NSView) -> Bool { v is WKWebView || v.subviews.contains(where: containsWebView) }
            XCTAssertFalse(containsWebView(host))
        }
    }
}
