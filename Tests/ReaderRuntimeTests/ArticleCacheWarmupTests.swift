import XCTest
@testable import ReaderRuntime

final class ArticleCacheWarmupTests: XCTestCase {
    func testFailedWarmupRetriesAcrossLaunchesUntilOpened() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("queue.json")
        let start = Date(timeIntervalSince1970: 1_000)
        let healthy = link("available")
        let failing = link("unavailable")
        let attempts = Attempts()
        let first = ArticleCacheWarmup(file: file, now: { start })
        await first.discoverUnread([healthy, failing])
        await first.runDue { link, _ in
            await attempts.record(link)
            if link == failing { throw URLError(.timedOut) }
        }
        await first.runDue { _, _ in XCTFail("A retry must wait for its backoff") }

        let reopened = ArticleCacheWarmup(file: file, now: { start.addingTimeInterval(60) })
        await reopened.discoverUnread([healthy, failing])
        await reopened.runDue { link, _ in
            await attempts.record(link)
            throw URLError(.notConnectedToInternet)
        }
        let counts = await attempts.counts
        XCTAssertEqual(counts, [healthy.key: 1, failing.key: 2])

        await reopened.opened(failing.key)
        let afterOpening = ArticleCacheWarmup(file: file, now: { start.addingTimeInterval(600) })
        await afterOpening.discoverUnread([healthy, failing])
        await afterOpening.runDue { _, _ in XCTFail("Opened and completed stories must not be retried") }
    }

    func testOpeningBeforeWarmupStillAllowsTheInitialImagePass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("queue.json")
        let start = Date(timeIntervalSince1970: 1_000)
        let story = link("story")
        let attempts = Attempts()
        let warmup = ArticleCacheWarmup(file: file, now: { start })
        await warmup.enqueue([story])
        await warmup.opened(story.key)
        await warmup.runDue { link, mayContinue in
            let shouldDownload = await mayContinue()
            XCTAssertTrue(shouldDownload)
            await attempts.record(link)
            throw URLError(.timedOut)
        }
        let counts = await attempts.counts
        XCTAssertEqual(counts, [story.key: 1])
        let reopened = ArticleCacheWarmup(file: file, now: { start.addingTimeInterval(600) })
        await reopened.runDue { _, _ in XCTFail("A failed attempt after opening must not be retried") }
    }

    private func link(_ id: String) -> ArticleLink {
        let feed = Subscription(name: "Example", address: "https://example.com/rss", kind: "rss")
        let item = RemoteArticle(id: id, title: id, url: "https://example.com/\(id)", text: "", published: .distantPast)
        return ArticleLink(Article(item: item, subscription: feed), hiddenText: "")
    }
}

private actor Attempts {
    private(set) var counts: [String: Int] = [:]

    func record(_ link: ArticleLink) { counts[link.key, default: 0] += 1 }
}
