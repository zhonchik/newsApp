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
    @State private var fadingOut = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var input: ReaderPage.Input? {
        article.map { ReaderPage.Input(article: $0, hiddenText: hiddenText,
            palette: ReaderPalette(lightText: lightText, lightBackground: lightBackground, darkText: darkText, darkBackground: darkBackground),
            version: renderVersion) }
    }
    @Environment(\.displayScale) private var scale
    var body: some View {
        GeometryReader { geometry in
            reader(pixelWidth: MediaCache.imageWidth(Double(ReaderLayout.columnWidth(geometry.size) * scale)))
        }
    }
    private func reader(pixelWidth: Int) -> some View {
        Group {
            if let input, let page = ReaderPage.visible(for: input, launch: launchPage, prepared: prepared) {
                let isRequestedPage = page.input == input
                let key = page.input.article.key
                let offset = scrollOffset(key)
                ArticleReveal { reveal in
                    if let native = page.nativeBody {
                        NativeArticleView(content: page.displayBody ?? native, article: page.input.article, palette: page.input.palette, onDisplay: { reveal(); if isRequestedPage { onDisplay("Native") } }, reload: { if isRequestedPage { await reload() } }, move: move, displayTitle: page.displayTitle, displayText: page.displayText, imageRatios: page.imageRatios, initialOffset: offset, onScroll: { onScroll(key, $0, false) }, openLink: { if isRequestedPage { openLink($0) } },
                            previewImage: { if isRequestedPage { previewImage($0) } })
                            .id(key)
                    } else {
                        ArticleWebView(launchPage: page, article: page.input.article, hiddenText: page.input.hiddenText,
                            renderVersion: page.input.version, onDisplay: { reveal(); if isRequestedPage { onDisplay("WebKit") } },
                            onFailure: { reveal(); if isRequestedPage { onFailure($0) } }, reload: { if isRequestedPage { await reload() } }, move: move, initialOffset: offset, onScroll: { onScroll(key, $0, $1) }, openLink: { if isRequestedPage { openLink($0) } },
                            previewImage: { if isRequestedPage { previewImage($0) } })
                            .id(key)
                    }
                }
                .id(key)
            } else { Color.clear.accessibilityHidden(true) }
        }
        .opacity(fadingOut ? 0 : 1)
        .task(id: input) {
            fadingOut = false
            guard let input, prepared?.input != input else { return }
            if let launchPage, launchPage.input == input {
                prepared = launchPage
                return
            }
            let page = await ReaderPage.prepare(input, leadImageWidth: scrollOffset(input.article.key) == 0 ? pixelWidth : 0)
            guard !Task.isCancelled else { return }
            // Keep the old page readable until preparation has finished.
            if let previous = prepared ?? launchPage,
               previous.input.article.key != page.input.article.key, !reduceMotion {
                withAnimation(.easeOut(duration: 0.1)) { fadingOut = true }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                prepared = page
                fadingOut = false
            }
        }
    }

}

// Identity is the reading visit, so refreshes and scroll updates do not replay the fade.
private struct ArticleReveal<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ready = false
    @State private var visible = false
    @ViewBuilder let content: (@escaping () -> Void) -> Content

    var body: some View {
        content { ready = true }
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .task(id: ready) {
                guard ready, !visible else { return }
                // Allow native scroll restoration to settle before revealing the page.
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.18)) {
                    visible = true
                }
            }
    }
}
