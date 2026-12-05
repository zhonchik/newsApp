#if SWIFT_PACKAGE
import ReaderContent
#endif
import Foundation
import SwiftSoup

/// Network, parsing, and cache writes are isolated from the main actor.
actor ArticlePreparation {
    static let shared = ArticlePreparation()
    private var running: [String: (id: UUID, task: Task<CachedArticle, Error>)] = [:]
    private let cacheOverride: MediaCache?
    private let service: FeedService
    private var cache: MediaCache { cacheOverride ?? .shared }

    init(cache: MediaCache? = nil, service: FeedService = FeedService()) {
        self.cacheOverride = cache
        self.service = service
    }

    func prepare(_ link: ArticleLink, force: Bool = false) async throws -> CachedArticle {
        while let running = running[link.key] {
            let task = running.task
            if !force { return try await task.value }
            _ = try? await task.value
            try Task.checkCancellation()
            if self.running[link.key]?.id == running.id { self.running[link.key] = nil }
        }
        try Task.checkCancellation()
        let task = Task { try await self.fetch(link, force: force) }
        let id = UUID()
        running[link.key] = (id, task)
        defer { if running[link.key]?.id == id { running[link.key] = nil } }
        return try await task.value
    }
    private func fetch(_ link: ArticleLink, force: Bool) async throws -> CachedArticle {
        let cached = await cache.article(link.key)
        if !force, let cached, cached.revision >= ContentRules.revision { return cached }
        do {
            let (title, html) = try await service.articleContent(url: link.url)
            guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw URLError(.cannotParseResponse) }
            let content = CachedArticle(text: try SwiftSoup.parse(html).text(), html: html, feedHTML: ContentRules.isTelegram(link.url) ? cached?.feedHTML ?? "" : "", revision: ContentRules.revision, publisherTitle: ContentRules.isTelegram(link.url) ? nil : title)
            try await cache.storeArticle(content, key: link.key)
            return content
        } catch {
            if !force, let cached, cached.isReadable(at: link.url) { return cached }
            throw error
        }
    }
}
