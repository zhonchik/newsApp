import SwiftUI
import SwiftData
import os

@MainActor final class ReaderState: ObservableObject {
    let feeds = ReaderFeedState()
    private var queue: LibrarySnapshot { feeds.snapshot }
    @Published var selection = ""
    @Published var document: ReaderDocument? {
        didSet { feeds.updateFilter(for: document) }
    }
    @Published var starting = true
    @Published var pageVisible = false
    @Published var articleError: String?
    private(set) var failedArticleURL: String?
    @Published var startupError: String?
    @Published var renderVersion = 0
    private var worker: LibraryWorker?
    private let preparation = ArticlePreparation.shared
    private let service = FeedService()
    private var lastRefresh = Date.distantPast
    private var opening = false
    private var loadingInitialQueue = false
    private var displayedKey: String?
    private var backgroundStarted = false
    private var maintenance: Task<Void, Never>?
    private var loadRequest: UUID?
    var current: ArticleLink? { queue.indexByKey[selection].map { queue.articles[$0] } }

    // Navigation publishes document changes; offset bookkeeping must not invalidate views.
    private(set) var history = ReaderHistory()
    @Published var openingLink = false
    @Published var linkError: String?
    private var linkTask: Task<Void, Never>?
    private var historySave: Task<Void, Never>?
    private var historySaveDeadline: ContinuousClock.Instant?
    private var scrollIdleAfter: ContinuousClock.Instant = .now
    private let historyWriter = ReaderHistoryWriter()
    private var historyRevision: UInt64 = 0
    private var historyRestored = false
    private var navigationID = UUID()
    var canGoHome: Bool { history.canGoHome }
    func scrollOffset(for key: String) -> Double {
        history.entries.first(where: { $0.document.key == key })?.offset ?? 0
    }
    func restoreHistory(library: LibraryContainer) async {
        guard !historyRestored else { return }
        let saved = await library.restoredHistory()
        guard !historyRestored, !Task.isCancelled else { return }
        historyRestored = true
        if let saved, let root = saved.root {
            history = saved
            document = saved.current?.document
            selection = root.key
        }
    }
    func saveHistory() {
        guard historyRestored else { return }
        historySave?.cancel()
        historySave = nil
        historySaveDeadline = nil
        historyRevision += 1
        let revision = historyRevision
        let snapshot = history
        let writer = historyWriter
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Save reading position")
        #endif
        Task {
            defer {
                #if os(iOS)
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                #endif
            }
            do { try await writer.save(snapshot, revision: revision) }
            catch {
                feeds.failed = true
                feeds.message = "Could not save reading position: " + error.localizedDescription
            }
        }
    }

    func recordScroll(key: String, offset: Double, flush: Bool) {
        let changed = history.scroll(key: key, offset: offset)
        if changed, document?.key == key { scrollIdleAfter = .now.advanced(by: .milliseconds(300)) }
        if flush {
            if changed || historySave != nil { saveHistory() }
            return
        }
        guard changed else { return }
        historySaveDeadline = .now.advanced(by: .milliseconds(300))
        guard historySave == nil else { return }
        historySave = Task { [weak self] in
            while let deadline = self?.historySaveDeadline, !Task.isCancelled {
                if deadline <= .now {
                    self?.saveHistory()
                    return
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }
    }
    private func cancelLink() {
        navigationID = UUID(); linkTask?.cancel(); linkTask = nil; openingLink = false
    }
    func home() {
        cancelLink(); history.home(); document = history.current?.document
        articleError = nil; saveHistory()
    }
    func openLink(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              let original = document else { return }
        if history.root == nil { history.select(original) }
        cancelLink(); loadRequest = nil
        let request = navigationID
        openingLink = true; articleError = nil; linkError = nil
        linkTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await service.articleContent(url: url.absoluteString)
                guard !Task.isCancelled, navigationID == request, document?.key == original.key else { return }
                guard !result.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw URLError(.cannotParseResponse) }
                let linked = ReaderDocument(url: url, title: result.title, html: result.html)
                history.push(linked); document = linked; openingLink = false; saveHistory()
            } catch {
                guard !Task.isCancelled, navigationID == request else { return }
                openingLink = false
                linkError = error.localizedDescription
            }
        }
    }

    func start(library: LibraryContainer) async {
        guard worker == nil, !opening else { return }
        opening = true; starting = true; startupError = nil
        defer { opening = false }
        await restoreHistory(library: library)
        guard !Task.isCancelled else { return }
        do {
            let background = try await library.worker()
            worker = background
            // Publish the saved body before any all-library scan or migration.
            if document == nil, let cached = try await background.launchDocument(restored: library.launchDocument) {
                LaunchMetrics.mark("Saved database article available")
                document = cached; selection = cached.key; history.select(cached)
            }
            // Queue restoration must not depend on a view firing onAppear again.
            await loadInitialQueue()
        } catch {
            startupError = error.localizedDescription
            worker = nil
            starting = false
        }
    }

    private func loadInitialQueue() async {
        guard starting, worker != nil, !loadingInitialQueue else { return }
        loadingInitialQueue = true
        defer { loadingInitialQueue = false }
        do {
            LaunchMetrics.mark("Queue lookup started")
            try await reloadSnapshot()
            LaunchMetrics.mark("Queue available")
            starting = false
            if let current, history.root?.key == current.key {
                Task(priority: .utility) { await ArticleCacheWarmup.shared.opened(current.key) }
            }
            if let current, document?.key == current.key { try? await MediaCache.shared.remember(current) }
            beginBackgroundWork()
            if let current { await refreshStaleArticle(current) }
        } catch {
            startupError = error.localizedDescription
            starting = false
            if queue.articles.isEmpty { worker = nil }
        }
    }
    func pageDidDisplay(_ key: String) {
        pageVisible = true
        displayedKey = key
        if starting && key == document?.key {
            Task { await loadInitialQueue() }
        } else if !starting && key == document?.key { beginBackgroundWork() }
    }
    func pageFailed(_ message: String, url: String? = nil) {
        failedArticleURL = url ?? document?.url ?? current?.url
        articleError = message
        if starting && document != nil { Task { await loadInitialQueue() } }
        else if !starting { beginBackgroundWork() }
    }
    func retryPage() { articleError = nil; renderVersion += 1 }
    private func beginBackgroundWork() {
        guard let worker, !backgroundStarted else { return }
        if let document, displayedKey != document.key, articleError == nil { return }
        backgroundStarted = true
        maintenance = Task(priority: .utility) { [weak self] in
            do {
                try await worker.migrateLibrary()
                try await worker.migrateContent()
            } catch { self?.startupError = error.localizedDescription }
            try? await self?.reloadSnapshot()
            if let unread = try? await worker.unreadLinks() { await ArticleCacheWarmup.shared.discoverUnread(unread) }
            await self?.refresh(force: true)
        }
    }
    @discardableResult
    func reloadSnapshot(previousIndices: [String: Int]? = nil) async throws -> Int {
        guard let worker else { return 0 }
        let interval = OSSignpostID(log: LaunchMetrics.log)
        os_signpost(.begin, log: LaunchMetrics.log, name: "Queue snapshot", signpostID: interval)
        defer { os_signpost(.end, log: LaunchMetrics.log, name: "Queue snapshot", signpostID: interval) }
        let snapshot = try await worker.snapshot(previousIndices: previousIndices)
        feeds.publish(snapshot, displaying: document)
        // A temporarily empty/incomplete store (for example during cloud restoration)
        // must not discard the only saved copy of the active reading session.
        let restored = history.restoredSelection(selection, snapshot: snapshot)
        if selection != restored { selection = restored }
        if selection.isEmpty { document = nil }
        return snapshot.addedCount
    }
    func loadSelected() async {
        guard let worker, let link = current else { return }
        if history.root?.key == link.key, history.canGoHome {
            document = history.current?.document
            return
        }
        cancelLink()
        let key = link.key
        let request = UUID()
        loadRequest = request
        articleError = nil
        defer {
            if loadRequest == request { loadRequest = nil }
        }
        do {
            let content: CachedArticle
            if let cached = await MediaCache.shared.article(key), cached.isReadable(at: link.url) { content = cached }
            else if let legacy = try await worker.legacyBody(key), legacy.isReadable(at: link.url) { content = legacy }
            else {
                LaunchMetrics.mark("Selected body missing locally; publisher fetch started")
                content = try await preparation.prepare(link)
                LaunchMetrics.mark("Publisher body available")
            }
            guard !Task.isCancelled, selection == key, loadRequest == request else { return }
            document = ReaderDocument(link, content: content)
            history.select(document!); saveHistory()
            Task(priority: .utility) { await ArticleCacheWarmup.shared.opened(key) }
            try? await MediaCache.shared.remember(link)
            guard !Task.isCancelled, selection == key, loadRequest == request else { return }
            try await worker.markOpened(key)
            try await reloadSnapshot()
            await refreshStaleArticle(link)
            if backgroundStarted, selection == queue.articles.last?.key { await refresh() }
        } catch is CancellationError { }
        catch { if !Task.isCancelled && loadRequest == request && selection == key { pageFailed(error.localizedDescription, url: link.url) } }
    }

    private func refreshStaleArticle(_ link: ArticleLink) async {
        guard !ContentRules.isTelegram(link.url), let displayed = document,
              displayed.key == link.key, (1..<ContentRules.revision).contains(displayed.contentRevision) else { return }
        guard let content = try? await preparation.prepare(link), content.revision >= ContentRules.revision,
              !Task.isCancelled, selection == link.key, document == displayed else { return }
        document = ReaderDocument(link, content: content)
        history.update(document!); saveHistory()
    }
    var canSkipFailedArticle: Bool {
        guard articleError != nil, let index = queue.indexByKey[selection] else { return false }
        return queue.articles.indices.contains(index + 1)
    }

    func skipFailedArticle() {
        guard canSkipFailedArticle else { return }
        move(1)
    }

    func move(_ offset: Int) {
        cancelLink()
        if offset < 0 && history.back() {
            document = history.current?.document ?? document
            articleError = nil; saveHistory()
            return
        }
        home()
        guard let index = queue.indexByKey[selection] else {
            if offset > 0, let key = queue.firstUnread ?? queue.articles.first?.key { selection = key }
            else if offset > 0 { Task { await refresh() } }
            return
        }
        guard queue.articles.indices.contains(index + offset) else {
            if offset > 0 { Task { await refresh() } }
            return
        }
        selection = queue.articles[index + offset].key
    }
    func refresh(force: Bool = false) async {
        guard let worker, !starting, backgroundStarted, !feeds.updating, force || Date().timeIntervalSince(lastRefresh) >= 60 else { return }
        feeds.updating = true
        feeds.failed = false
        lastRefresh = Date()
        feeds.message = "Updating subscriptions"
        defer { feeds.updating = false }
        var outcome = RefreshOutcome()
        do { try await reloadSnapshot() } catch { outcome.errors.append(error.localizedDescription) }
        let previous = queue.indexByKey
        let batch = await Self.importFeeds(queue.subscriptions, service: service, worker: worker)
        outcome.errors.append(contentsOf: batch.errors)
        if batch.needsSnapshot {
            do {
                try await worker.orderNewImports(after: previous)
                outcome.newArticles = try await reloadSnapshot(previousIndices: previous)
            } catch { outcome.errors.append(error.localizedDescription) }
        }
        guard !Task.isCancelled else { return }
        feeds.failed = outcome.failed
        feeds.message = outcome.message
        // Include unread stories synced into the library since startup.
        let links = queue.articles
        Task(priority: .utility) { [weak self] in
            await ArticleCacheWarmup.shared.discoverUnread(links)
            await self?.warmCache()
        }
    }

    private nonisolated static func importFeeds(_ subscriptions: [SubscriptionInfo], service: FeedService, worker: LibraryWorker) async
        -> (needsSnapshot: Bool, errors: [String]) {
        var needsSnapshot = false
        var errors: [String] = []
        for subscription in subscriptions {
            do {
                try Task.checkCancellation()
                let items = try await service.itemsWithRetry(address: subscription.address, kind: subscription.kind)
                needsSnapshot = true
                let links: [ArticleLink]
                do {
                    let interval = OSSignpostID(log: LaunchMetrics.log)
                    os_signpost(.begin, log: LaunchMetrics.log, name: "Feed import", signpostID: interval)
                    defer { os_signpost(.end, log: LaunchMetrics.log, name: "Feed import", signpostID: interval) }
                    links = try await worker.importItems(items, subscriptionID: subscription.id)
                }
                await ArticleCacheWarmup.shared.enqueue(links)
            } catch is CancellationError { break }
            catch { errors.append("\(subscription.name): \(error.localizedDescription)") }
        }
        return (needsSnapshot, errors)
    }

    func warmCache() async {
        guard backgroundStarted else { return }
        await ArticleCacheWarmup.shared.runDue(waitForIdle: { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.waitForScrollIdle()
        })
    }

    private func waitForScrollIdle() async throws {
        while scrollIdleAfter > .now {
            try await Task.sleep(until: scrollIdleAfter, clock: .continuous)
        }
        try Task.checkCancellation()
    }
    func reloadArticle() async {
        // SwiftUI can cancel its refresh action when the gesture/view changes.
        // Finish publishing the fetched body as well as saving it to the cache.
        await Task { @MainActor in await performArticleReload() }.value
    }

    private func performArticleReload() async {
        let navigation = navigationID
        let displayedKey = document?.key
        if history.canGoHome, let displayed = document, let url = URL(string: displayed.url) {
            guard !feeds.reloadingArticle else { return }
            feeds.reloadingArticle = true
            defer { feeds.reloadingArticle = false }
            do {
                let result = try await service.articleContent(url: url.absoluteString)
                guard navigationID == navigation, document?.key == displayed.key, !Task.isCancelled else { return }
                let refreshed = displayed.replacingContent(title: result.title, html: result.html)
                history.update(refreshed); document = refreshed; renderVersion += 1; saveHistory()
            } catch {
                guard navigationID == navigation, document?.key == displayedKey else { return }
                feeds.failed = true; feeds.message = error.localizedDescription
            }
            return
        }
        guard let link = current, !feeds.reloadingArticle else { return }
        feeds.reloadingArticle = true
        defer { feeds.reloadingArticle = false }
        let key = link.key
        articleError = nil
        do {
            let content = try await preparation.prepare(link, force: true)
            guard navigationID == navigation, document?.key == displayedKey,
                  selection == key, !Task.isCancelled else { return }
            document = ReaderDocument(link, content: content)
            history.update(document!); saveHistory()
            renderVersion += 1
            feeds.failed = false
            feeds.message = "Article updated"
            do { try await MediaCache.shared.prefetchImages(content.html, feed: ContentRules.isTelegram(link.url) ? content.feedHTML : "", baseURL: link.url) }
            catch {
                if navigationID == navigation, document?.key == displayedKey, selection == key, !Task.isCancelled {
                    feeds.message = "Article updated · some images are unavailable"
                }
            }
        } catch {
            guard navigationID == navigation, document?.key == displayedKey, selection == key else { return }
            feeds.failed = true; feeds.message = error.localizedDescription
            // Keep the cached page usable when a forced reload fails.
            if document?.key != key { articleError = error.localizedDescription }
        }
    }
    func importVerifiedArticle(_ page: String, url: URL) async throws {
        guard let link = current, link.url == url.absoluteString else { throw URLError(.cancelled) }
        let navigation = navigationID
        let content = try await service.articleContent(page: page, url: link.url)
        guard !content.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw URLError(.cannotParseResponse)
        }
        guard navigationID == navigation, selection == link.key else { throw URLError(.cancelled) }
        let body = CachedArticle(text: "", html: content.html, feedHTML: "", revision: ContentRules.revision, publisherTitle: content.title)
        try await MediaCache.shared.storeArticle(body, key: link.key)
        guard navigationID == navigation, selection == link.key else { throw URLError(.cancelled) }
        document = ReaderDocument(link, content: body)
        history.select(document!); saveHistory()
        articleError = nil; renderVersion += 1
        try await worker?.markOpened(link.key)
        try await reloadSnapshot()
    }

    func settingsClosed() async {
        try? await MediaCache.shared.trim()
        await refresh(force: true)
    }
}
