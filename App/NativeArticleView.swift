#if SWIFT_PACKAGE
import ReaderContent
#endif
import SwiftUI
import AVKit
import Combine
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
        case .video(let url, let poster, let aspectRatio):
            ArticleVideo(url: url, poster: poster, declaredAspectRatio: aspectRatio, pixelWidth: imageWidth, cache: cache).id(url)
        case .youtube(let id):
            YouTubeBlock(id: id, pixelWidth: imageWidth, cache: cache).id(id)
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
    var onAspectRatio: (Double) -> Void = { _ in }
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
        .onChange(of: bitmap.map { Double($0.width) / Double($0.height) }) { _, ratio in
            if let ratio, ratio.isFinite, ratio > 0 { onAspectRatio(ratio) }
        }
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

private struct ArticleVideo: View {
    let url: URL
    let poster: URL?
    let declaredAspectRatio: Double?
    let pixelWidth: Int
    var cache = MediaCache.shared
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var fullscreen = false
    @State private var startedPlayer: AVPlayer?
    @State private var usingCachedFile = false
    @State private var playbackFailed = false
    @State private var playbackAspectRatio: Double?
    @State private var posterAspectRatio: Double?
    private var aspectRatio: Double {
        playbackAspectRatio ?? declaredAspectRatio ?? posterAspectRatio ?? 16 / 9
    }
    var body: some View {
        Group {
            if let player, let item = player.currentItem {
                ArticleVideoPlayer(player: player, fullscreenChanged: { fullscreen = $0 })
                    .onAppear {
                        guard startedPlayer !== player else { return }
                        startedPlayer = player
                        player.play()
                    }
                    .onReceive(item.publisher(for: \.status)) { status in
                        guard status == .failed else { return }
                        if usingCachedFile {
                            usingCachedFile = false
                            self.player = AVPlayer(url: url)
                            self.player?.play()
                        } else {
                            player.pause()
                            self.player = nil
                            playing = false
                            playbackFailed = true
                        }
                    }
                    .onReceive(item.publisher(for: \.presentationSize).receive(on: DispatchQueue.main)) { size in
                        guard size.width > 0, size.height > 0 else { return }
                        let ratio = Double(size.width / size.height)
                        guard ratio.isFinite, ratio > 0, ratio != playbackAspectRatio else { return }
                        playbackAspectRatio = ratio
                    }
            }
            else {
                Button { playbackFailed = false; playing = true } label: {
                    ZStack {
                        Color.black
                        if let poster {
                            ArticlePhoto(url: poster, alt: "Video poster", aspectRatio: aspectRatio,
                                         pixelWidth: pixelWidth, cache: cache,
                                         onAspectRatio: { posterAspectRatio = $0 })
                                .id(poster)
                        }
                        Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                    }
                }.buttonStyle(.plain).accessibilityLabel(playbackFailed ? "Retry video" : "Play video")
                .highPriorityGesture(DragGesture(minimumDistance: 10))
                if playbackFailed {
                    Text("Video could not play. Retry or reload the article to refresh its media link.")
                        .font(.caption)
                    Link("Open original video", destination: url)
                }
            }
        }.aspectRatio(aspectRatio, contentMode: .fit)
        .onChange(of: poster) { _, _ in posterAspectRatio = nil }
        .task(id: playing) {
            guard playing else { return }
            let local = await cache.cachedFile(for: url)
            guard !Task.isCancelled else { return }
            ReaderAudio.preparePlayback(activate: true)
            usingCachedFile = local != nil
            let video = AVPlayer(url: local ?? url)
            player = video
            if local == nil { _ = try? await cache.entry(for: url) }
        }
        .onDisappear { if !fullscreen { player?.pause() } }
    }
}

/// Native AVKit controls include fullscreen presentation and reuse the inline player.
#if os(iOS)
private struct ArticleVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var fullscreenChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(fullscreenChanged: fullscreenChanged) }
    func makeUIViewController(context: Context) -> InlineController {
        let host = InlineController()
        host.video.player = player
        host.video.showsPlaybackControls = true
        host.video.videoGravity = .resizeAspect
        host.video.delegate = context.coordinator
        context.coordinator.host = host
        return host
    }
    func updateUIViewController(_ host: InlineController, context: Context) {
        context.coordinator.fullscreenChanged = fullscreenChanged
        if host.video.player !== player { host.video.player = player }
    }
    static func dismantleUIViewController(_ host: InlineController, coordinator: Coordinator) {
        host.video.delegate = nil
        host.video.player?.pause()
        host.video.player = nil
        coordinator.host = nil
    }

    /// SwiftUI owns this stable container, while AVKit can move the child's
    /// video view into and out of its fullscreen presentation hierarchy.
    final class InlineController: UIViewController {
        let video = AVPlayerViewController()
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            addChild(video)
            restoreInlineView()
            video.didMove(toParent: self)
        }
        func restoreInlineView() {
            guard isViewLoaded else { return }
            if video.view.superview !== view {
                video.view.removeFromSuperview()
                view.addSubview(video.view)
            }
            video.view.frame = view.bounds
            video.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            video.view.isHidden = false
            view.setNeedsLayout()
        }
    }
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        weak var host: InlineController?
        var fullscreenChanged: (Bool) -> Void
        init(fullscreenChanged: @escaping (Bool) -> Void) { self.fullscreenChanged = fullscreenChanged }
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            fullscreenChanged(true)
            coordinator.animate(alongsideTransition: nil) { context in
                if context.isCancelled {
                    self.host?.restoreInlineView()
                    self.fullscreenChanged(false)
                }
            }
        }
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            coordinator.animate(alongsideTransition: nil) { context in
                guard !context.isCancelled else { return }
                self.host?.restoreInlineView()
                self.fullscreenChanged(false)
            }
        }
    }
}
#else
private struct ArticleVideoPlayer: NSViewRepresentable {
    let player: AVPlayer
    var fullscreenChanged: (Bool) -> Void
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
#endif

private struct YouTubeBlock: View {
    let id: String
    let pixelWidth: Int
    var cache = MediaCache.shared
    @State private var showing = false
    var body: some View {
        Group {
            if showing { EmbeddedYouTube(id: id) }
            else {
                Button { showing = true } label: {
                    Color.black.overlay {
                        if let thumbnail = VideoPreview.youtubeThumbnailURL(for: id) {
                            ArticlePhoto(url: thumbnail, alt: "YouTube video preview",
                                         pixelWidth: pixelWidth, cache: cache)
                        }
                        Image(systemName: "play.circle.fill")
                            .font(.largeTitle).foregroundStyle(.white)
                            .shadow(radius: 3)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open YouTube player")
                .highPriorityGesture(DragGesture(minimumDistance: 10))
            }
        }.frame(maxWidth: .infinity).aspectRatio(16/9, contentMode: .fit)
    }
}

private struct EmbeddedYouTube {
    let id: String
    func makePlayer() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = true
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: config)
        // id was validated by VideoPreview.youtubeID during parsing.
        let html = """
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; frame-src https://www.youtube-nocookie.com">
        <style>*{margin:0}iframe{width:100vw;height:100vh;border:0}</style>
        <iframe src="https://www.youtube-nocookie.com/embed/\(id)?playsinline=1" referrerpolicy="strict-origin-when-cross-origin" allow="encrypted-media; fullscreen; picture-in-picture" allowfullscreen></iframe>
        """
        view.loadHTMLString(html, baseURL: URL(string: "https://com.currentreader.current/"))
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
