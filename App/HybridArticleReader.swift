import SwiftUI

struct HybridArticleReader: View {
    let launchPage: ReaderPage?
    let article: ReaderDocument?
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
    @State private var prepared: ReaderPage?

    private var input: ReaderPage.Input? {
        article.map { ReaderPage.Input(article: $0, hiddenText: hiddenText,
            palette: ReaderPalette(lightText: lightText, lightBackground: lightBackground, darkText: darkText, darkBackground: darkBackground),
            version: renderVersion) }
    }
    @Environment(\.displayScale) private var scale
    var body: some View {
        GeometryReader { geometry in
            reader(pixelWidth: MediaCache.imageWidth(Double(min(680, geometry.size.width - 48) * scale)))
        }
    }
    private func reader(pixelWidth: Int) -> some View {
        Group {
            if let input, let page = ReaderPage.visible(for: input, launch: launchPage, prepared: prepared) {
                let isRequestedPage = page.input == input
                let key = page.input.article.key
                let offset = scrollOffset(key)
                if let native = page.nativeBody {
                    NativeArticleView(content: page.displayBody ?? native, article: page.input.article, palette: page.input.palette, onDisplay: { if isRequestedPage { onDisplay("Native") } }, reload: { if isRequestedPage { await reload() } }, move: move, displayTitle: page.displayTitle, displayText: page.displayText, imageRatios: page.imageRatios, initialOffset: offset, onScroll: { onScroll(key, $0, false) }, openLink: { if isRequestedPage { openLink($0) } },
                        previewImage: { if isRequestedPage { previewImage($0) } })
                        .id(key)
                } else {
                    ArticleWebView(launchPage: page, article: page.input.article, hiddenText: page.input.hiddenText,
                        renderVersion: page.input.version, onDisplay: { if isRequestedPage { onDisplay("WebKit") } },
                        onFailure: { if isRequestedPage { onFailure($0) } }, reload: { if isRequestedPage { await reload() } }, move: move, initialOffset: offset, onScroll: { onScroll(key, $0, $1) }, openLink: { if isRequestedPage { openLink($0) } },
                        previewImage: { if isRequestedPage { previewImage($0) } })
                        #if os(iOS)
                        // WebKit needs a viewport beneath the transparent navigation
                        // bar; its scroll view adjusts the initial content inset.
                        .ignoresSafeArea(.container, edges: .top)
                        #endif
                        .id(key)
                }
            } else { Color.clear.accessibilityHidden(true) }
        }
        .task(id: input) {
            guard let input, prepared?.input != input else { return }
            if let launchPage, launchPage.input == input {
                prepared = launchPage
                return
            }
            let page = await ReaderPage.prepare(input, leadImageWidth: scrollOffset(input.article.key) == 0 ? pixelWidth : 0)
            if !Task.isCancelled { prepared = page }
        }
    }

}
