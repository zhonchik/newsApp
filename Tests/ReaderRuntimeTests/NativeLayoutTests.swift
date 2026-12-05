import AppKit
import CryptoKit
import SwiftUI
import WebKit
import XCTest
import ReaderContent
@testable import ReaderRuntime

final class NativeLayoutTests: XCTestCase {
    @MainActor func testWebArticleFontIsConsistentAcrossContentTypes() async throws {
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
            view.loadHTMLString(html, baseURL: nil)
            let currentPage = "document.documentElement.dataset.readerKey === \(String(reflecting: document.key))"
            for _ in 0..<100 {
                if (try? await view.evaluateJavaScript(currentPage)) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let ready = try await view.evaluateJavaScript(currentPage)
            XCTAssertEqual(ready as? Bool, true)
            let families = try await view.evaluateJavaScript("""
                const selectors = ['body', 'header', 'footer a', 'article', 'p', 'h2', 'td', 'figcaption',
                                   'blockquote', 'strong', 'em', 'code', 'button[popovertarget]', '[popover]'];
                if (document.querySelector('h1')) selectors.push('h1');
                selectors.map(selector => getComputedStyle(document.querySelector(selector)).fontFamily);
                """)
            let values = try XCTUnwrap(families as? [String])
            XCTAssertTrue(try XCTUnwrap(values.first).contains("ui-serif"))
            XCTAssertEqual(Set(values).count, 1, "Every reader element must use the selected serif family for \(url)")
            let weight = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('strong')).fontWeight")
            XCTAssertEqual(weight as? String, "700")
            let style = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('em')).fontStyle")
            XCTAssertEqual(style as? String, "italic")
        }
    }

    func testBodyWeightAcrossThemesAndContrastSettings() {
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: false, increasedContrast: false), 400)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: false, increasedContrast: true), 400)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: true, increasedContrast: false), 350)
        XCTAssertEqual(ReaderAppearance.bodyWeight(dark: true, increasedContrast: true), 400)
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
                let x = rep.pixelsWide / 2
                foundPhoto = stride(from: 0, to: rep.pixelsHigh, by: 8).contains { y in
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return c.greenComponent > 0.75 && c.redComponent < 0.25 && c.blueComponent < 0.25
                }
                if foundPhoto { break }
            }
            XCTAssertTrue(foundPhoto, "Cached photo must be visible in the article")
            let attributes = try FileManager.default.attributesOfItem(atPath: distant.path)
            XCTAssertEqual(attributes[.modificationDate] as? Date, untouched, "Distant photo must not be loaded at article open")
            func containsWebView(_ v: NSView) -> Bool { v is WKWebView || v.subviews.contains(where: containsWebView) }
            XCTAssertFalse(containsWebView(host))
        }
    }
}
