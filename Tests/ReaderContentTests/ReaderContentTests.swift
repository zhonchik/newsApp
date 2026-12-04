import XCTest
@testable import ReaderContent

final class ReaderContentTests: XCTestCase {
    let base = "https://publisher.example/news/article"
    let feed = "<img src='https://cdn.example.com/photos/cover.jpg'><p>Summary</p>"
    func testFeedPhotoSurvivesFullTextReplacement() throws {
        let result = try ReaderContent.html(body: "<p>Complete article</p>", feed: feed, baseURL: base)
        XCTAssertTrue(result.contains("cover.jpg"))
        XCTAssertTrue(result.contains("Complete article"))
        XCTAssertFalse(result.contains("Summary"))
    }
    func testMirroredPreviewAndArticlePhotoBothSurvive() throws {
        let result = try ReaderContent.html(body: "<img src='//images.example/photos/cover.jpg'><p>Article</p>", feed: feed, baseURL: base)
        XCTAssertTrue(result.contains("https://images.example/"))
        XCTAssertTrue(result.contains("https://cdn.example.com/"))
    }
    func testArticleImagesAtSamePathRetainDistinctOriginsAndQueryIDs() throws {
        let urls = ["https://cdn.example/image?id=1", "https://cdn.example/image?id=2",
                    "https://another.example/image?id=1"]
        let body = (urls + [urls[0]]).map { "<img src='\($0)'>" }.joined()
        let result = try ReaderContent.html(body: body, feed: "", baseURL: base)
        XCTAssertEqual(result.components(separatedBy: urls[0]).count - 1, 2)
        for url in urls.dropFirst() { XCTAssertEqual(result.components(separatedBy: url).count - 1, 1) }
    }

    func testRepeatedPublisherRenditionsKeepBothPlacementsAndCaption() throws {
        let body = """
        <img src="https://cdn.example.com/render/320x0/photos/cover.jpg">
        <p>Full story</p>
        <figure><img src="https://cdn.example.com/render/1280x0/photos/cover.jpg"><figcaption>The cover photo</figcaption></figure>
        """
        let result = try ReaderContent.html(body: body, feed: feed, baseURL: base)
        let placements = result.components(separatedBy: "Full story")
        XCTAssertEqual(placements.count, 2)
        XCTAssertEqual(placements.map { $0.components(separatedBy: "<img").count - 1 }, [2, 1])
        XCTAssertTrue(result.contains("src=\"https://cdn.example.com/photos/cover.jpg\""))
        XCTAssertTrue(result.contains("<figcaption>"))
        XCTAssertTrue(result.contains("The cover photo"))
        XCTAssertFalse(result.contains("/render/"))
    }

    func testSizedPreviewAndBodyPhotoAreBothRendered() throws {
        let preview = "https://cdn.example.com/render/320x0/photos/cover.jpg"
        let fullSize = "https://cdn.example.com/render/1280x0/photos/cover.jpg"
        let other = "https://cdn.example.com/render/1280x0/other/cover.jpg"
        let result = try ReaderContent.html(
            body: "<p>Story</p><img src='\(fullSize)'><img src='\(other)'>",
            feed: "<img src='\(preview)'>", baseURL: base
        )
        XCTAssertTrue(result.contains(preview))
        XCTAssertTrue(result.contains(fullSize))
        XCTAssertTrue(result.contains(other))
        XCTAssertEqual(result.components(separatedBy: "<img").count, 4)
    }

    func testPictureSourcesAreRemovedWhileVideoSourcesRemain() throws {
        let body = """
        <picture><source type="image/webp" srcset="/cover.webp"><img src="/cover.jpg"></picture>
        <video><source type="video/mp4" src="https://publisher.example/report.mp4"></video>
        """
        let result = try ReaderContent.html(body: body, feed: "", baseURL: base)
        XCTAssertTrue(result.contains("https://publisher.example/cover.jpg"))
        XCTAssertFalse(result.contains("image/webp"))
        XCTAssertEqual(result.components(separatedBy: "<source").count - 1, 1)
        XCTAssertTrue(result.contains("https://publisher.example/report.mp4"))
    }

    func testRepeatedPhotosInOneTelegramMessage() throws {
        let message = "<p>Post</p><img src='/p.jpg'><img src='/p.jpg'>"
        let result = try ReaderContent.html(body: message, feed: message, baseURL: base)
        XCTAssertEqual(result.components(separatedBy: "<img").count - 1, 2)
        let supplemental = try ReaderContent.html(body: "<p>Story</p>", feed: message, baseURL: base)
        XCTAssertEqual(supplemental.components(separatedBy: "<img").count - 1, 2)
    }

    func testTelegramReloadUsesOneCompletePostWhenPhotoSignaturesChange() throws {
        let url = "https://t.me/example_channel/42"
        let old = "<p>Channel preview</p><img src='https://cdn.example/photo?token=old'>"
        let image = "<img src='https://cdn.example/photo?token=new'>"
        for count in 1...2 {
            let current = "<p>Current post</p>" + String(repeating: image, count: count)
            let html = try ReaderContent.html(body: current, feed: old, baseURL: url)
            XCTAssertEqual(html.components(separatedBy: "<img").count - 1, count)
            XCTAssertFalse(html.contains("token=old"))
        }
        let restored = try ReaderContent.html(body: "", feed: old, baseURL: url)
        XCTAssertTrue(restored.contains("Channel preview"))
        XCTAssertEqual(restored.components(separatedBy: "<img").count - 1, 1)
    }

    func testLeadPhotoSurvivesUnrelatedExtractedImages() throws {
        let photo = "https://cdn.example.com/photos/cover-share.png"
        let result = try ReaderContent.html(body: "<img src='https://assets.example/logo.svg'><p>Full story</p>", feed: "<img src='\(photo)'><p>Summary</p>", baseURL: "https://publisher.example/news/article")
        XCTAssertTrue(result.contains(photo))
        XCTAssertTrue(result.contains("Full story"))
        XCTAssertFalse(result.contains("Summary"))
    }
    func testCaptionedLeadAndBylinePrecedeSupplementaryFeedImage() throws {
        let body = "<header><p>By Alex</p></header><figure><img src='/river.jpg'><figcaption>Upper river</figcaption></figure><p>Full story</p>"
        let result = try ReaderContent.html(body: body, feed: feed, baseURL: base)
        let markers = ["By Alex", "river.jpg", "Upper river", "Full story", "cover.jpg"]
        XCTAssertTrue(result.contains("<figcaption>"))
        let positions = try markers.map { try XCTUnwrap(result.range(of: $0)).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
    }
    func testUnsafeFeedMarkupIsNotInserted() throws {
        let result = try ReaderContent.html(body: "<p>Article</p>", feed: "<script>alert(1)</script><img src='javascript:alert(1)'>", baseURL: base)
        XCTAssertFalse(result.contains("script"))
        XCTAssertFalse(result.contains("alert"))
    }
}
