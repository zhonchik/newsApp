import XCTest
@testable import ReaderContent

final class QueueAndRefreshTests: XCTestCase {
    func testReaddedFeedAndTrackingLinksKeepSameArticleIdentity() {
        let first = ArticleIdentity.key(url: "https://example.com/story?utm_source=rss#top", fallback: "old-subscription-guid")
        let again = ArticleIdentity.key(url: "https://example.com/story", fallback: "new-subscription-guid")
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(first, ArticleIdentity.key(url: "https://example.com/other"))
    }
    func testMeaningfulQueryParametersArePreserved() {
        XCTAssertNotEqual(ArticleIdentity.key(url: "https://example.com/article?id=1"), ArticleIdentity.key(url: "https://example.com/article?id=2"))
    }
    func testTemporaryStartupFailureIsRetried() async throws {
        var attempts = 0
        let result = try await NetworkRetry.perform(delay: .zero) {
            attempts += 1
            if attempts == 1 { throw URLError(.networkConnectionLost) }
            return "feed"
        }
        XCTAssertEqual(result, "feed")
        XCTAssertEqual(attempts, 2)
    }
    func testPermanentFailureDoesNotRetry() async {
        var attempts = 0
        do {
            let _: String = try await NetworkRetry.perform(delay: .zero) {
                attempts += 1; throw URLError(.badURL)
            }
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(attempts, 1) }
    }
    func testExplicitOriginalAndLargestResponsiveImage() throws {
        let body = """
        <a href="/full.jpg"><img src="/preview.jpg" width="100" height="60" alt="Photo"></a>
        <img src="/small.jpg" srcset="/medium.jpg 600w, /large.jpg 2400w" alt="Responsive">
        <a href="/story"><img src="/unchanged.jpg"></a>
        """
        let html = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.org/article")
        XCTAssertTrue(html.contains("src=\"https://example.org/full.jpg\""))
        XCTAssertTrue(html.contains("src=\"https://example.org/large.jpg\""))
        XCTAssertTrue(html.contains("data-reader-preview=\"https://example.org/medium.jpg\""))
        XCTAssertTrue(html.contains("src=\"https://example.org/unchanged.jpg\""))
        XCTAssertFalse(html.contains("preview.jpg"))
        XCTAssertFalse(html.contains("width=\"100\""))
        XCTAssertTrue(html.contains("alt=\"Photo\""))
    }

    func testInvalidResponsiveAlternativesKeepSource() throws {
        for srcset in ["javascript:alert(1) 2x", "/a.jpg 2x, /b.jpg 600w", "/a.jpg -1w"] {
            let html = try ReaderContent.html(body: "<img src='/preview.jpg' srcset='\(srcset)'>", feed: "", baseURL: "https://example.org/article")
            XCTAssertTrue(html.contains("src=\"https://example.org/preview.jpg\""))
        }
    }

    func testLinkedArticleImageUsesOriginalFromFeed() throws {
        let original = "https://cdn.example.com/photos/My%20Photo.jpg?version=2"
        let body = "<a href='/related-story'><img src='https://cdn.example.com/render/hash/400x0/photos/My%20Photo.jpg?lossy' alt='Photo'></a><p>Story</p>"
        let feed = "<img src='\(original)'>"
        let result = try ReaderContent.html(body: body, feed: feed, baseURL: "https://publisher.example.com/story")
        XCTAssertEqual(result.components(separatedBy: "<img").count - 1, 1)
        XCTAssertTrue(result.contains(original))
        XCTAssertTrue(result.contains("src=\"\(original)\""))
        XCTAssertTrue(result.contains("data-reader-preview=\"https://cdn.example.com/render/hash/400x0/photos/My%20Photo.jpg?lossy\""))
        XCTAssertTrue(result.contains("href=\"https://publisher.example.com/related-story\""))
        XCTAssertTrue(result.contains("alt=\"Photo\""))
        XCTAssertTrue(result.contains("data-reader-original"))
        XCTAssertTrue(result.contains("Story"))
    }
    func testAdsRemovedWithoutRemovingArticleText() throws {
        let body = "<p>Story discusses advertising.</p><div class='advertisement'><img src='https://example.com/ad.jpg'>Advertisement</div><a data-ad='true' href='https://example.com'>Buy this</a><p>Last paragraph</p>"
        let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://publisher.example/news/story")
        XCTAssertFalse(result.contains("ad.jpg"))
        XCTAssertFalse(result.contains("Buy this"))
        XCTAssertTrue(result.contains("Story discusses advertising"))
        XCTAssertTrue(result.contains("Last paragraph"))
    }

    func testBannerCampaignImagesAreRemovedFromArticleAndFeed() throws {
        let body = """
        <p>Editorial text <a href="/article?utm_medium=banner_top">with a source</a>.</p>
        <a href="/offers?utm_medium=seasonal_banner"><img src="/promo-one.gif"></a>
        <a href="/offers?utm_source=site&amp;utm_medium=banner_bottom"><img src="/promo-two.gif"></a>
        <a href="/article#section?utm_medium=banner"><img src="/figure.jpg"></a>
        <div data-erid="sample"><img src="/paid-placement.jpg"></div>
        <aside class="ad-banner"><iframe src="https://www.youtube.com/embed/abcdefghijk"></iframe></aside>
        """
        let feed = """
        <a href="/offers?utm_medium=banner"><img src="/promo-three.gif"></a>
        <img src="/cover.jpg">
        """
        let result = try ReaderContent.html(body: body, feed: feed, baseURL: "https://publisher.example/story")
        for removed in ["promo-one.gif", "promo-two.gif", "promo-three.gif", "paid-placement.jpg", "abcdefghijk"] {
            XCTAssertFalse(result.contains(removed))
        }
        for retained in ["with a source", "figure.jpg", "cover.jpg"] {
            XCTAssertTrue(result.contains(retained))
        }
    }
}
