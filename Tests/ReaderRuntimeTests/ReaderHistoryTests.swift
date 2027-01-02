import Observation
import XCTest
import os
import ReaderContent
@testable import ReaderRuntime

final class ReaderHistoryTests: XCTestCase {
    private func document(_ path: String) -> ReaderDocument {
        ReaderDocument(url: URL(string: "https://publisher.example/" + path)!, title: path, html: "<p>Saved content for \(path)</p>")
    }
    func testSkippedQueueOrderSurvivesNavigationAndHistoryRoundTrip() throws {
        var history = ReaderHistory()
        history.select(document("first"))
        history.queueOrder = ["first", "skipped", "next"]
        history.select(document("next"))
        history.push(document("linked"))
        history.home()
        let data = try JSONEncoder().encode(history)
        let restored = try JSONDecoder().decode(ReaderHistory.self, from: data)
        XCTAssertEqual(restored.queueOrder, ["first", "skipped", "next"])
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "queueOrder")
        let oldData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(ReaderHistory.self, from: oldData).queueOrder)
    }

    func testBackgroundWriterRejectsOlderSnapshots() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("history.json")
        let writer = ReaderHistoryWriter()
        var old = ReaderHistory()
        let root = document("root")
        old.select(root)
        var newest = old
        newest.scroll(key: root.key, offset: 420)
        try await writer.save(newest, to: file, revision: 2)
        try await writer.save(old, to: file, revision: 1)
        let restored = try JSONDecoder().decode(ReaderHistory.self, from: Data(contentsOf: file))
        XCTAssertEqual(restored, newest)
        var next = newest
        next.push(document("linked"))
        try await writer.save(next, to: file, revision: 3)
        XCTAssertEqual(try JSONDecoder().decode(ReaderHistory.self, from: Data(contentsOf: file)), next)
    }

    func testNestedVisitsPopAndHomeRestoreOffsets() {
        let root = document("root"), first = document("first"), second = document("second")
        var history = ReaderHistory()
        history.select(root); history.scroll(key: root.key, offset: 240)
        history.push(first); history.scroll(key: first.key, offset: 510)
        history.push(second); history.scroll(key: second.key, offset: 890)
        XCTAssertTrue(history.back())
        XCTAssertEqual(history.current?.document, first)
        XCTAssertEqual(history.current?.offset, 510)
        history.home()
        XCTAssertEqual(history.current?.document, root)
        XCTAssertEqual(history.current?.offset, 240)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertFalse(history.back(), "At the root, Back must fall through to the previous queue article")
        XCTAssertEqual(history.current?.document, root)
    }
    func testPersistenceIncludesBodiesAndEveryPosition() throws {
        let root = document("root"), child = document("child")
        var history = ReaderHistory()
        history.select(root); history.scroll(key: root.key, offset: 123)
        history.push(child); history.scroll(key: child.key, offset: 456)
        let restored = try JSONDecoder().decode(ReaderHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored, history)
        XCTAssertEqual(restored.root?.html, root.html)
        XCTAssertEqual(restored.current?.document.html, child.html)
        XCTAssertEqual(restored.entries.map(\.offset), [123, 456])
    }

    func testBackgroundRestoreReadsLongLinkedSessionWrittenInExistingFormat() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let root = document("root")
        let body = String(repeating: "<p>Saved paragraph in an offline article.</p>", count: 8_000)
        let child = document("linked").replacingContent(title: "Linked", html: body)
        var session = ReaderHistory()
        session.select(root)
        session.scroll(key: root.key, offset: 320)
        session.push(child)
        session.scroll(key: child.key, offset: 2_000)
        try JSONEncoder().encode(session).write(to: file, options: .atomic)

        let saved = await Task.detached { ReaderHistory.load(from: file) }.value
        let restored = try XCTUnwrap(saved)
        XCTAssertEqual(restored, session)
        XCTAssertEqual(restored.current?.document.html, body)
        XCTAssertEqual(restored.entries.map(\.offset), [320, 2_000])
    }
    func testNewQueueSelectionDiscardsPreviousHistoryAndPositions() {
        var history = ReaderHistory()
        let root = document("root"), next = document("next")
        history.select(root); history.scroll(key: root.key, offset: 900)
        history.push(document("child"))
        history.select(next)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.current?.document, next)
        XCTAssertEqual(history.current?.offset, 0)
        history.scroll(key: root.key, offset: 700) // A disappearing view cannot change the new selection.
        XCTAssertEqual(history.current?.offset, 0)
    }
    func testEmptySnapshotDoesNotReplaceSavedRootOrLinkedContent() throws {
        let root = document("root"), child = document("child")
        var history = ReaderHistory()
        history.select(root); history.scroll(key: root.key, offset: 80)
        history.push(child); history.scroll(key: child.key, offset: 260)
        let before = history
        let empty = LibrarySnapshot(articles: [], subscriptions: [], savedKey: "")
        XCTAssertEqual(history.restoredSelection(root.key, snapshot: empty), root.key)
        XCTAssertEqual(history, before)
        let restored = try JSONDecoder().decode(ReaderHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored.current?.document.html, child.html)
        XCTAssertEqual(restored.entries.map(\.offset), [80, 260])
    }

    func testReloadPreservesPositionAndRepeatedURLsHaveIndependentVisits() {
        let root = document("same"), repeatVisit = document("same")
        XCTAssertNotEqual(root.key, repeatVisit.key)
        var history = ReaderHistory()
        history.select(root); history.scroll(key: root.key, offset: 90)
        history.select(root.replacingContent(title: "Updated", html: "<p>Updated body</p>"))
        XCTAssertEqual(history.current?.offset, 90)
        history.push(repeatVisit); history.scroll(key: repeatVisit.key, offset: 340)
        history.scroll(key: repeatVisit.key, offset: .nan)
        XCTAssertEqual(history.current?.offset, 340)
        history.back()
        XCTAssertEqual(history.current?.offset, 90)
        XCTAssertEqual(history.current?.document.title, "Updated")
    }

    @MainActor func testFeedRefreshInvalidatesUnreadStatusWithoutInvalidatingTheDisplayedArticle() {
        let subscription = Subscription(name: "Example", address: "https://publisher.example/feed.xml", kind: "rss")
        func articleLink(_ story: String, hiddenText: String = "") -> ArticleLink {
            let item = RemoteArticle(id: story, title: story, url: "https://publisher.example/\(story)", text: "", published: Date())
            let article = Article(item: item, subscription: subscription)
            return ArticleLink(article, hiddenText: hiddenText)
        }
        let active = articleLink("active", hiddenText: "From saved session")
        let arrivals = (0..<32).map { articleLink("arrival-\($0)") }
        let document = ReaderDocument(active, content: CachedArticle(text: "Long story", html: "<p>Long story</p>", feedHTML: ""))
        let feeds = ReaderFeedState()
        feeds.publish(LibrarySnapshot(articles: [active], subscriptions: [], savedKey: active.key), displaying: document)

        let displayChanged = OSAllocatedUnfairLock(initialState: false)
        let countChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = feeds.displayedHiddenText } onChange: { displayChanged.withLock { $0 = true } }
        withObservationTracking { _ = feeds.unreadCount } onChange: { countChanged.withLock { $0 = true } }

        feeds.updating = true
        feeds.message = "Updating subscriptions"
        feeds.publish(LibrarySnapshot(articles: [active] + arrivals, subscriptions: [], savedKey: active.key), displaying: document)
        feeds.updating = false
        XCTAssertEqual(feeds.unreadCount, 33)
        XCTAssertTrue(countChanged.withLock { $0 })
        XCTAssertFalse(displayChanged.withLock { $0 })

        let updated = articleLink("active", hiddenText: "New filter")
        feeds.publish(LibrarySnapshot(articles: [updated] + arrivals, subscriptions: [], savedKey: active.key), displaying: document)
        XCTAssertTrue(displayChanged.withLock { $0 })
        XCTAssertEqual(feeds.displayedHiddenText, "New filter")

        feeds.publish(LibrarySnapshot(articles: arrivals, subscriptions: [], savedKey: ""), displaying: document)
        XCTAssertEqual(feeds.displayedHiddenText, "New filter")
        feeds.updateFilter(for: self.document("linked"))
        XCTAssertEqual(feeds.displayedHiddenText, "")
    }
}
