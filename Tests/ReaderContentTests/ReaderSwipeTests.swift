import XCTest
@testable import ReaderContent

final class ReaderSwipeTests: XCTestCase {
    func testHorizontalNavigationAndNonNavigationDrags() {
        XCTAssertEqual(ReaderSwipe.direction(horizontal: -120, vertical: 20), 1)
        XCTAssertEqual(ReaderSwipe.direction(horizontal: 120, vertical: -20), -1)
        for (x, y) in [(0.0, 300.0), (80, 200), (80, 40), (70, 0), (20, 0)] {
            XCTAssertNil(ReaderSwipe.direction(horizontal: x, vertical: y))
        }
        XCTAssertNil(ReaderSwipe.direction(horizontal: .nan, vertical: 0))
    }
}
