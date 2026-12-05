import Foundation
import os
#if SWIFT_PACKAGE
import ReaderContent
#endif

/// Keeps background cache work across launches, independently of the evictable payloads.
actor ArticleCacheWarmup {
    static let shared = ArticleCacheWarmup(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Current/cache-warmup.json"))

    private struct Job: Codable, Sendable {
        let id = UUID()
        let link: ArticleLink
        var nextAttempt: Date
        var failures = 0
        var retryAfterFailure: Bool

        // Attempt identity only needs to distinguish revisions within this process.
        enum CodingKeys: String, CodingKey { case link, nextAttempt, failures, retryAfterFailure }
    }

    private struct State: Codable {
        var known = Set<String>()
        var pending: [String: Job] = [:]
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Current", category: "CacheWarmup")
    private let file: URL
    private let now: @Sendable () -> Date
    private lazy var state = load()
    private var draining = false
    private var unsavedChanges = 0

    init(file: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.now = now
    }

    func discoverUnread(_ links: [ArticleLink]) {
        enqueue(links.filter { !$0.read && !state.known.contains($0.key) })
    }

    /// Import only supplies new stories and revised Telegram posts.
    func enqueue(_ links: [ArticleLink]) {
        guard !links.isEmpty else { return }
        let date = now()
        for link in links {
            state.known.insert(link.key)
            state.pending[link.key] = Job(link: link, nextAttempt: date, retryAfterFailure: !link.read)
        }
        unsavedChanges += links.count
        save()
    }

    func opened(_ key: String) {
        let discovered = state.known.insert(key).inserted
        if var job = state.pending[key], job.retryAfterFailure {
            // Finish the initial warmup, including photos below the viewport, but stop retries.
            job.retryAfterFailure = false
            state.pending[key] = job.failures == 0 ? job : nil
        } else if !discovered { return }
        unsavedChanges += 1
        save()
    }

    func runDue(waitForIdle: @escaping @Sendable () async throws -> Void = {}) async {
        await runDue { link, isCurrent in
            try await waitForIdle()
            guard await isCurrent() else { return }
            let content = try await ArticlePreparation.shared.prepare(link)
            let feed = ContentRules.isTelegram(link.url) ? content.feedHTML : ""
            try await MediaCache.shared.prefetchImages(content.html, feed: feed,
                                                       baseURL: link.url, shouldContinue: isCurrent)
        }
    }

    var nextAttempt: Date? { state.pending.values.map(\.nextAttempt).min() }

    func runDue(attempt: @escaping @Sendable (ArticleLink, @Sendable () async -> Bool) async throws -> Void) async {
        guard !draining, !Task.isCancelled else { return }
        draining = true
        defer { draining = false; save() }
        let date = now()
        let due = state.pending.values.filter { $0.nextAttempt <= date }.sorted {
            ($0.nextAttempt, $0.link.published, $0.link.key) < ($1.nextAttempt, $1.link.published, $1.link.key)
        }
        await withTaskGroup(of: Void.self) { group in
            var active = 0
            for job in due {
                guard !Task.isCancelled else { break }
                if active == 2 {
                    _ = await group.next()
                    active -= 1
                }
                guard isCurrent(job) else { continue }
                let added = group.addTaskUnlessCancelled(priority: .utility) {
                    do {
                        try Task.checkCancellation()
                        guard await self.isCurrent(job) else { return }
                        try await attempt(job.link) { await self.isCurrent(job) }
                        await self.finish(job, failed: false)
                    } catch {
                        guard !Task.isCancelled else { return }
                        Self.logger.debug("Article cache warmup failed: \(error.localizedDescription, privacy: .private)")
                        await self.finish(job, failed: true)
                    }
                }
                if added { active += 1 }
            }
        }
    }

    private func isCurrent(_ job: Job) -> Bool { state.pending[job.link.key]?.id == job.id }

    private func finish(_ job: Job, failed: Bool) {
        guard !Task.isCancelled, var current = state.pending[job.link.key], current.id == job.id else { return }
        if failed && current.retryAfterFailure {
            let minutes = min(30, 1 << min(current.failures, 5))
            current.failures = min(current.failures + 1, 6)
            current.nextAttempt = now().addingTimeInterval(Double(minutes * 60))
            state.pending[job.link.key] = current
        } else { state.pending[job.link.key] = nil }
        unsavedChanges += 1
        if unsavedChanges >= 16 { save() }
    }

    private func load() -> State {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return State() }
        catch {
            Self.logger.error("Could not read the cache warmup queue: \(error.localizedDescription, privacy: .private)")
            return State()
        }
    }

    private func save() {
        guard unsavedChanges > 0 else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            unsavedChanges = 0
        } catch {
            Self.logger.error("Could not save the cache warmup queue: \(error.localizedDescription, privacy: .private)")
        }
    }
}
