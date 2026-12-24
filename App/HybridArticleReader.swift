import SwiftUI

struct HybridArticleReader: View {
    let launchPage: ReaderPage?
    let article: ReaderDocument?
    let nextArticle: ArticleLink?
    let hiddenText: String
    let renderVersion: Int
    let onDisplay: (String) -> Void
    let onFailure: (String) -> Void
    let reload: () async -> Void
    let move: (Int) -> Void
    var scrollOffset: (String) -> Double = { _ in 0 }
    var onScroll: (String, Double, Bool) -> Void = { _, _, _ in }
    var openLink: (URL) -> Void = { _ in }
    var previewImage: (ImagePreviewRequest) -> Void = { _ in }

    @AppStorage("lightText") private var lightText = "#202020"
    @AppStorage("lightBackground") private var lightBackground = "#FFFFFF"
    @AppStorage("darkText") private var darkText = "#DEDCD8"
    @AppStorage("darkBackground") private var darkBackground = "#181818"
    @State private var displayed: ReaderPage.Input?
    @State private var upcoming: ReaderPage?
    @State private var nextPlayer: PreparedYouTube?
    @State private var currentPlayer: PreparedYouTube?
    private struct Lookahead: Equatable {
        let current: ReaderPage.Input
        let next: ArticleLink
    }
    private var lookahead: Lookahead? {
        guard let input, displayed == input, let nextArticle else { return nil }
        return Lookahead(current: input, next: nextArticle)
    }
    @State private var prepared: ReaderPage?

    private var input: ReaderPage.Input? {
        article.map { ReaderPage.Input(article: $0, hiddenText: hiddenText,
            palette: ReaderPalette(lightText: lightText, lightBackground: lightBackground, darkText: darkText, darkBackground: darkBackground),
            version: renderVersion) }
    }
    @Environment(\.displayScale) private var scale
    var body: some View {
        GeometryReader { geometry in
            let width = max(1, min(680, geometry.size.width - 48))
            reader(pixelWidth: MediaCache.imageWidth(Double(width * scale)), width: width)
                .background {
                    if let nextPlayer {
                        YouTubeWarmupHost(prepared: nextPlayer)
                            .id(ObjectIdentifier(nextPlayer))
                            .frame(width: width, height: width * 9 / 16)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }
    private func reader(pixelWidth: Int, width: CGFloat) -> some View {
        ZStack {
            if let input, let page = ReaderPage.visible(for: input, launch: launchPage, prepared: prepared) {
                let isRequestedPage = page.input == input
                let key = page.input.article.key
                let offset = scrollOffset(key)
                if let native = page.nativeBody {
                    NativeArticleView(content: page.displayBody ?? native, article: page.input.article, palette: page.input.palette, onDisplay: { if isRequestedPage { displayed = input; onDisplay("Native") } }, reload: { if isRequestedPage { await reload() } }, move: move, displayTitle: page.displayTitle, displayText: page.displayText, imageRatios: page.imageRatios, initialOffset: offset, onScroll: { onScroll(key, $0, false) }, openLink: { if isRequestedPage { openLink($0) } },
                        previewImage: { if isRequestedPage { previewImage($0) } }, preparedPlayer: currentPlayer)
                        .id(key)
                }
                // A stable sibling identity lets the mounted WKWebView become
                // the foreground reader without reloading its provider frame.
                ForEach(page.webLayers(upcoming: upcoming), id: \.input.article.key) { layer in
                    let visible = layer.input == page.input
                    let active = visible && isRequestedPage
                    WebLayer(page: layer, active: active, visible: visible,
                        onDisplay: { displayed = layer.input; onDisplay("WebKit") },
                        onFailure: { message in
                            if active { onFailure(message) }
                            else if upcoming?.input == layer.input { upcoming = nil }
                        }, reload: reload, move: move, offset: visible ? offset : 0,
                        onScroll: onScroll, openLink: openLink, previewImage: previewImage)
                        .opacity(visible ? 1 : 0)
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                }
            } else { Color.clear.accessibilityHidden(true) }
        }
        .task(id: lookahead, priority: .utility) {
            guard !Task.isCancelled else { return }
            guard let request = lookahead else {
                // Leave promotion to the selection task when navigating forward.
                if upcoming?.input != input { upcoming = nil; nextPlayer = nil }
                return
            }
            upcoming = nil
            nextPlayer = nil
            let link = request.next
            guard let content = await MediaCache.shared.peekArticle(link.key),
                  !Task.isCancelled, content.isReadable(at: link.url) else { return }
            let target = ReaderPage.Input(article: ReaderDocument(link, content: content),
                hiddenText: link.hiddenText, palette: request.current.palette, version: request.current.version)
            let page = await ReaderPage.youtubeLookahead(target)
            guard !Task.isCancelled else { return }
            if let id = page?.firstYouTubeID { nextPlayer = PreparedYouTube(id: id, width: width) }
            upcoming = page
        }
        .task(id: input) {
            guard !Task.isCancelled, let input, prepared?.input != input else { return }
            if let upcoming, upcoming.input == input {
                currentPlayer = nextPlayer
                nextPlayer = nil
                prepared = upcoming
                self.upcoming = nil
                return
            }
            currentPlayer = nil
            if let launchPage, launchPage.input == input {
                prepared = launchPage
                return
            }
            let page = await ReaderPage.prepare(input, leadImageWidth: scrollOffset(input.article.key) == 0 ? pixelWidth : 0)
            if !Task.isCancelled { prepared = page }
        }
    }

}

private struct WebLayer: View {
    let page: ReaderPage
    let active: Bool
    let visible: Bool
    let onDisplay: () -> Void
    let onFailure: (String) -> Void
    let reload: () async -> Void
    let move: (Int) -> Void
    let offset: Double
    let onScroll: (String, Double, Bool) -> Void
    let openLink: (URL) -> Void
    let previewImage: (ImagePreviewRequest) -> Void
    @State private var ready: ReaderPage.Input?

    var body: some View {
        let input = page.input
        ArticleWebView(launchPage: page, article: input.article, hiddenText: input.hiddenText,
            renderVersion: input.version, onDisplay: { ready = input }, onFailure: onFailure,
            reload: { if active { await reload() } }, move: { if visible { move($0) } },
            initialOffset: offset, onScroll: { if visible { onScroll(input.article.key, $0, $1) } },
            openLink: { if active { openLink($0) } }, previewImage: { if active { previewImage($0) } },
            warming: !visible)
            .onChange(of: active && ready == input) { _, shown in
                if shown { onDisplay() }
            }
    }
}
