import Foundation
import XCTest
@testable import ReaderContent

final class VerificationNavigationTests: XCTestCase {
    func testBlankFramesAreAllowedOnlyInsideThePage() {
        for raw in ["about:blank", "about:srcdoc"] {
            XCTAssertTrue(VerificationNavigation.allows(URL(string: raw), isMainFrame: false))
            XCTAssertFalse(VerificationNavigation.allows(URL(string: raw), isMainFrame: true))
        }
        XCTAssertTrue(VerificationNavigation.allows(URL(string: "https://example.org/check"), isMainFrame: true))
        XCTAssertTrue(VerificationNavigation.allows(URL(string: "https://example.org/check"), isMainFrame: false))
    }
    func testUnsafeSchemesRemainBlocked() {
        for raw in ["http://example.org", "file:///tmp/page", "javascript:alert(1)", "data:text/html,test", "about:config"] {
            XCTAssertFalse(VerificationNavigation.allows(URL(string: raw), isMainFrame: true))
            XCTAssertFalse(VerificationNavigation.allows(URL(string: raw), isMainFrame: false))
        }
        XCTAssertFalse(VerificationNavigation.allows(nil, isMainFrame: false))
    }
    func testRepeatedChallengesStopAndSuccessResetsTheBudget() {
        var attempts = VerificationAttempts()
        XCTAssertTrue(attempts.record(isChallenge: true))
        XCTAssertTrue(attempts.record(isChallenge: true))
        XCTAssertFalse(attempts.record(isChallenge: true))
        XCTAssertTrue(attempts.record(isChallenge: false))
        XCTAssertEqual(attempts.challenges, 0)
        XCTAssertTrue(attempts.record(isChallenge: true))
    }
}
