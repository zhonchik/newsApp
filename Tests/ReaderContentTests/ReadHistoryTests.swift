import XCTest
@testable import ReaderContent

final class ReadHistoryTests: XCTestCase {
    func testSortReadsKeysOnceAndPreservesTies() {
        struct Entry { let id: Int; let read: Bool; let position: Int }
        let entries = (0..<100).map { Entry(id: $0, read: $0 % 2 == 0, position: 1) }
        var readCalls = 0
        var positionCalls = 0
        let ordered = ReadingQueue.ordered(entries, isRead: {
            readCalls += 1
            return $0.read
        }, readPosition: {
            positionCalls += 1
            return $0.position
        }, queuePosition: {
            positionCalls += 1
            return $0.position
        })
        XCTAssertEqual(ordered.map(\.id),
                       entries.filter(\.read).map(\.id) + entries.filter { !$0.read }.map(\.id))
        XCTAssertEqual(readCalls, entries.count)
        XCTAssertEqual(positionCalls, entries.count)
    }

    func testReadHistoryAlwaysPrecedesUnreadRegardlessOfArrivalOrder() {
        struct Entry { let id: String; var read: Bool; var readPosition: Int; let queuePosition: Int }
        var entries = [Entry(id: "early-unread", read: false, readPosition: 0, queuePosition: 1), Entry(id: "read", read: true, readPosition: 1, queuePosition: 2), Entry(id: "later-unread", read: false, readPosition: 0, queuePosition: 3)]
        func order() -> [String] { ReadingQueue.ordered(entries, isRead: { $0.read }, readPosition: { $0.readPosition }, queuePosition: { $0.queuePosition }).map(\.id) }
        XCTAssertEqual(order(), ["read", "early-unread", "later-unread"])
        entries[0].read = true; entries[0].readPosition = 2
        XCTAssertEqual(order(), ["read", "early-unread", "later-unread"])
        entries.append(Entry(id: "new", read: false, readPosition: 0, queuePosition: 4))
        XCTAssertEqual(order(), ["read", "early-unread", "later-unread", "new"])
    }
}
