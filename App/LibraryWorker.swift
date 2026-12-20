#if SWIFT_PACKAGE
import ReaderContent
#endif
import Foundation
import SwiftData

/// Use the default actor executor: SwiftData's context executor can run a
/// synchronous snapshot inline on the calling main thread. Contexts and models
/// stay local to this actor; only value snapshots cross back to the UI.
actor LibraryWorker {
    nonisolated let modelContainer: ModelContainer

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func migrateLibrary() throws {
            let modelContext = freshContext()
            let positions = try modelContext.fetch(FetchDescriptor<ReadingPosition>())
            let all = try modelContext.fetch(FetchDescriptor<Article>()).sorted {
                if $0.queuePosition != $1.queuePosition { return $0.queuePosition < $1.queuePosition }
                if $0.published != $1.published { return $0.published < $1.published }
                return $0.key < $1.key
            }
            var known: [String: Article] = [:]
            var position = all.map(\.queuePosition).max() ?? 0
            var readPosition = all.map(\.readPosition).max() ?? 0
            for article in all {
                let identity = ArticleIdentity.key(url: article.url, fallback: article.key)
                if let kept = known[identity] {
                    kept.read = kept.read || article.read
                    if kept.read && kept.readPosition == 0 { readPosition += 1; kept.readPosition = readPosition }
                    if kept.html.isEmpty { kept.html = article.html }
                    if kept.feedHTML.isEmpty { kept.feedHTML = article.feedHTML }
                    for bookmark in positions where bookmark.articleKey == article.key { bookmark.articleKey = kept.key }
                    modelContext.delete(article)
                } else {
                    known[identity] = article
                    if article.read && article.readPosition == 0 { readPosition += 1; article.readPosition = readPosition }
                    if article.queuePosition == 0 { position += 1; article.queuePosition = position }
                }
            }
            try modelContext.save()
    }
    private func freshContext() -> ModelContext {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        return context
    }
    /// Read only the saved article on upgrade, before queue scans or migration.
    func launchDocument(restored: ReaderDocument? = nil, cache: MediaCache = .shared) async throws -> ReaderDocument? {
        let context = freshContext()
        var positions = FetchDescriptor<ReadingPosition>(sortBy: [SortDescriptor(\.changed, order: .reverse)])
        positions.fetchLimit = 1
        let key = try context.fetch(positions).first?.articleKey ?? ""
        var descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        guard let article = try context.fetch(descriptor).first else { return nil }
        let subscriptionID = article.subscriptionID
        let subscription = try context.fetch(FetchDescriptor<Subscription>(predicate: #Predicate { $0.id == subscriptionID })).first
        let link = ArticleLink(article, hiddenText: subscription?.hiddenText ?? "")
        if let restored, restored.key == key, restored.hasArticleBody {
            let body = CachedArticle(text: restored.text, html: restored.html, feedHTML: restored.feedHTML, revision: restored.contentRevision, publisherTitle: restored.title)
            return ReaderDocument(link, content: body)
        }
        if let cached = await cache.article(link.key), cached.isReadable(at: link.url) { return ReaderDocument(link, content: cached) }
        if article.contentRevision > 0 || ContentRules.isTelegram(link.url),
           !article.text.isEmpty || !article.html.isEmpty || !article.feedHTML.isEmpty {
            return ReaderDocument(link, content: CachedArticle(text: article.text, html: article.html, feedHTML: article.feedHTML, revision: article.contentRevision))
        }
        return nil
    }
    func snapshot(previousIndices: [String: Int]? = nil) throws -> LibrarySnapshot {
        let context = freshContext()
        let subscriptions = try context.fetch(FetchDescriptor<Subscription>(sortBy: [SortDescriptor(\.created)]))
        // Materialize keys once instead of invoking SwiftData getters per comparison.
        let all = try context.fetch(FetchDescriptor<Article>())
            .map { (key: $0.key, article: $0) }
            .sorted { $0.key < $1.key }
            .map(\.article)
        var seen = Set<String>()
        let unique = all.filter { !$0.queued && seen.insert(ArticleIdentity.key(url: $0.url, fallback: $0.key)).inserted }
        let ordered = ReadingQueue.ordered(unique, isRead: { $0.read }, readPosition: { $0.readPosition }, queuePosition: { $0.queuePosition })
        let positions = try context.fetch(FetchDescriptor<ReadingPosition>(sortBy: [SortDescriptor(\.changed, order: .reverse)]))
        let hiddenText = Dictionary(subscriptions.map { ($0.id, $0.hiddenText) }, uniquingKeysWith: { first, _ in first })
        return LibrarySnapshot(articles: ordered.map { article in
            ArticleLink(article, hiddenText: hiddenText[article.subscriptionID] ?? "")
        }, subscriptions: subscriptions.map { SubscriptionInfo(id: $0.id, name: $0.name, address: $0.address, kind: $0.kind) }, savedKey: positions.first?.articleKey ?? "", previousIndices: previousIndices)
    }
    /// Sort only this refresh's new arrivals. Earlier import batches retain their positions.
    func orderNewImports(after previousIndices: [String: Int]) throws {
        let context = freshContext()
        let arrivals = try context.fetch(FetchDescriptor<Article>()).filter {
            !$0.queued && !$0.read && previousIndices[$0.key] == nil
        }
        let positions = arrivals.map(\.queuePosition).sorted()
        let chronological = arrivals.sorted {
            if $0.published != $1.published { return $0.published < $1.published }
            if $0.queuePosition != $1.queuePosition { return $0.queuePosition < $1.queuePosition }
            return $0.key < $1.key
        }
        for (article, position) in zip(chronological, positions) { article.queuePosition = position }
        try context.save()
    }

    func markOpened(_ key: String) throws {
        let context = freshContext()
        guard let article = try context.fetch(FetchDescriptor<Article>(predicate: #Predicate { $0.key == key })).first else { return }
        if !article.read {
            var descriptor = FetchDescriptor<Article>(sortBy: [SortDescriptor(\.readPosition, order: .reverse)])
            descriptor.fetchLimit = 1
            article.readPosition = (try context.fetch(descriptor).first?.readPosition ?? 0) + 1
            article.read = true
        }
        let positions = try context.fetch(FetchDescriptor<ReadingPosition>(sortBy: [SortDescriptor(\.changed, order: .reverse)]))
        if let position = positions.first { position.articleKey = key; position.changed = Date() }
        else { context.insert(ReadingPosition(articleKey: key)) }
        try context.save()
    }
    func legacyBody(_ key: String) throws -> CachedArticle? {
        var descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        guard let article = try freshContext().fetch(descriptor).first,
              !article.text.isEmpty || !article.html.isEmpty || !article.feedHTML.isEmpty else { return nil }
        return CachedArticle(text: article.text, html: article.html, feedHTML: article.feedHTML, revision: article.contentRevision)
    }

    /// Upgrade old installations without dropping the only offline copy first.
    func migrateContent(cache: MediaCache = .shared) async throws {
        var after: String?
        while true {
            try Task.checkCancellation()
            let context = freshContext()
            var descriptor = FetchDescriptor<Article>(sortBy: [SortDescriptor(\.key)])
            if let after {
                descriptor.predicate = #Predicate {
                    $0.key > after && ($0.html != "" || $0.text != "" || $0.feedHTML != "")
                }
            } else {
                descriptor.predicate = #Predicate { $0.html != "" || $0.text != "" || $0.feedHTML != "" }
            }
            descriptor.fetchLimit = 16
            let articles = try context.fetch(descriptor)
            guard !articles.isEmpty else { return }
            let bodies = articles.map { ($0.key, CachedArticle(text: $0.text, html: $0.html, feedHTML: $0.feedHTML, revision: $0.contentRevision)) }
            let stored = try await cache.migrateBatch(bodies)
            for article in articles where stored.contains(article.key) {
                article.text = ""; article.html = ""; article.feedHTML = ""
            }
            try context.save()
            after = articles.last?.key
            await Task.yield()
        }
    }

    func feedSubscriptions() throws -> [SubscriptionInfo] {
        try freshContext().fetch(FetchDescriptor<Subscription>()).map {
            SubscriptionInfo(id: $0.id, name: $0.name, address: $0.address, kind: $0.kind)
        }
    }

    func unreadLinks() throws -> [ArticleLink] {
        let descriptor = FetchDescriptor<Article>(predicate: #Predicate { !$0.read })
        return try freshContext().fetch(descriptor).map { ArticleLink($0, hiddenText: "") }
    }

    func importItems(_ items: [RemoteArticle], subscriptionID: UUID, cache: MediaCache = .shared) async throws -> [ArticleLink] {
        let context = freshContext()
        let active = try context.fetch(FetchDescriptor<Subscription>())
        guard let subscription = active.first(where: { $0.id == subscriptionID }) else { return [] }
        let all = try context.fetch(FetchDescriptor<Article>())
        var known = Dictionary(all.map { (ArticleIdentity.key(url: $0.url, fallback: $0.key), $0) }, uniquingKeysWith: { first, _ in first })
        var position = all.map(\.queuePosition).max() ?? 0
        var result: [(ArticleLink, RemoteArticle)] = []
        var needsPrefetch = Set<String>()
        for item in items.sorted(by: { ($0.published, $0.id) < ($1.published, $1.id) }) {
            let key = ArticleIdentity.key(url: item.url, fallback: subscription.address + ":" + item.id)
            if subscription.kind == "telegram",
               TelegramContent.isPinNotification(text: item.text, html: item.html, url: item.url,
                                                  isKnownArticle: { known[$0] != nil }) { continue }
            let article: Article
            if let existing = known[key] {
                article = existing
                if !active.contains(where: { $0.id == article.subscriptionID }) { article.subscriptionID = subscription.id }
                if subscription.kind == "telegram", article.title != item.title { article.title = item.title }
                if article.source != subscription.name { article.source = subscription.name }
            } else {
                article = Article(item: item, subscription: subscription)
                // Payload lives in the evictable local cache, never the permanent link record.
                article.text = ""; article.html = ""; article.feedHTML = ""
                position += 1; article.queuePosition = position
                context.insert(article); known[key] = article
                needsPrefetch.insert(key)
            }
            result.append((ArticleLink(article, hiddenText: subscription.hiddenText), item))
        }
        if !subscription.paused {
            for article in known.values.filter({ $0.subscriptionID == subscription.id && $0.queued }).sorted(by: { $0.queuePosition < $1.queuePosition }) {
                position += 1; article.queuePosition = position; article.queued = false
            }
        }
        try context.save()
        guard subscription.kind == "telegram" else {
            return result.compactMap { link, _ in needsPrefetch.remove(link.key) == nil ? nil : link }
        }
        let revision = ContentRules.revision
        let batchSize = 16
        for start in stride(from: 0, to: result.count, by: batchSize) {
            let end = min(start + batchSize, result.count)
            let revised = try await cache.storeFeedBodies(result[start..<end], revision: revision)
            needsPrefetch.formUnion(revised)
        }
        return result.compactMap { link, _ in needsPrefetch.remove(link.key) == nil ? nil : link }
    }
}
