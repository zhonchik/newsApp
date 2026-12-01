import XCTest
@testable import ReaderContent

final class ContentRulesTests: XCTestCase {
    func testDefinitionsStayAttachedToTheirInlineTerms() throws {
        let body = """
        <p>Before <dfn title="A short muscle contraction.">twitch</dfn>, after.
        <dfn title="A short chain of amino acids." onclick="alert(1)">peptide</dfn>.
        <dfn>Word</dfn>.</p>
        """
        for url in ["https://publisher.example/story", "https://another.example/article"] {
            let result = try ReaderContent.html(body: body, feed: "", baseURL: url)
            XCTAssertTrue(result.contains("Before <button type=\"button\" popovertarget=\"reader-definition-0\">twitch</button>"))
            XCTAssertTrue(result.contains("A short muscle contraction.</span>, after."))
            XCTAssertTrue(result.contains("popovertarget=\"reader-definition-1\">peptide</button>"))
            XCTAssertTrue(result.contains("id=\"reader-definition-1\" popover=\"auto\" role=\"note\" aria-label=\"peptide\">A short chain of amino acids.</span>"))
            XCTAssertTrue(result.contains("<dfn>Word</dfn>."))
            XCTAssertEqual(result.components(separatedBy: "A short muscle contraction.").count, 2)
            XCTAssertFalse(result.contains("onclick"))
        }
    }

    func testHiddenPhraseAcrossInlineTagsPreservesFormatting() throws {
        let body = "<p>REPEATED <b>SUBSCRIPTION</b> NOTICE.</p><p><strong>Actual post</strong> with <a href='https://example.com'>link</a>.</p>"
        let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.com/article", hiddenText: "Repeated subscription notice.")
        XCTAssertFalse(result.contains("REPEATED"))
        XCTAssertFalse(result.contains("NOTICE"))
        XCTAssertTrue(result.contains("<strong>Actual post</strong>"))
        XCTAssertTrue(result.contains("https://example.com"))
    }

    func testMarkedAdBlocksAndImageBannersAreRemoved() throws {
        let body = """
        <p>Article before the placement.</p>
        <div aria-label="Реклама"><h2>Ad heading</h2><p>Ad copy</p><img src="/ad.jpg"></div>
        <ad-slot><section>Sponsored block</section></ad-slot>
        <a href="https://ads.example/banner?campaign=one&amp;erid=token"><img src="/banner.jpg"></a>
        <p>Continue with <a href="https://example.com/reference?erid=token">the reference</a>.</p>
        """
        let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.com/story")
        for unwanted in ["Ad heading", "Ad copy", "ad.jpg", "Sponsored block", "banner.jpg"] {
            XCTAssertFalse(result.contains(unwanted), result)
        }
        XCTAssertTrue(result.contains("Article before the placement."))
        XCTAssertTrue(result.contains("the reference"))
    }

    func testDisclosureRemovesTheEntireTrackedMediaBlock() throws {
        let body = """
        <article>
        <p>First paragraph</p>
        <div><small>Реклама</small><h2>Sponsored headline</h2>
        <a href="https://ads.example/offer?erid=token"><img src="/sponsored.jpg">Visit the advertiser</a></div>
        <aside><p>Реклама</p><p>Publisher's glossary definition.</p></aside>
        <p>Last paragraph</p>
        </article>
        """
        let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.com/story")
        XCTAssertFalse(result.contains("Sponsored headline"))
        XCTAssertFalse(result.contains("Visit the advertiser"))
        XCTAssertFalse(result.contains("sponsored.jpg"))
        XCTAssertTrue(result.contains("First paragraph"))
        XCTAssertTrue(result.contains("Publisher's glossary definition."))
        XCTAssertTrue(result.contains("Last paragraph"))
    }

    func testStandalonePlaceholderBeforeLeadPhoto() throws {
        for marker in ["<div hidden><span>as</span></div>", "<p hidden><img src='/placeholder' alt='as'></p>"] {
            let body = "<header><p>Author</p></header>" + marker +
                "<figure><img src='/story.jpg'><figcaption>Photo credit</figcaption></figure><p>Known as a monarch.</p>"
            let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.com/story")
            XCTAssertFalse(result.contains(">as<"))
            XCTAssertFalse(result.contains("/placeholder"))
            for retained in ["Author", "story.jpg", "Photo credit", "Known as a monarch."] {
                XCTAssertTrue(result.contains(retained))
            }
        }
    }

    func testVisibleLeadPhotoWithShortAltSurvivesBesideSecondPhoto() throws {
        let body = "<p>as</p><figure><img src='/first.jpg' alt='as'></figure><figure><img src='/second.jpg'></figure>"
        let result = try ReaderContent.html(body: body, feed: "", baseURL: "https://example.com/story")
        for retained in [">as<", "first.jpg", "second.jpg"] {
            XCTAssertTrue(result.contains(retained), result)
        }
    }

    func testEmptyFilterKeepsOriginalText() throws {
        let result = try ReaderContent.html(body: "<p>Keep this notice</p>", feed: "", baseURL: "https://example.com/article", hiddenText: "")
        XCTAssertTrue(result.contains("Keep this notice"))
    }

    func testTelegramHeadlinePolicy() {
        XCTAssertTrue(ContentRules.isTelegram("https://t.me/channel/42"))
        XCTAssertFalse(ContentRules.isTelegram("https://example.com/story"))
    }
}
