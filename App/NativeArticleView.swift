#if SWIFT_PACKAGE
import ReaderContent
#endif
import SwiftUI
import AVKit
import WebKit
import CoreText

struct NativeArticleView: View {
    let content: NativeArticleBody
    let article: ReaderDocument
    let palette: ReaderPalette
    let onDisplay: () -> Void
    let reload: () async -> Void
    let move: (Int) -> Void
    var displayTitle: String? = nil
    let displayText: [Int: AttributedString]
    var imageRatios: [URL: Double] = [:]
    var initialOffset: Double = 0
    var onScroll: (Double) -> Void = { _ in }
    var openLink: (URL) -> Void = { _ in }
    var previewImage: (ImagePreviewRequest) -> Void = { _ in }
    var preparedPlayer: PreparedYouTube?
    var cache = MediaCache.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @State private var imageWidth = 0

    @Environment(\.colorSchemeContrast) private var contrast
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var bodySize = UIFont.preferredFont(
        forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
    ).pointSize
    @ScaledMetric(relativeTo: .caption) private var captionSize = UIFont.preferredFont(
        forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
    ).pointSize
    #else
    private var bodySize: CGFloat { NSFont.preferredFont(forTextStyle: .body, options: [:]).pointSize }
    private var captionSize: CGFloat { NSFont.preferredFont(forTextStyle: .caption1, options: [:]).pointSize }
    #endif

    private var typography: (body: Font, caption: Font, regular: Font, lineSpacing: CGFloat) {
        let baseSize = bodySize
        let size = baseSize * ReaderAppearance.bodyScale
        let weight = ReaderAppearance.bodyWeight(dark: scheme == .dark, increasedContrast: contrast == .increased)
        let typeface = ReaderAppearance.regularTypeface(size: size, weight: weight)
        let naturalHeight = CTFontGetAscent(typeface) + CTFontGetDescent(typeface) + CTFontGetLeading(typeface)
        return (Font(typeface), Font(ReaderAppearance.regularTypeface(size: captionSize, weight: weight)),
                Font(ReaderAppearance.regularTypeface(size: baseSize, weight: weight)),
                max(0, size * ReaderAppearance.lineHeight - naturalHeight))
    }

    private var ink: Color {
        color(scheme == .dark ? palette.darkText : palette.lightText, fallback: scheme == .dark ? "#DEDCD8" : "#202020")
    }

    private func color(_ value: String, fallback: String) -> Color {
        let rgb = UInt32(ReaderPalette.valid(value, fallback: fallback).dropFirst(), radix: 16) ?? 0
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
    var body: some View {
        let typography = self.typography
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(article.source) · \(article.published.formatted(date: .abbreviated, time: .shortened))")
                    .font(typography.caption)
                if !ContentRules.isTelegram(article.url) {
                    Text(displayTitle ?? article.title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(content.blocks.indices, id: \.self) { index in
                    block(content.blocks[index], index: index, bodyFont: typography.body, captionFont: typography.caption,
                          lineSpacing: typography.lineSpacing)
                }
                if let url = URL(string: article.url) { Link(destination: url) { Text("Original article").underline() }
                    .environment(\.openURL, OpenURLAction { .systemAction($0) }) }
            }
            .font(typography.regular)
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 24).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(ReaderScrollView(initialOffset: initialOffset, onScroll: onScroll))
            .background { GeometryReader { _ in Color.clear.onAppear { onDisplay() } } }
        }
        .onGeometryChange(for: Int.self) { geometry in
            MediaCache.imageWidth(Double(min(680, geometry.size.width - 48) * displayScale))
        } action: { imageWidth = $0 }
        .environment(\.openURL, OpenURLAction { url in openLink(url); return .handled })
        .foregroundStyle(ink)
        .tint(ink)
        .background(color(scheme == .dark ? palette.darkBackground : palette.lightBackground, fallback: scheme == .dark ? "#181818" : "#FFFFFF"))
        .refreshable { await reload() }
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { value in
            let delta = value.translation
            if abs(delta.width) > max(70, abs(delta.height) * 2) { move(delta.width < 0 ? 1 : -1) }
        })
        #if os(macOS)
        .focusable()
        .onMoveCommand { direction in
            if direction == .left { move(-1) }
            if direction == .right { move(1) }
        }
        .contextMenu { Button("Reload article") { Task { await reload() } } }
        #endif
    }

    @ViewBuilder private func block(_ block: NativeArticleBody.Block, index: Int, bodyFont: Font, captionFont: Font, lineSpacing: CGFloat) -> some View {
        switch block {
        case .text(let style, _):
            let font: Font = switch style {
            case .heading: .title2.bold()
            case .subheading: .headline
            case .caption: captionFont
            case .paragraph, .quote: bodyFont
            }
            Text(displayText[index] ?? AttributedString()).font(font).textSelection(.enabled)
                .lineSpacing(style == .paragraph || style == .quote ? lineSpacing : 5)
                .padding(.leading, style == .quote ? 12 : 0)
                .overlay(alignment: .leading) { if style == .quote { Rectangle().fill(.tint).frame(width: 3) } }
                .accessibilityAddTraits(style == .heading || style == .subheading ? .isHeader : [])
        case .image(let url, let alt, let link, let original):
            let photo = ArticlePhoto(url: url, alt: alt, originalSize: original,
                                     aspectRatio: imageRatios[url] ?? 16 / 9, pixelWidth: imageWidth, cache: cache)
            Group {
                if let link { Link(destination: link) { photo } }
                else { photo }
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    previewImage(ImagePreviewRequest(url: url, width: imageWidth, alt: alt))
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white).background(.black.opacity(0.65), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview image")
                .help("Preview image")
                .padding(6)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        case .youtube(let id):
            YouTubeBlock(preparedPlayer: preparedPlayer, id: id).id(id)
        }
    }


}

private struct ArticlePhoto: View {
    let url: URL
    let alt: String
    var originalSize = false
    var aspectRatio: Double = 16 / 9
    let pixelWidth: Int
    var cache = MediaCache.shared
    @State private var bitmap: CGImage?
    @State private var nearViewport = false
    @State private var loadedRequest: Request?
    @State private var failed = false
    private struct Request: Equatable {
        let url: URL
        let width: Int
    }

    var body: some View {
        Color.clear
            .aspectRatio(bitmap.map { Double($0.width) / Double($0.height) } ?? aspectRatio, contentMode: .fit)
            .overlay {
                if let bitmap {
                    Image(bitmap, scale: 1, label: Text(alt.isEmpty ? "Article image" : alt))
                        .resizable().scaledToFit()
                        .frame(maxWidth: .infinity)
                } else if failed {
                    Link(alt.isEmpty ? "Open image" : alt, destination: url)
                } else { ProgressView() }
            }
        .frame(maxWidth: bitmap.map { CGFloat($0.width) } ?? .infinity)
        .accessibilityLabel(alt.isEmpty ? "Article image" : alt)
        .onGeometryChange(for: Bool.self) { geometry in
            guard let viewport = geometry.bounds(of: .scrollView) else { return false }
            // Start slightly before the photo scrolls into view.
            let nearby = viewport.insetBy(dx: 0, dy: -128)
            return nearby.intersects(CGRect(origin: .zero, size: geometry.size))
        } action: { nearViewport = $0 }
        .task(id: nearViewport ? Request(url: url, width: pixelWidth) : nil) {
            let request = Request(url: url, width: pixelWidth)
            guard nearViewport, pixelWidth > 0, loadedRequest != request else { return }
            failed = false
            do {
                let prepared = try await cache.preparedDisplayImage(for: url, pixelWidth: pixelWidth)
                guard !Task.isCancelled else { return }
                if let image = prepared.bitmap {
                    bitmap = image
                    loadedRequest = request
                    return
                }
                let image = await prepared.entry.decodedImage()
                guard !Task.isCancelled else { return }
                bitmap = image; failed = image == nil
                if image != nil { loadedRequest = request }
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: url) { bitmap = nil; loadedRequest = nil }
    }
}

#if DEBUG
/// Correlate provider frame loads with handoff, without logging URLs or article IDs.
/// An iframe load event does not guarantee a thumbnail has painted.
@MainActor final class YouTubeTrace: NSObject, WKScriptMessageHandler {
    static func install(on view: WKWebView) {
        let controller = view.configuration.userContentController
        controller.add(YouTubeTrace(), contentWorld: .defaultClient, name: "readerFrameLoad")
        controller.addUserScript(frameScript)
    }

    static var frameScript: WKUserScript {
        WKUserScript(source: """
            for (const name of ['readerPlayerReady', 'readerCued', 'readerCueFallback']) {
              document.addEventListener(name, () => window.webkit.messageHandlers.readerFrameLoad.postMessage(name));
            }
            document.addEventListener('load', event => {
              const frame = event.target;
              if (frame.tagName === 'IFRAME' && frame.src.startsWith('https://www.youtube-nocookie.com/embed/')) {
                window.webkit.messageHandlers.readerFrameLoad.postMessage(performance.now());
              }
            }, true);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }

    static func mark(_ view: WKWebView, _ event: String) {
        let token = String(ObjectIdentifier(view).hashValue, radix: 16)
        NSLog("YouTubeTrace [%@] %@ loading=%d attached=%d width=%.0f", token, event,
              view.isLoading ? 1 : 0, view.window == nil ? 0 : 1, Double(view.bounds.width))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = message.webView else { return }
        if let name = message.body as? String { Self.mark(view, name); return }
        guard let ms = message.body as? Double else { return }
        Self.mark(view, "iframe load +\(Int(ms))ms")
    }
}
#endif

/// Only the matching block may adopt this player, and only once.
@MainActor final class PreparedYouTube {
    nonisolated let id: String
    private var player: WKWebView?

    init(id: String, make: (String) -> WKWebView) {
        self.id = id
        player = make(id)
    }

    convenience init(id: String, width: CGFloat) {
        let size = CGSize(width: width, height: max(200, width * 9 / 16))
        self.init(id: id) { EmbeddedYouTube(id: $0).makePlayer(size: size) }
    }

    func makeHost() -> PlayerHostView {
        let host = PlayerHostView(frame: player?.bounds ?? .zero)
        mount(in: host)
        return host
    }

    private func mount(in host: PlayerHostView) {
        guard let player else { return }
        player.frame = host.bounds
        #if os(iOS)
        player.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #else
        player.autoresizingMask = [.width, .height]
        #endif
        host.addSubview(player)
    }

    func take(for id: String) -> WKWebView? {
        guard self.id == id else { return nil }
        #if DEBUG
        if let player { YouTubeTrace.mark(player, "native reuse") }
        #endif
        player?.removeFromSuperview()
        player?.autoresizingMask = []
        defer { player = nil }
        return player
    }
}

// Keep WebKit attached to a sized window while it loads the official preview.
// SwiftUI owns the host, so adopting its child does not reuse a representable.
#if os(iOS)
typealias PlayerHostView = UIView
struct YouTubeWarmupHost: UIViewRepresentable {
    let prepared: PreparedYouTube
    func makeUIView(context: Context) -> UIView { prepared.makeHost() }
    func updateUIView(_ host: UIView, context: Context) {}
}
#else
typealias PlayerHostView = NSView
struct YouTubeWarmupHost: NSViewRepresentable {
    let prepared: PreparedYouTube
    func makeNSView(context: Context) -> NSView { prepared.makeHost() }
    func updateNSView(_ host: NSView, context: Context) {}
}
#endif

private struct YouTubeBlock: View {
    let preparedPlayer: PreparedYouTube?
    let id: String
    @State private var visible = false
    var body: some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit).frame(minWidth: 200, minHeight: 200)
            .overlay {
                if visible || preparedPlayer?.id == id {
                    EmbeddedYouTube(id: id, preparedPlayer: preparedPlayer)
                }
            }
            .onGeometryChange(for: Bool.self) { geometry in
                guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                return viewport.insetBy(dx: 0, dy: -128)
                    .intersects(CGRect(origin: .zero, size: geometry.size))
            } action: { nearby in
                if nearby { visible = true }
            }
    }
}

private struct EmbeddedYouTube {
    let id: String
    var preparedPlayer: PreparedYouTube? = nil
    @MainActor func makePlayer(size: CGSize = .zero) -> WKWebView {
        if let warmed = preparedPlayer?.take(for: id) { return warmed }
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        if size != .zero {
            let scripts = config.userContentController
            scripts.addUserScript(WKUserScript(source: ReaderPresentation.cueListener,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
            scripts.addUserScript(WKUserScript(source: ReaderPresentation.requestCue,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        let view = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        #if DEBUG
        YouTubeTrace.install(on: view)
        YouTubeTrace.mark(view, size == .zero ? "native cold start" : "native warm start")
        #endif
        // id was validated by VideoPreview.youtubeID during parsing.
        let html = """
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; frame-src https://www.youtube-nocookie.com; script-src \(size == .zero ? "'none'" : ReaderPresentation.playerScripts)">
        <style>*{margin:0}iframe,.reader-player{width:100vw;height:100vh;min-width:200px;min-height:200px;border:0}</style>
        <iframe \(size == .zero ? "src" : "data-reader-src")="https://www.youtube-nocookie.com/embed/\(id)?playsinline=1" referrerpolicy="strict-origin-when-cross-origin" allow="encrypted-media; fullscreen; picture-in-picture" allowfullscreen></iframe>
        """
        view.loadHTMLString(html, baseURL: ReaderPresentation.embedBaseURL)
        return view
    }
}
#if os(iOS)
extension EmbeddedYouTube: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makePlayer() }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
extension EmbeddedYouTube: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makePlayer() }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

/// Media playback should remain audible when the iOS silent switch is enabled.
enum ReaderAudio {
    static func preparePlayback(activate: Bool = false) {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            if activate { try session.setActive(true) }
        } catch {
            NSLog("Could not configure reader playback audio: %@", error.localizedDescription)
        }
        #endif
    }
}
