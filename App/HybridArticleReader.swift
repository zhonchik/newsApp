import SwiftUI

struct HybridArticleReader: View {
    let launchPage: ReaderPage?
    let article: ReaderDocument?
    let neighbors: [ArticleLink]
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
    private struct Neighbor {
        let page: ReaderPage
        let player: PreparedYouTube?
    }
    @State private var warmed: [Neighbor] = []
    @State private var currentPlayer: PreparedYouTube?
    private struct Lookahead: Equatable {
        let current: ReaderPage.Input
        let links: [ArticleLink]
    }
    private var lookahead: Lookahead? {
        guard let input, displayed == input, !neighbors.isEmpty else { return nil }
        return Lookahead(current: input, links: neighbors)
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
            let width = max(200, min(680, geometry.size.width - 48))
            reader(pixelWidth: MediaCache.imageWidth(Double(width * scale)), width: width)
                .background {
                    ForEach(warmed, id: \.page.input.article.key) { neighbor in
                        if let player = neighbor.player {
                            YouTubeWarmupHost(prepared: player)
                                .id(ObjectIdentifier(player))
                                .frame(width: width, height: max(200, width * 9 / 16))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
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
                ForEach(page.webLayers(neighbors: warmed.map(\.page)), id: \.input.article.key) { layer in
                    let visible = layer.input == page.input
                    let active = visible && isRequestedPage
                    WebLayer(page: layer, active: active, visible: visible,
                        onDisplay: { displayed = layer.input; onDisplay("WebKit") },
                        onFailure: { message in
                            if active { onFailure(message) }
                            else { warmed.removeAll { $0.page.input == layer.input } }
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
                // Keep the matching slot mounted until the selection task adopts it.
                warmed.removeAll { $0.page.input != input }
                return
            }
            warmed = []
            for link in request.links {
                guard !Task.isCancelled else { return }
                guard let content = await MediaCache.shared.peekArticle(link.key),
                      content.isReadable(at: link.url) else { continue }
                let target = ReaderPage.Input(article: ReaderDocument(link, content: content),
                    hiddenText: link.hiddenText, palette: request.current.palette, version: request.current.version)
                guard let page = await ReaderPage.youtubeLookahead(target) else { continue }
                guard !Task.isCancelled else { return }
                let player = page.firstYouTubeID.map { PreparedYouTube(id: $0, width: width) }
                warmed.append(Neighbor(page: page, player: player))
            }
        }
        .task(id: input) {
            guard !Task.isCancelled, let input, prepared?.input != input else { return }
            if let match = warmed.first(where: { $0.page.input == input }) {
                currentPlayer = match.player
                prepared = match.page
                warmed = []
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
