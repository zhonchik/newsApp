import SwiftUI
import WebKit

/// A persistent reader document. Only generated YouTube embeds may run provider scripts.
struct ArticleWebView {
    @Environment(\.colorScheme) private var colorScheme
    let launchPage: ReaderPage?
    let article: ReaderDocument?
    let hiddenText: String
    let renderVersion: Int
    let onDisplay: () -> Void
    let onFailure: (String) -> Void
    let reload: () async -> Void
    let move: (Int) -> Void
    var initialOffset: Double = 0
    var onScroll: (Double, Bool) -> Void = { _, _ in }
    var openLink: (URL) -> Void = { _ in }
    var previewImage: (ImagePreviewRequest) -> Void = { _ in }

    var warming = false

    @AppStorage("lightText") private var lightText = "#202020"
    @AppStorage("lightBackground") private var lightBackground = "#FFFFFF"
    @AppStorage("darkText") private var darkText = "#DEDCD8"
    @AppStorage("darkBackground") private var darkBackground = "#181818"

    @MainActor func makeCoordinator() -> Coordinator { Coordinator(move: move, reload: reload, onDisplay: onDisplay, onFailure: onFailure) }
    @MainActor func makeWebView(_ coordinator: Coordinator) -> ReaderWebView {
        LaunchMetrics.mark("Reader WebKit creation started")
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = true
        // The parent CSP blocks scripts; only the allowlisted YouTube frame runs JS.
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.websiteDataStore = .default()
        let mediaHandler = MediaSchemeHandler()
        config.setURLSchemeHandler(mediaHandler, forURLScheme: "reader-media")
        config.setURLSchemeHandler(mediaHandler, forURLScheme: "reader-image")
        // Isolated app script: publisher scripts remain blocked by the document CSP.
        coordinator.initialOffset = initialOffset; coordinator.onScroll = onScroll; coordinator.openLink = openLink
        coordinator.previewImage = previewImage
        for name in ["readerWarm", "readerScroll", "readerLink", "readerPreview"] {
            config.userContentController.add(coordinator, contentWorld: .defaultClient, name: name)
        }
        config.userContentController.add(coordinator, contentWorld: .defaultClient, name: "cacheVideo")
        config.userContentController.add(coordinator, contentWorld: .defaultClient, name: "readerRefresh")
        config.userContentController.add(coordinator, contentWorld: .defaultClient, name: "readerReady")
        #if os(iOS)
        if !warming { ReaderAudio.preparePlayback() }
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        #endif
        let webView = ReaderWebView(frame: .zero, configuration: config)
        #if DEBUG
        YouTubeTrace.install(on: webView)
        #endif
        webView.navigationDelegate = coordinator
        applyBackground(webView)
        webView.move = move
        #if os(iOS)
        webView.scrollView.alwaysBounceVertical = true
        let refresh = UIRefreshControl()
        refresh.addTarget(coordinator, action: #selector(Coordinator.pullToRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.scrollView.scrollIndicatorInsets = .zero
        let gesture = ReaderNavigationPan(target: coordinator, action: #selector(Coordinator.panArticle(_:)))
        gesture.maximumNumberOfTouches = 1
        gesture.cancelsTouchesInView = false
        gesture.delegate = coordinator
        webView.addGestureRecognizer(gesture)
        #endif
        LaunchMetrics.mark("Reader WebKit created")
        return webView
    }
    @MainActor func update(_ webView: ReaderWebView, coordinator: Coordinator) {
        coordinator.initialOffset = initialOffset; coordinator.onScroll = onScroll; coordinator.openLink = openLink
        coordinator.previewImage = previewImage
        coordinator.move = move; coordinator.reload = reload; coordinator.onDisplay = onDisplay; coordinator.onFailure = onFailure; webView.move = move
        applyBackground(webView)
        guard let article else { return }
        let palette = ReaderPalette(lightText: lightText, lightBackground: lightBackground, darkText: darkText, darkBackground: darkBackground)
        let input = ReaderPage.Input(article: article, hiddenText: hiddenText, palette: palette, version: renderVersion)
        #if os(iOS)
        if coordinator.warming && !warming { ReaderAudio.preparePlayback() }
        #endif
        #if DEBUG
        if coordinator.warming && !warming { YouTubeTrace.mark(webView, "web promotion") }
        #endif
        coordinator.warming = warming
        guard coordinator.input != input else {
            coordinator.activateIfNeeded(webView)
            return
        }
        coordinator.input = input
        coordinator.renderTask?.cancel()
        if let launchPage, launchPage.input == input {
            coordinator.show(launchPage, in: webView)
            return
        }
        coordinator.renderTask = Task { @MainActor [weak webView, weak coordinator] in
            let page = await ReaderPage.prepare(input)
            guard !Task.isCancelled, let webView, let coordinator, coordinator.input == input else { return }
            coordinator.show(page, in: webView)
        }
    }
    @MainActor private func applyBackground(_ webView: ReaderWebView) {
        let hex = ReaderPalette.valid(colorScheme == .dark ? darkBackground : lightBackground, fallback: colorScheme == .dark ? "#181818" : "#FFFFFF")
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        #if os(iOS)
        let color = UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
        webView.isOpaque = false
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
        webView.underPageBackgroundColor = color
        #else
        webView.underPageBackgroundColor = NSColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
        #endif
    }
    @MainActor class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var initialOffset: Double = 0
        var onScroll: (Double, Bool) -> Void = { _, _ in }
        var openLink: (URL) -> Void = { _ in }
        var previewImage: (ImagePreviewRequest) -> Void = { _ in }
        var move: (Int) -> Void
        var reload: () async -> Void
        var onDisplay: () -> Void
        var onFailure: (String) -> Void
        var lastHTML = ""
        var recoveries = 0
        private var refreshing = false
        private var loadTimeout: Task<Void, Never>?
        private var activeNavigation: WKNavigation?
        var input: ReaderPage.Input?
        var warming = false
        private var awaitingActivation = false
        func activateIfNeeded(_ webView: WKWebView) {
            guard awaitingActivation, !warming else { return }
            awaitingActivation = false
            let navigation = activeNavigation
            webView.evaluateJavaScript(ReaderPresentation.afterFirstFrame, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, navigation === self.activeNavigation else { return }
                if case .failure = result { self.recover(webView) }
            }
        }
        var renderTask: Task<Void, Never>?
        deinit { renderTask?.cancel(); loadTimeout?.cancel() }
        init(move: @escaping (Int) -> Void, reload: @escaping () async -> Void, onDisplay: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
            self.move = move; self.reload = reload; self.onDisplay = onDisplay; self.onFailure = onFailure
        }
        func show(_ page: ReaderPage, in webView: ReaderWebView) {
            guard case .web(let html) = page.content else { return }
            lastHTML = html
            recoveries = 0
            load(html, in: webView)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard navigation === activeNavigation else { return }
            LaunchMetrics.mark("Article provisional navigation started")
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard navigation === activeNavigation else { return }
            LaunchMetrics.mark("Article navigation committed")
        }
        func load(_ html: String, in webView: ReaderWebView) {
            LaunchMetrics.mark("Article navigation started")
            let controller = webView.configuration.userContentController
            controller.removeAllUserScripts()
            #if DEBUG
            controller.addUserScript(YouTubeTrace.frameScript)
            if warming { YouTubeTrace.mark(webView, "web warm start") }
            #endif
            awaitingActivation = false
            if warming {
                controller.addUserScript(WKUserScript(source: ReaderPresentation.cueListener,
                    injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
            }
            let setup = warming ? ReaderPresentation.warmPlayer : ReaderPresentation.afterFirstFrame
            let script = ReaderPresentation.navigation(initialOffset: initialOffset) + "\n" + setup + "\n" + Self.playbackScript
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            activeNavigation = webView.loadHTMLString(html, baseURL: ReaderPresentation.embedBaseURL)
            LaunchMetrics.mark("Article navigation submitted")
            loadTimeout?.cancel()
            loadTimeout = Task { @MainActor [weak self, weak webView] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, let webView else { return }
                LaunchMetrics.mark("15-second WebKit recovery timer fired")
                self.recover(webView)
            }
        }
        private static let playbackScript = """
            \(ReaderPresentation.videoPlayback)
            let pull = 0, lastWheel = 0;
            document.addEventListener('wheel', function(event) {
              if (Date.now() - lastWheel > 400) pull = 0;
              lastWheel = Date.now();
              if (window.scrollY <= 0 && event.deltaY < 0) {
                pull -= event.deltaY;
                if (pull > 160) { pull = 0; flushScroll(); window.webkit.messageHandlers.readerRefresh.postMessage('refresh'); }
              } else { pull = 0; }
            }, {passive:true});
            """
        // Confirm actual layout before recording the first readable article.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === activeNavigation else { return }
            // Confirm usable layout if WebKit throttles animation-frame callbacks.
            webView.evaluateJavaScript("document.readyState === 'complete' && !!document.body && document.body.getBoundingClientRect().height > 0", in: nil, in: .defaultClient) { [weak self] result in
                guard let self, navigation === self.activeNavigation else { return }
                if case .success(let value) = result, value as? Bool == true {
                    self.loadTimeout?.cancel()
                    self.onDisplay()
                }
            }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if activeNavigation != nil { recover(webView) } }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === activeNavigation, (error as NSError).code != NSURLErrorCancelled { recover(webView) }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === activeNavigation, (error as NSError).code != NSURLErrorCancelled { recover(webView) }
        }
        private func recover(_ view: WKWebView) {
            guard let view = view as? ReaderWebView else { return }
            loadTimeout?.cancel()
            if recoveries == 0, !lastHTML.isEmpty {
                recoveries += 1
                load(lastHTML, in: view)
            } else {
                onFailure("The article could not be displayed. Please try again.")
                // An actionable error instead of an indefinitely blank reader.
                view.loadHTMLString("<html><meta name='color-scheme' content='light dark'><body><p>The reader could not display this article. Pull down to reload it, or switch articles and try again.</p></body></html>", baseURL: nil)
            }
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if message.name == "readerWarm", let key = message.body as? String,
               key == input?.article.key, let view = message.webView {
                loadTimeout?.cancel()
                awaitingActivation = true
                activateIfNeeded(view)
            } else if message.name == "readerScroll", let value = message.body as? [String: Any],
               let key = value["key"] as? String, key == input?.article.key,
               let offset = value["offset"] as? Double {
                onScroll(offset, value["flush"] as? Bool == true)
            } else if message.name == "readerPreview", let value = message.body as? [String: String],
                      let key = value["key"], key == input?.article.key,
                      let raw = value["src"], let source = URL(string: raw),
                      let request = MediaRequest.displayImageRequest(source) {
                previewImage(ImagePreviewRequest(url: request.url, width: request.width, alt: value["alt"] ?? ""))
            } else if message.name == "readerLink", let value = message.body as? [String: Any],
                      let raw = value["url"] as? String, let url = URL(string: raw),
                      ["https", "http"].contains(url.scheme ?? "") {
                if value["external"] as? Bool == true {
                    #if os(iOS)
                    UIApplication.shared.open(url)
                    #else
                    NSWorkspace.shared.open(url)
                    #endif
                } else { openLink(url) }
            } else if message.name == "readerReady", let key = message.body as? String, key == input?.article.key {
                loadTimeout?.cancel()
                onDisplay()
            } else if message.name == "cacheVideo", let raw = message.body as? String, let url = URL(string: raw), url.scheme == "https" {
                Task { _ = try? await MediaCache.shared.entry(for: url) }
            } else if message.name == "readerRefresh" { Task { await refresh() } }
        }
        private func refresh() async {
            guard !refreshing else { return }
            refreshing = true
            await reload()
            refreshing = false
        }
        #if os(iOS)
        @objc func pullToRefresh(_ control: UIRefreshControl) {
            Task { await refresh(); control.endRefreshing() }
        }
        #endif
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Allow provider navigation inside the embedded player only.
            if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
            guard action.navigationType == .linkActivated else { decisionHandler(.allow); return }
            if let url = action.request.url { openLink(url) }
            decisionHandler(.cancel)
        }
        #if os(iOS)
        @objc func panArticle(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .ended, let webView = gesture.view as? WKWebView,
                  webView.fullscreenState == .notInFullscreen else { return }
            let delta = gesture.translation(in: webView)
            guard let direction = ReaderSwipe.direction(horizontal: Double(delta.x), vertical: Double(delta.y)) else { return }
            let end = gesture.location(in: webView)
            let x = Double(end.x - delta.x), y = Double(end.y - delta.y)
            guard x.isFinite, y.isFinite else { return }
            let expectedInput = input
            // Native media controls may not be UIControls in the WK view tree.
            // Reserve the video's lower control strip for seeking/volume drags.
            let script = """
            (() => {
              if (document.fullscreenElement) return false;
              const x = \(x), y = \(y);
              const target = document.elementFromPoint(x, y);
              if (target && target.closest('input, button, select, textarea, [role="slider"]')) return false;
              return !Array.from(document.querySelectorAll('video')).some(video => {
                const r = video.getBoundingClientRect();
                return video.controls && x >= r.left && x <= r.right &&
                  y >= Math.max(r.top, r.bottom - 64) && y <= r.bottom;
              });
            })()
            """
            webView.evaluateJavaScript(script) { [weak self, weak webView] result, _ in
                guard let self, let webView, self.input == expectedInput,
                      webView.window != nil, webView.fullscreenState == .notInFullscreen,
                      result as? Bool == true else { return }
                self.move(direction)
            }
        }
        #endif
    }
}

final class ReaderWebView: WKWebView {
    var move: ((Int) -> Void)?
    #if os(macOS)
    override func swipe(with event: NSEvent) {
        if event.deltaX != 0 { move?(event.deltaX < 0 ? 1 : -1) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 124 { move?(1) }
        else if event.keyCode == 123 { move?(-1) }
        else { super.keyDown(with: event) }
    }
    #endif
}
#if os(iOS)
extension ArticleWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderWebView { makeWebView(context.coordinator) }
    func updateUIView(_ view: ReaderWebView, context: Context) { update(view, coordinator: context.coordinator) }
}
/// Observe horizontal movement without cancelling WebKit scrolling or media gestures.
private final class ReaderNavigationPan: UIPanGestureRecognizer {
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

extension ArticleWebView.Coordinator: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? ReaderNavigationPan,
              let webView = pan.view as? WKWebView else { return true }
        let delta = pan.translation(in: webView)
        return webView.fullscreenState == .notInFullscreen && abs(delta.x) > abs(delta.y) * 2
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view, current !== gestureRecognizer.view {
            if current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}
#else
extension ArticleWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> ReaderWebView { makeWebView(context.coordinator) }
    func updateNSView(_ view: ReaderWebView, context: Context) { update(view, coordinator: context.coordinator) }
}
#endif
