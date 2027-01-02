import SwiftUI
import SwiftData
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct ReaderView: View {
    @ObservedObject var library: LibraryContainer
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("lightBackground") private var lightBackground = "#FFFFFF"
    @AppStorage("darkBackground") private var darkBackground = "#181818"
    @StateObject private var reader = ReaderState()
    @State private var preview: ImagePreviewRequest?
    @State private var showSettings = false
    @State private var verification: ArticleVerificationRequest?
    init(library: LibraryContainer) {
        self.library = library
        library.beginRestore()
    }
    private var visibleDocument: ReaderDocument? {
        reader.document ?? (reader.starting ? library.launchDocument : nil)
    }
    private var readerBackground: Color {
        let hex = ReaderPalette.valid(colorScheme == .dark ? darkBackground : lightBackground,
                                      fallback: colorScheme == .dark ? "#181818" : "#FFFFFF")
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(readerBackground.ignoresSafeArea())
                .task {
                    await reader.restoreHistory(library: library)
                    await library.restore()
                    await library.open()
                }
                .toolbar { toolbar }
                .alert("Couldn’t open link", isPresented: Binding(get: { reader.linkError != nil }, set: { if !$0 { reader.linkError = nil } })) {
                    Button("OK") { reader.linkError = nil }
                } message: { Text(reader.linkError ?? "") }
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
                #elseif os(macOS)
                .toolbarBackground(.hidden, for: .windowToolbar)
                #endif
                .sheet(isPresented: $showSettings, onDismiss: { Task { await reader.settingsClosed() } }) {
                    if let container = library.container { SettingsView().modelContainer(container) }
                }
                .task(id: library.container != nil) {
                    if library.container != nil { await reader.start(library: library) }
                }
                .task(id: reader.selection) { await reader.loadSelected() }
                .task(id: phase == .active, priority: .utility) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await reader.warmCache()
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    }
                }
                .task {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(300)) } catch { return }
                        if phase == .active { await reader.refresh() }
                    }
                }
                .onChange(of: phase) { _, value in
                    if value == .active { Task { await reader.refresh() } }
                    else { reader.saveHistory() }
                }
        }
        .disabled(preview != nil)
        .accessibilityHidden(preview != nil)
        .overlay {
            if let preview {
                ImagePreview(request: preview) { self.preview = nil }
            }
        }
        .sheet(item: $verification) { request in
            ArticleVerification(request: request) { html in
                try await reader.importVerifiedArticle(html, url: request.url)
            }
        }
        .tint(Color(red: 232 / 255.0, green: 121 / 255.0, blue: 50 / 255.0))
    }
    private func move(_ direction: Int) {
        guard preview == nil else { return }
        reader.move(direction)
    }
    private func retryStartup() {
        Task {
            if library.container == nil { await library.open() }
            else if reader.startupError != nil { await reader.start(library: library) }
            else if visibleDocument?.key == reader.selection && visibleDocument != nil { reader.retryPage() }
            else { await reader.loadSelected() }
        }
    }
    @ViewBuilder private var content: some View {
        let document = visibleDocument
        if document != nil || (reader.starting && library.error == nil && reader.startupError == nil) {
            HybridArticleReader(launchPage: reader.starting && reader.document == nil ? library.launchPage : nil, article: document, hiddenText: reader.feeds.displayedHiddenText ?? document?.hiddenText ?? "", renderVersion: reader.renderVersion, onDisplay: { renderer in
                guard let document else { return }
                if !reader.pageVisible {
                    LaunchMetrics.mark("First \(renderer) article layout confirmed", finished: true)
                    os_signpost(.event, log: LaunchMetrics.log, name: "First readable article")
                }
                reader.pageDidDisplay(document.key)
                Task { await library.open() }
                Task(priority: .utility) { try? await MediaCache.shared.saveFormattedBody() }
            }, onFailure: { message in
                reader.pageFailed(message)
                Task { await library.open() }
            }, reload: { await reader.reloadArticle() }, move: move,
               scrollOffset: reader.scrollOffset,
               onScroll: reader.recordScroll, openLink: reader.openLink, previewImage: { preview = $0 })
                .ignoresSafeArea(.container, edges: .bottom)
                .accessibilityAction(named: "Next article") { move(1) }
                .accessibilityAction(named: "Previous article") { move(-1) }
                .overlay {
                    if let error = reader.articleError ?? library.error ?? reader.startupError.flatMap({ reader.feeds.hasArticles ? nil : $0 }) {
                        VStack {
                            Text(error)
                            failedArticleActions
                            Button("Try again") { retryStartup() }
                        }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
        } else if let error = reader.articleError ?? reader.startupError ?? library.error {
            ContentUnavailableView {
                Label("Couldn't load the article", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
            } description: { Text(error) } actions: {
                failedArticleActions
                Button("Try again") { Task {
                    if reader.current == nil {
                        if library.container != nil { await reader.start(library: library) }
                        else { await library.open() }
                    }
                    else { await reader.loadSelected() }
                } }
            }
        } else if reader.starting || reader.feeds.hasArticles {
            Color.clear.accessibilityHidden(true)
        } else {
            ContentUnavailableView {
                Label("A little more perspective.", systemImage: "text.page")
            } description: {
                Text(reader.feeds.hasSubscriptions ? "Stories update automatically. Paused subscriptions keep new stories queued until you resume." : "Add an RSS feed or public Telegram channel to start your reading queue.")
            } actions: { Button("Manage subscriptions") { showSettings = true }.buttonStyle(.borderedProminent) }
        }
    }
    @ViewBuilder private var failedArticleActions: some View {
        if reader.articleError != nil {
            Button("Skip article", action: reader.skipFailedArticle)
                .disabled(!reader.canSkipFailedArticle)
                .help(reader.canSkipFailedArticle ? "Move to the next queued article" : "No next article in the queue")
        }
        if reader.articleError != nil, let raw = reader.failedArticleURL,
           let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
            Text(raw).font(.caption).textSelection(.enabled).lineLimit(3)
            if url.scheme == "https", reader.current?.url == raw {
                Button("Verify in App") { verification = ArticleVerificationRequest(url: url) }
            }
            Button("Copy URL") {
                #if os(iOS)
                UIPasteboard.general.string = raw
                #else
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(raw, forType: .string)
                #endif
            }
            Link("Open in Browser", destination: url)
                .environment(\.openURL, OpenURLAction { .systemAction($0) })
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button(action: reader.home) { Label("Home", systemImage: "house") }
                .disabled(!reader.canGoHome && !reader.openingLink)
        }
        ToolbarItem {
            if reader.openingLink { ProgressView().accessibilityLabel("Opening linked article") }
        }
        ToolbarItem(placement: .principal) {
            UnreadCountLabel(feeds: reader.feeds)
        }
        ToolbarItem {
            FirstUnreadButton(feeds: reader.feeds, select: { reader.selection = $0 })
        }
        ToolbarItem {
            Button { showSettings = true } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                .disabled(library.container == nil)
        }
    }
}

private struct FirstUnreadButton: View {
    let feeds: ReaderFeedState
    let select: (String) -> Void

    var body: some View {
        Button {
            if let key = feeds.snapshot.firstUnread ?? feeds.snapshot.articles.last?.key { select(key) }
        } label: { Label(feeds.snapshot.firstUnread == nil ? "Go to last article" : "Go to first unread", systemImage: "forward.end.fill") }
        .disabled(!feeds.hasArticles)
    }
}

private struct UnreadCountLabel: View {
    let feeds: ReaderFeedState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimCount = false

    var body: some View {
        let updating = feeds.isUpdating
        Text(feeds.loaded ? "\(feeds.unreadCount) unread" : "Loading articles…")
            .font(.caption.monospacedDigit())
            .foregroundStyle(feeds.failed ? Color(red: 0.78, green: 0.40, blue: 0.40) : Color.secondary)
            .opacity(dimCount ? 0.35 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: dimCount)
            .accessibilityValue(updating ? "Updating" : feeds.message)
            .help(feeds.message)
            .task(id: [updating, reduceMotion]) {
                guard updating, !reduceMotion else { dimCount = false; return }
                while !Task.isCancelled {
                    dimCount.toggle()
                    do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                }
            }
    }
}
