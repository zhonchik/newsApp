import XCTest
import SwiftSoup
@testable import ReaderContent

final class VideoAndTelegramTests: XCTestCase {
    func testReplyShowsNewTextThenOriginalLinkThenQuotedText() throws {
        for href in ["https://posts.example/source/7", "javascript:evil()"] {
            let post = try SwiftSoup.parse("""
            <a class="tgme_widget_message_reply" href="\(href)">
              <span class="tgme_widget_message_author_name">Example News</span>
              <div class="tgme_widget_message_text js-message_reply_text"><b>Original excerpt…</b></div>
            </a>
            <div class="tgme_widget_message_text js-message_text"><p>New commentary</p></div>
            <div class="tgme_widget_message_text js-message_text"><p>New commentary</p></div>
            """)
            let message = try TelegramContent.message(in: post)
            XCTAssertEqual(message.text, "New commentary")
            let html = try ReaderContent.html(body: message.html, feed: "", baseURL: "https://posts.example/current/8")
            let doc = try SwiftSoup.parse(html)
            XCTAssertEqual(try doc.text(), "New commentary Original message from Example News Original excerpt…")
            XCTAssertEqual(try doc.select("blockquote b").text(), "Original excerpt…")
            XCTAssertEqual(try doc.select("a").size(), href.hasPrefix("https:") ? 1 : 0)
            if href.hasPrefix("https:") { XCTAssertEqual(try doc.select("a").attr("href"), href) }
        }
    }

    func testReplyWithoutNewTextDoesNotUseQuoteAsTitle() throws {
        let post = try SwiftSoup.parse("<a class='tgme_widget_message_reply' href='https://posts.example/7'><div class='tgme_widget_message_text'>Quoted text</div></a>")
        let message = try TelegramContent.message(in: post)
        XCTAssertEqual(message.text, "")
        XCTAssertTrue(message.html.contains("Quoted text"))
    }

    func testStandaloneForwardedSourceNames() throws {
        for source in [
            "<a class='tgme_widget_message_forwarded_from_name' href='https://source.example/7'>Example &amp; News</a>",
            "<span class='tgme_widget_message_forwarded_from_name'>Example &amp; News</span>"
        ] {
            let post = try SwiftSoup.parse(source + "<div class='tgme_widget_message_text'>Message body</div>")
            let message = try TelegramContent.message(in: post)
            let document = try SwiftSoup.parse(message.html)
            XCTAssertEqual(message.text, "Message body")
            XCTAssertEqual(try document.select("p").first()?.text(), "Forwarded from Example & News")
            XCTAssertEqual(try document.select("a").size(), source.hasPrefix("<a ") ? 1 : 0)
        }
    }

    func testSavedTelegramDuplicatePlayersAreCollapsedWithoutReload() throws {
        let figure = "<figure><video src='https://media.example/clip.mp4'></video><figcaption>Open source</figcaption></figure>"
        let saved = figure + figure + "<p>Message</p>"
        for (body, feed) in [(saved, ""), ("", saved)] {
            let html = try ReaderContent.html(body: body, feed: feed, baseURL: "https://t.me/example/1")
            let doc = try SwiftSoup.parse(html)
            XCTAssertEqual(try doc.select("video").size(), 1)
            XCTAssertEqual(try doc.select("figcaption").size(), 1)
            XCTAssertTrue(try doc.text().contains("Message"))
        }
        let rss = try ReaderContent.html(body: saved, feed: "", baseURL: "https://publisher.example/story")
        XCTAssertEqual(try SwiftSoup.parse(rss).select("video").size(), 2)
    }

    func testTelegramDuplicateVideoSourcesProduceOnePlayerPerClip() throws {
        let post = try SwiftSoup.parse("""
        <video muted autoplay src="https://media.example/one.mp4" poster="https://media.example/poster.jpg"></video>
        <video><source src="https://media.example/one.mp4"></video>
        <video src="https://media.example/two.mp4"></video>
        """)
        let html = try VideoPreview.telegram(post, url: "https://posts.example/123")
        let document = try SwiftSoup.parse(html)
        let videos = try document.select("video")
        XCTAssertEqual(videos.size(), 2)
        XCTAssertEqual(try videos.array().map { try $0.attr("src") },
                       ["https://media.example/one.mp4", "https://media.example/two.mp4"])
        XCTAssertFalse(html.contains("muted"))
        XCTAssertFalse(html.contains("autoplay"))
        XCTAssertEqual(try videos.first()?.attr("poster"), "https://media.example/poster.jpg")
    }

    func testPinNotificationRequiresBothTextAndAnotherKnownArticle() {
        let known = ArticleIdentity.key(url: "https://example.org/posts/1")
        func skipped(_ text: String, _ html: String, url: String = "https://example.org/posts/2") -> Bool {
            TelegramContent.isPinNotification(text: text, html: html, url: url, isKnownArticle: { $0 == known })
        }
        XCTAssertTrue(skipped("Channel PINNED a message", "<a href='/posts/1?utm_source=feed#part'>Story</a>"))
        XCTAssertFalse(skipped("A new story", "<a href='/posts/1'>Story</a>"))
        XCTAssertFalse(skipped("Pinned a message", "<a href='/posts/3'>Unknown story</a>"))
        XCTAssertFalse(skipped("Pinned a message", "<p>No link</p>"))
        XCTAssertFalse(skipped("Pinned a message", "<a href='/posts/1'>Self</a>", url: known))
        XCTAssertFalse(skipped("Unpinned a message", "<a href='/posts/1'>Story</a>"))
        XCTAssertFalse(skipped("Pinned a message", "<a href='javascript:alert(1)'>Story</a>"))
    }

    func testTelegramSelectsOneCopyButPreservesIntentionalRepetition() throws {
        let post = try SwiftSoup.parse("""
        <div class="tgme_widget_message_text"><b>Hello</b><br>Hello</div>
        <div class="tgme_widget_message_text"><b>Hello</b><br>Hello</div>
        """)
        let message = try TelegramContent.message(in: post)
        XCTAssertEqual(message.text, "Hello Hello")
        XCTAssertEqual(message.html.components(separatedBy: "<b>").count - 1, 1)
    }
    func testForwardedSourceIsPreservedOnceAndSanitized() throws {
        let post = try SwiftSoup.parse("""
        <div class="tgme_widget_message_forwarded_from">Forwarded from <a href="https://source.example/post/7" onclick="evil()">Example &amp; News</a></div>
        <div class="tgme_widget_message_forwarded_from">Forwarded from duplicate</div>
        <div class="tgme_widget_message_text"><b>Story</b></div>
        """)
        let message = try TelegramContent.message(in: post)
        XCTAssertEqual(message.text, "Story")
        let html = try ReaderContent.html(body: message.html, feed: "", baseURL: "https://reader.example/story")
        let document = try SwiftSoup.parse(html)
        XCTAssertEqual(try document.select("p").first()?.text(), "Forwarded from Example & News")
        XCTAssertEqual(try document.select("a").attr("href"), "https://source.example/post/7")
        XCTAssertFalse(html.contains("duplicate"))
        XCTAssertFalse(html.contains("onclick"))
        XCTAssertTrue(html.contains("<b>Story</b>"))
    }

    func testForwardedPrivateSourceAndUnsafeLinksRemainPlainTextWithoutMessageBody() throws {
        for source in ["Private author", "<a href='javascript:evil()'>Private author</a>"] {
            let post = try SwiftSoup.parse("<div class='tgme_widget_message_forwarded_from'>Forwarded from \(source)</div><video></video>")
            let message = try TelegramContent.message(in: post)
            let document = try SwiftSoup.parse(message.html)
            XCTAssertEqual(message.text, "")
            XCTAssertEqual(try document.text(), "Forwarded from Private author")
            XCTAssertTrue(try document.select("a").isEmpty())
        }
        XCTAssertEqual(try TelegramContent.message(in: SwiftSoup.parse("<video></video>")).html, "")
    }

    func testYouTubeURLFormsAndUntrustedHosts() {
        for url in ["https://youtu.be/abcdefghijk?t=3", "https://www.youtube.com/watch?v=abcdefghijk", "https://youtube.com/shorts/abcdefghijk", "https://www.youtube-nocookie.com/embed/abcdefghijk"] {
            XCTAssertEqual(VideoPreview.youtubeID(url), "abcdefghijk")
        }
        XCTAssertNil(VideoPreview.youtubeID("https://youtube.com.evil.test/watch?v=abcdefghijk"))
        XCTAssertNil(VideoPreview.youtubeID("https://youtube.com/watch?v=invalid"))
    }
    func testEmbedBecomesOneAllowlistedPlayerAcrossFeedAndBody() throws {
        let embed = "<iframe src='https://www.youtube.com/embed/abcdefghijk'></iframe>"
        let html = try ReaderContent.html(body: embed, feed: embed, baseURL: "https://example.com/story")
        XCTAssertTrue(html.contains("https://www.youtube-nocookie.com/embed/abcdefghijk"))
        XCTAssertEqual(html.components(separatedBy: "Open on YouTube").count - 1, 0)
        XCTAssertEqual(html.components(separatedBy: "<iframe").count - 1, 1)
    }
    func testInlineTelegramVideoAndPublisherSanitization() throws {
        let post = try SwiftSoup.parse("<video src='https://cdn.example.com/movie.mp4' poster='https://cdn.example.com/poster.jpg'></video>")
        let media = try VideoPreview.telegram(post, url: "https://t.me/channel/12")
        let html = try ReaderContent.html(body: media + "<script>alert(1)</script><iframe src='https://evil.example'></iframe><video autoplay onplay='alert(1)' src='javascript:evil'></video>", feed: "", baseURL: "https://t.me/channel/12")
        XCTAssertTrue(html.contains("<video"))
        XCTAssertTrue(html.contains("movie.mp4"))
        XCTAssertTrue(html.contains("controls"))
        XCTAssertFalse(html.contains("<script"))
        XCTAssertFalse(html.contains("<iframe"))
        XCTAssertFalse(html.contains("javascript:"))
        XCTAssertFalse(html.contains("onplay"))
        XCTAssertFalse(html.contains("autoplay"))
    }
    func testTelegramVideoPreservesDeclaredAndPreviewProportions() throws {
        for (markup, width, height) in [
            ("<video width='1080' height='1920' src='https://cdn.example.com/movie.mp4'></video>", "1080.0", "1920.0"),
            ("<div><div class='tgme_widget_message_video_wrap' style='width:1080px;padding-top:133.333%'><video src='https://cdn.example.com/movie.mp4'></video></div></div>", "100.0", "133.333"),
            ("<video width='800' height='800' src='https://cdn.example.com/movie.mp4'></video>", "800.0", "800.0")
        ] {
            let post = try SwiftSoup.parse(markup)
            let media = try VideoPreview.telegram(post, url: "https://example.org/post")
            let html = try ReaderContent.html(body: media, feed: "", baseURL: "https://example.org/post")
            let video = try XCTUnwrap(SwiftSoup.parse(html).select("video").first())
            XCTAssertEqual(try video.attr("width"), width)
            XCTAssertEqual(try video.attr("height"), height)
        }
    }

    func testYouTubeLinksBecomeOnlyOnePlayerPerVideo() throws {
        let body = """
        <p>Introduction</p>
        <a href="https://youtube.com/live/abcdefghijk">https://youtube.com/live/abcdefghijk</a>
        <a href="https://youtu.be/abcdefghijk">Open on YouTube</a>
        <a href="https://youtube.com/watch?v=abcdefghijk">A useful discussion</a>
        <a href="https://youtube.com/watch?v=lmnopqrstuv">https://youtube.com/watch?v=lmnopqrstuv</a>
        <a href="https://youtube.com/@example">Channel</a>
        """
        let html = try ReaderContent.html(body: body, feed: body, baseURL: "https://example.org/post")
        let doc = try SwiftSoup.parse(html)
        XCTAssertEqual(try doc.select("iframe").size(), 2)
        XCTAssertEqual(try doc.select("a").size(), 1)
        XCTAssertTrue(html.contains("A useful discussion"))
        XCTAssertTrue(html.contains("Introduction"))
        XCTAssertFalse(html.contains("Open on YouTube"))
        XCTAssertFalse(html.contains("youtu.be/"))
        let repeated = try ReaderContent.html(body: html, feed: "", baseURL: "https://example.org/post")
        XCTAssertEqual(try SwiftSoup.parse(repeated).select("iframe").size(), 2)
    }

    func testMediaCacheURLsAndByteRanges() {
        let original = "https://cdn.example.com/movie.mp4?token=abc%2Fxyz"
        let cached = MediaRequest.cachedURL(original)!
        XCTAssertEqual(MediaRequest.remoteURL(URL(string: cached)!)?.absoluteString, original)
        XCTAssertNil(MediaRequest.cachedURL("file:///etc/passwd"))
        XCTAssertEqual(MediaRequest.range(nil, size: 100), 0..<100)
        XCTAssertEqual(MediaRequest.range("bytes=0-1", size: 100), 0..<2)
        XCTAssertEqual(MediaRequest.range("bytes=90-", size: 100), 90..<100)
        XCTAssertEqual(MediaRequest.range("bytes=-10", size: 100), 90..<100)
        XCTAssertEqual(MediaRequest.range("bytes=90-999", size: 100), 90..<100)
        XCTAssertNil(MediaRequest.range("bytes=100-", size: 100))
        XCTAssertNil(MediaRequest.range("bytes=4-2", size: 100))
        XCTAssertNil(MediaRequest.range("bytes=0-1,5-9", size: 100))
    }
    func testTelegramVideoPreviewAndMissingPoster() throws {
        let post = try SwiftSoup.parse("<video poster='https://cdn.example.com/poster.jpg'></video>")
        let card = try VideoPreview.telegram(post, url: "https://t.me/channel/12")
        let html = try ReaderContent.html(body: card, feed: card, baseURL: "https://t.me/channel/12")
        XCTAssertTrue(html.contains("poster.jpg"))
        XCTAssertTrue(html.contains("Watch video on Telegram"))
        let unsafe = try SwiftSoup.parse("<video poster='javascript:alert(1)'></video>")
        XCTAssertFalse(try VideoPreview.telegram(unsafe, url: "https://t.me/channel/12").contains("javascript:"))
        let noPoster = try SwiftSoup.parse("<div class='tgme_widget_message_video_player'></div>")
        XCTAssertTrue(try VideoPreview.telegram(noPoster, url: "https://t.me/channel/12").contains("Watch video"))
    }
}
