import AppKit
import JavaScriptCore
import WebKit
import XCTest
import ReaderContent
@testable import ReaderRuntime

final class ReaderPresentationTests: XCTestCase {
    func testWarmPlayerSurvivesActivationWithoutSecondSourceAssignment() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        const events = [];
        function Event() {}
        function frame(id) {
          return {dispatchEvent(){return true},url:'https://www.youtube-nocookie.com/embed/'+id+'?playsinline=1',
            setAttribute(name,value){events.push(id+':'+name+'='+value)},
            getAttribute(){return this.url}, removeAttribute(){this.url=null}};
        }
        const frames = [frame('abcdefghijk'),frame('lmnopqrstuv')];
        const document = {documentElement:{getAttribute(){return 'story'}},
          querySelector(selector){return selector.startsWith('iframe') ? frames[0] : null},
          querySelectorAll(selector){return selector==='iframe[data-reader-src]' ? frames.filter(f=>f.url) : []}};
        const window = {innerWidth:390,devicePixelRatio:2,addEventListener(){},webkit:{messageHandlers:{
          readerWarm:{postMessage(key){events.push('warm:'+key)}},
          readerReady:{postMessage(key){events.push('ready:'+key)}}}}};
        function requestAnimationFrame(fn){fn()}
        """)
        context.evaluateScript(ReaderPresentation.warmPlayer)
        XCTAssertNil(context.exception)
        let first = "abcdefghijk:loading=eager,abcdefghijk:src=https://www.youtube-nocookie.com/embed/abcdefghijk?playsinline=1,warm:story"
        XCTAssertEqual(context.evaluateScript("events.join(',')")?.toString(), first)
        context.evaluateScript(ReaderPresentation.afterFirstFrame)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("events.join(',')")?.toString(),
                       first + ",ready:story,lmnopqrstuv:src=https://www.youtube-nocookie.com/embed/lmnopqrstuv?playsinline=1")
    }

    func testCueOnceAndRecoverWhenAPITimesOut() throws {
        for timeout in [false, true] {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("""
            let listen, expire, handler, cues = [], reports = [], replacements = 0;
            const window = {}, location = {origin:'https://reader.example'};
            function Event(type) { this.type = type }
            function setTimeout(f){expire=f; return 1}
            function clearTimeout(){}
            const source = 'https://www.youtube-nocookie.com/embed/abcdefghijk?playsinline=1';
            const frame = {tagName:'IFRAME', getAttribute(){return source}, removeAttribute(){},
              replaceWith(){replacements++}};
            const document = {addEventListener(_, f){listen=f},head:{appendChild(){}},
              dispatchEvent(e){reports.push(e.type)},
              createElement(){return {appendChild(){},replaceWith(){replacements++}}}};
            const YT = {Player:function(_, options){handler=options.events}};
            const ready = {target:{cueVideoById(id){cues.push(id)}}};
            """)
            context.evaluateScript(ReaderPresentation.cueListener)
            context.evaluateScript("listen({target:frame,preventDefault(){}})")
            XCTAssertNil(context.exception)
            if timeout {
                context.evaluateScript("expire(); window.onYouTubeIframeAPIReady()")
                XCTAssertTrue(context.evaluateScript("frame.src===source && replacements===2 && !handler")?.toBool() == true)
            } else {
                context.evaluateScript("""
                window.onYouTubeIframeAPIReady();
                handler.onReady(ready); handler.onReady(ready);
                handler.onStateChange({data:5}); expire();
                """)
                XCTAssertEqual(context.evaluateScript("cues.join(',')")?.toString(), "abcdefghijk")
                XCTAssertEqual(context.evaluateScript("reports.join(',')")?.toString(), "readerPlayerReady,readerCued")
                XCTAssertEqual(context.evaluateScript("replacements")?.toInt32(), 1)
            }
            XCTAssertNil(context.exception)
        }
    }

    @MainActor func testNativePlayerTransfersOnceToMatchingBlock() {
        let player = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 180), configuration: WKWebViewConfiguration())
        let prepared = PreparedYouTube(id: "abcdefghijk") { _ in player }
        let host = prepared.makeHost()
        XCTAssertEqual(host.bounds.size, NSSize(width: 320, height: 180))
        XCTAssertTrue(player.superview === host)
        XCTAssertEqual(player.frame, host.bounds)
        host.setFrameSize(NSSize(width: 480, height: 270))
        XCTAssertEqual(player.frame, host.bounds)
        XCTAssertNil(prepared.take(for: "lmnopqrstuv"))
        XCTAssertTrue(player.superview === host)
        XCTAssertTrue(prepared.take(for: "abcdefghijk") === player)
        XCTAssertNil(player.superview)
        XCTAssertTrue(prepared.makeHost().subviews.isEmpty)
        XCTAssertTrue(host.subviews.isEmpty)
        XCTAssertNil(prepared.take(for: "abcdefghijk"))
    }

    func testLookaheadRequiresOfficialEmbedAndKeepsCurrentFormatting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaCache(directory: root)
        func input(_ html: String) -> ReaderPage.Input {
            let doc = ReaderDocument(url: URL(string: "https://publisher.example/story")!, title: "Test", html: html)
            return .init(article: doc, hiddenText: "", palette: .saved(), version: 1)
        }
        let current = input("<p>Reading</p>")
        let visible = await ReaderPage.prepare(current, cache: cache)
        let ordinary = await ReaderPage.youtubeLookahead(input("<p>YouTube discussion</p>"), cache: cache)
        XCTAssertNil(ordinary)
        let link = "<a href='https://youtu.be/abcdefghijk'>Watch</a>"
        let native = await ReaderPage.youtubeLookahead(input(link), cache: cache)
        XCTAssertEqual(native?.firstYouTubeID, "abcdefghijk")
        XCTAssertTrue(visible.webLayers(neighbors: [try XCTUnwrap(native)]).isEmpty)
        let target = input("<table><tr><td>Cell</td></tr></table>" + link)
        let candidate = await ReaderPage.youtubeLookahead(target, cache: cache)
        let page = try XCTUnwrap(candidate)
        XCTAssertEqual(visible.webLayers(neighbors: [page]).last?.input, target)
        XCTAssertEqual(page.webLayers(neighbors: [page]).count, 1)
        let back = input("<table><tr><td>Previous</td></tr></table>" + link)
        let earlier = await ReaderPage.youtubeLookahead(back, cache: cache)
        let previous = try XCTUnwrap(earlier)
        XCTAssertEqual(visible.webLayers(neighbors: [page, previous]).map(\.input), [target, back])
        XCTAssertEqual(previous.webLayers(neighbors: [page, previous]).map(\.input), [back, target])
        let again = await ReaderPage.prepare(current, cache: cache)
        XCTAssertTrue(again.reusedBody)
    }

    func testVideoControlsCacheOnPlayAndRecoverCachedFailures() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""

        const handlers = {}, messages = [];
        let loads = 0, plays = 0, pauses = 0;
        const video = {tagName:'VIDEO', dataset:{}, src:'reader-media://cached', currentSrc:'reader-media://cached', nextElementSibling:null,
          remote:'https://example.org/movie.mp4', getAttribute(){return this.remote}, removeAttribute(){this.remote=null},
          load(){loads++}, play(){plays++; return Promise.resolve()}, pause(){pauses++},
          insertAdjacentElement(_,button){this.nextElementSibling=button}};
        const document = {addEventListener(name,fn){handlers[name]=fn}, querySelectorAll(){return [video]},
          createElement(){return {setAttribute(){},matches(){return true},addEventListener(_,fn){this.click=fn},remove(){video.nextElementSibling=null}}}};
        const window = {addEventListener(name,fn){handlers[name]=fn},webkit:{messageHandlers:{cacheVideo:{postMessage(value){messages.push(value)}}}}};
        """)
        context.evaluateScript(ReaderPresentation.videoPlayback)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("loads + plays + messages.length")?.toInt32(), 0)
        context.evaluateScript("handlers.play({target:video}); handlers.error({target:video});")
        XCTAssertEqual(context.evaluateScript("messages.length")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("video.src")?.toString(), "https://example.org/movie.mp4")
        XCTAssertEqual(context.evaluateScript("loads")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("plays")?.toInt32(), 1)
        context.evaluateScript("handlers.error({target:video}); video.nextElementSibling.click(); handlers.pagehide();")
        XCTAssertEqual(context.evaluateScript("loads")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("plays")?.toInt32(), 2)
        XCTAssertEqual(context.evaluateScript("pauses")?.toInt32(), 1)
        XCTAssertNil(context.exception)
    }

    @MainActor func testPreviewFitsOnOpenAndLimitsPanToZoomedPhoto() {
        let viewport = CGSize(width: 300, height: 600)
        let layout = PhotoLayout(image: CGSize(width: 1200, height: 600), viewport: viewport)
        XCTAssertEqual(layout.size, CGSize(width: 300, height: 150))
        XCTAssertGreaterThanOrEqual(layout.maximumZoom, 4)

        let clip = PhotoClipView(frame: CGRect(origin: .zero, size: viewport))
        clip.documentView = NSView(frame: CGRect(origin: .zero, size: layout.size))
        let swipe = CGRect(x: 500, y: -500, width: 300, height: 600)
        XCTAssertEqual(clip.constrainBoundsRect(swipe).origin, CGPoint(x: 0, y: -225))

        // At 3x the visible rectangle spans a third of each original dimension.
        let zoom = CGRect(x: 500, y: -500, width: 100, height: 200)
        clip.bounds = zoom
        XCTAssertEqual(clip.constrainBoundsRect(zoom).origin, CGPoint(x: 200, y: -25))
        let pan = CGRect(x: 125, y: 500, width: 100, height: 200)
        XCTAssertEqual(clip.constrainBoundsRect(pan).origin, CGPoint(x: 125, y: -25))
        clip.bounds = swipe
        XCTAssertEqual(clip.constrainBoundsRect(swipe).origin, CGPoint(x: 0, y: -225))
    }

    func testPreviewCanZoomToOriginalPixelsAfterRotation() {
        let image = CGSize(width: 6000, height: 12000)
        let portrait = PhotoLayout(image: image, viewport: CGSize(width: 300, height: 600))
        XCTAssertEqual(portrait.size, CGSize(width: 300, height: 600))
        XCTAssertEqual(portrait.maximumZoom, 20)
        let landscape = PhotoLayout(image: image, viewport: CGSize(width: 600, height: 300))
        XCTAssertEqual(landscape.size, CGSize(width: 150, height: 300))
        XCTAssertEqual(landscape.maximumZoom, 40)
    }

    @MainActor func testLinksStayInsideExceptOriginalAndScrollRestores() async throws {
        let ready = expectation(description: "Navigation script loaded")
        let links = expectation(description: "Both links intercepted")
        links.expectedFulfillmentCount = 2
        let observer = NavigationObserver(ready: ready, links: links)
        let config = WKWebViewConfiguration()
        for name in ["readerReady", "readerLink", "readerScroll"] {
            config.userContentController.add(observer, contentWorld: .defaultClient, name: name)
        }
        let script = ReaderPresentation.navigation(initialOffset: 420) + "\nwindow.webkit.messageHandlers.readerReady.postMessage('ready');"
        config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let web = WKWebView(frame: window.contentLayoutRect, configuration: config)
        window.contentView = web; window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        web.loadHTMLString("<html data-reader-key='story'><body style='height:4000px'><a id='internal' href='https://publisher.example/linked' target='_blank'>Linked</a><a id='original' href='https://publisher.example/root' data-reader-original-link>Original article</a></body></html>", baseURL: URL(string: "https://publisher.example/root"))
        await fulfillment(of: [ready], timeout: 20)
        var offset: Double = 0
        for _ in 0..<20 {
            offset = (try await web.evaluateJavaScript("window.scrollY") as? Double) ?? 0
            if abs(offset - 420) < 1 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(offset, 420, accuracy: 1)
        _ = try await web.evaluateJavaScript("document.getElementById('internal').click(); document.getElementById('original').click();")
        await fulfillment(of: [links], timeout: 10)
        XCTAssertEqual(observer.destinations, ["https://publisher.example/linked", "https://publisher.example/root"])
        XCTAssertEqual(observer.external, [false, true])
    }

    @MainActor func testScrollBurstReportsLatestOffsetAndLinkFlushesPendingOffset() async throws {
        let ready = expectation(description: "Navigation script loaded")
        let link = expectation(description: "Link intercepted")
        let scroll = expectation(description: "Coalesced offset reported")
        let observer = NavigationObserver(ready: ready, links: link)
        observer.scroll = scroll
        let config = WKWebViewConfiguration()
        for name in ["readerReady", "readerLink", "readerScroll"] {
            config.userContentController.add(observer, contentWorld: .defaultClient, name: name)
        }
        let script = ReaderPresentation.navigation(initialOffset: 0) + "\nwindow.webkit.messageHandlers.readerReady.postMessage('ready');"
        config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let web = WKWebView(frame: window.contentLayoutRect, configuration: config)
        window.contentView = web; window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        web.loadHTMLString("<html data-reader-key='visit'><body style='height:4000px'><a id='link' href='https://publisher.example/linked'>Linked</a></body></html>", baseURL: nil)
        await fulfillment(of: [ready], timeout: 20)
        _ = try await web.evaluateJavaScript("for (let y = 10; y <= 200; y += 10) { window.scrollTo(0, y); window.dispatchEvent(new Event('scroll')); }")
        await fulfillment(of: [scroll], timeout: 10)
        XCTAssertEqual(observer.offsets, [200])
        observer.scroll = nil
        _ = try await web.evaluateJavaScript("window.scrollTo(0, 350); window.dispatchEvent(new Event('scroll')); document.getElementById('link').click();")
        await fulfillment(of: [link], timeout: 10)
        XCTAssertEqual(observer.offsets, [200, 350])
        XCTAssertEqual(observer.scrollKeys, ["visit", "visit"])
        XCTAssertEqual(observer.flushedOffsets, [350])
    }

    @MainActor func testLocalArticleReachesLayoutWhileImageRequestStalls() async throws {
        let cache = MediaCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let subscription = Subscription(name: "Example", address: "https://example.org/feed", kind: "rss")
        let item = RemoteArticle(id: "saved", title: "Saved article", url: "https://example.org/story", text: "", published: Date())
        let record = Article(item: item, subscription: subscription)
        record.key = "saved"
        let content = CachedArticle(text: "", html: "<table><tr><td>Saved article text</td></tr></table><a href='https://example.org/related'><img width='80' height='80' src='https://example.org/photo.jpg'></a>", feedHTML: "")
        let document = ReaderDocument(ArticleLink(record, hiddenText: ""), content: content)
        let input = ReaderPage.Input(article: document, hiddenText: "", palette: .saved(), version: 0)
        let page = await ReaderPage.prepare(input, cache: cache)
        guard case .web(let html) = page.content else { return XCTFail("Expected table fallback") }
        XCTAssertEqual(page.input, input)
        XCTAssertTrue(html.contains(ReaderAppearance.stylesheet(input.palette)))
        XCTAssertTrue(html.contains("data-reader-src="))
        XCTAssertFalse(html.contains(" src=\"reader-media:"))
        let ready = expectation(description: "Article reached its presentation frame")
        let requested = expectation(description: "Deferred image requested")
        let observer = PageObserver(ready: ready, requested: requested)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(observer, forURLScheme: "reader-image")
        for name in ["readerReady", "readerPreview", "readerLink", "readerScroll"] {
            config.userContentController.add(observer, contentWorld: .defaultClient, name: name)
        }
        let script = ReaderPresentation.navigation(initialOffset: 0) + "\n" + ReaderPresentation.afterFirstFrame
        config.userContentController.addUserScript(WKUserScript(source: script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let start = ProcessInfo.processInfo.systemUptime
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = WKWebView(frame: window.contentLayoutRect, configuration: config)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        view.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [ready, requested], timeout: 30)
        observer.preview = expectation(description: "Preview requested independently of enclosing link")
        _ = try await view.evaluateJavaScript("document.querySelector('.reader-photo button').click()")
        if let preview = observer.preview { await fulfillment(of: [preview], timeout: 5) }
        let text = try await view.evaluateJavaScript("document.querySelector('article').innerText")
        XCTAssertEqual((text as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "Saved article text")
        if let frame = observer.readyTime {
            print("Reader test: WebKit creation to article frame with stalled image = \(Int((frame - start) * 1000)) ms")
        }
    }
}

@MainActor private final class PageObserver: NSObject, WKScriptMessageHandler, WKURLSchemeHandler {
    let ready: XCTestExpectation
    let requested: XCTestExpectation
    var readyTime: TimeInterval?
    var preview: XCTestExpectation?
    init(ready: XCTestExpectation, requested: XCTestExpectation) {
        self.ready = ready
        self.requested = requested
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "readerScroll" { return }
        if message.name == "readerLink" { return XCTFail("Preview followed the image link") }
        if message.name == "readerPreview" {
            let data = message.body as? [String: String]
            XCTAssertEqual(data?["key"], "saved")
            let source = data?["src"].flatMap { URL(string: $0) }.flatMap(MediaRequest.displayImageRequest)
            XCTAssertEqual(source?.url.absoluteString, "https://example.org/photo.jpg")
            preview?.fulfill()
            return
        }
        XCTAssertEqual(message.body as? String, "saved")
        readyTime = ProcessInfo.processInfo.systemUptime
        ready.fulfill()
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request.url.flatMap(MediaRequest.displayImageRequest)
        XCTAssertEqual(request?.url.absoluteString, "https://example.org/photo.jpg")
        XCTAssertGreaterThan(request?.width ?? 0, 0)
        // Deliberately leave the image pending throughout the assertion.
        requested.fulfill()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

@MainActor private final class NavigationObserver: NSObject, WKScriptMessageHandler {
    let ready: XCTestExpectation
    let links: XCTestExpectation
    var destinations: [String] = []
    var external: [Bool] = []
    var scroll: XCTestExpectation?
    var offsets: [Double] = []
    var scrollKeys: [String] = []
    var flushedOffsets: [Double] = []
    init(ready: XCTestExpectation, links: XCTestExpectation) { self.ready = ready; self.links = links }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "readerReady" { ready.fulfill() }
        if message.name == "readerScroll", let value = message.body as? [String: Any],
           let key = value["key"] as? String, let offset = value["offset"] as? Double {
            offsets.append(offset)
            scrollKeys.append(key)
            if value["flush"] as? Bool == true { flushedOffsets.append(offset) }
            scroll?.fulfill()
        }
        if message.name == "readerLink", let value = message.body as? [String: Any] {
            destinations.append(value["url"] as? String ?? "")
            external.append(value["external"] as? Bool ?? false)
            links.fulfill()
        }
    }
}
