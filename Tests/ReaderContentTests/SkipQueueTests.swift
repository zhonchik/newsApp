import XCTest
@testable import ReaderContent

final class SkipQueueTests: XCTestCase {
    func testReadStatusReorderingDoesNotMoveSkippedArticle() {
        var order = ["read", "skipped", "next", "later"]
        let displayed = ReadingQueue.preservingOrder(["read", "next", "skipped", "later"], key: { $0 }, order: &order)
        XCTAssertEqual(displayed, ["read", "skipped", "next", "later"])
        XCTAssertEqual(displayed[displayed.firstIndex(of: "next")! - 1], "skipped")
        XCTAssertEqual(displayed[displayed.firstIndex(of: "next")! + 1], "later")
    }
    func testPartialSnapshotsAndNewArrivalsPreserveSequence() {
        var order = ["first", "skipped", "next"]
        XCTAssertEqual(ReadingQueue.preservingOrder(["next", "new"], key: { $0 }, order: &order), ["next", "new"])
        XCTAssertEqual(order, ["first", "skipped", "next", "new"])
        XCTAssertEqual(ReadingQueue.preservingOrder(["next", "first", "skipped", "new", "new"], key: { $0 }, order: &order), order)
    }
}
