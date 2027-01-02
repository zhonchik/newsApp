import XCTest
import ReaderContent
import SwiftSoup
@testable import ReaderRuntime

private let headlinePhotoPage = """
<title>Field report</title>
<meta property="og:image" content="/cover.jpg">
<article><header><h1>Field report</h1>
  <figure><picture><source srcset="/cover.webp" type="image/webp">
    <img src="/cover.jpg" alt="Survey site"></picture><figcaption>Survey site caption</figcaption></figure>
</header><div><p>The report describes the survey. Local volunteers recorded changes across the site over
several months. The survey team compared observations from each visit, recorded the results in a field
notebook, and discussed the findings with residents before publishing the report.</p>
<img src="/inline.jpg"><p>The findings follow. The team will return next month to measure changes in
water quality and wildlife. Volunteers will repeat the survey at the same sites across the river valley
and compare their observations with the field notes from the first visit.</p></div></article>
"""

private let captionWithCredit = "Survey site caption <small><a href=\"/photographer\"><em>Photo credit</em></a></small>"

final class ArticleExtractionTests: XCTestCase {
    func testVerifiedPageExtractionUsesCapturedHTMLWithoutRefetching() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineCaptionPublisherProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = FeedService(session: session)
        let content = try await service.articleContent(page: headlinePhotoPage, url: "https://publisher.example/report")
        XCTAssertEqual(content.title, "Field report")
        XCTAssertTrue(content.html.contains("Survey site caption"))
        XCTAssertTrue(content.html.contains("cover.jpg"))
    }

    func testHTTPFailurePreservesStatusAndRequestURL() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RejectedArticleProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = FeedService(session: session)
        let raw = "https://publisher.example/missing-story"
        do {
            _ = try await service.fetch(raw)
            XCTFail("Expected the HTTP failure")
        } catch let error as FeedService.HTTPFailure {
            XCTAssertEqual(error.statusCode, 404)
            XCTAssertEqual(error.url.absoluteString, raw)
            XCTAssertTrue(error.localizedDescription.contains("HTTP 404"))
        }
    }

    func testReaderPhotoPlacementsAcrossHeaderAndGalleryLayouts() async throws {
        let url = "https://publisher.example/story"
        let metadata = "<meta property='og:image' content='/cover.jpg'>"
        let text = "<p>\(prose("The report describes the fieldwork."))</p>"
        let masthead = "<header><a href='/'><img src='/logo.svg' alt='as'></a></header>"
        let gallery = """
        <section><h1>Fieldwork</h1>\(text)
        <photo-view data-gallery='{"images":[{"src":"/one.jpg"},{"src":"/two.jpg"},{"src":"/three.jpg"}]}'></photo-view>
        </section>
        """
        let headerPhoto = """
        <article><header><h1>Fieldwork</h1><div><img src='/cover.jpg'></div></header>
        <div>\(text)<img src='/two.jpg'><img src='/cover.jpg'></div></article>
        """
        for (layout, expected) in [(gallery, ["one.jpg", "two.jpg", "three.jpg"]),
                                   (headerPhoto, ["cover.jpg", "two.jpg", "cover.jpg"])] {
            let page = metadata + masthead + layout
            let body = try await FeedService.extractArticle(page: page, url: url)
            let html = try ReaderContent.html(body: body, feed: "", baseURL: url)
            let sources = try SwiftSoup.parseBodyFragment(html).select("img").map { try $0.attr("src") }
            XCTAssertEqual(sources, expected.map { "https://publisher.example/" + $0 })
        }
    }

    func testSiteMastheadIsExcludedWhileStoryHeaderPhotoSurvives() async throws {
        let page = """
        <div><header><a href="/"><img src="/brand.svg" alt="Brand"></a></header>
        <section><header><h1>Survey findings</h1><img src="/survey.jpg" alt="Survey site"></header>
        <p>\(prose("The survey findings follow."))</p></section></div>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        XCTAssertFalse(result.contains("brand.svg"))
        XCTAssertTrue(result.contains("survey.jpg"))
        XCTAssertTrue(result.contains("The survey findings follow."))
    }

    func testHeadlineHeaderPhotoSurvivesAlongsideBodyPhotos() async throws {
        let page = """
        <meta property="og:image" content="https://cdn.example/cover.jpg">
        <article><header><h1>Race report</h1><div><img src="//cdn.example/cover.jpg" alt="Starting grid"></div></header>
        <div><p>\(prose("Race report text."))</p><img src="/race.jpg"><img src="//cdn.example/cover.jpg"></div></article>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/report")
        XCTAssertEqual(result.components(separatedBy: "cover.jpg").count - 1, 2)
        XCTAssertLessThan(try XCTUnwrap(result.range(of: "Starting grid")).lowerBound,
                          try XCTUnwrap(result.range(of: "race.jpg")).lowerBound)
    }

    func testRecoveredResponsiveHeaderPhotoKeepsArticleInNativeReader() async throws {
        let url = try XCTUnwrap(URL(string: "https://publisher.example/report"))
        let credited = headlinePhotoPage.replacingOccurrences(of: "Survey site caption", with: captionWithCredit)
        let creditedWithoutSource = credited.replacingOccurrences(of: #"<source srcset="/cover.webp" type="image/webp">"#, with: "")
        for page in [headlinePhotoPage, credited, creditedWithoutSource] {
            let extracted = try await FeedService.extractArticle(page: page, url: url.absoluteString)
            let document = ReaderDocument(url: url, title: "Field report", html: extracted)
            let rendered = await ReaderPage.prepare(.init(article: document, hiddenText: "", palette: .saved(), version: 0))
            let blocks = try XCTUnwrap(rendered.nativeBody).blocks

            let photos = blocks.compactMap { block -> String? in
                guard case .image(let url, _, _, _) = block else { return nil }
                return url.lastPathComponent
            }
            let captions = blocks.compactMap { block -> [NativeArticleBody.Run]? in
                guard case .text(.caption, let runs) = block else { return nil }
                return runs
            }
            XCTAssertEqual(photos, ["cover.jpg", "inline.jpg"])
            XCTAssertEqual(captions.count, 1)
            let runs = try XCTUnwrap(captions.first)
            if page == headlinePhotoPage {
                XCTAssertEqual(runs.map(\.text).joined(), "Survey site caption")
            } else {
                XCTAssertEqual(runs.map(\.text).joined(), "Survey site caption Photo credit")
                let credit = try XCTUnwrap(runs.first { $0.text == "Photo credit" })
                XCTAssertTrue(credit.italic)
                XCTAssertEqual(credit.link?.absoluteString, "https://publisher.example/photographer")
            }
        }
    }

    func testSavedArticleRecoversMissingCaptionWhenPublisherBecomesReachable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = MediaCache(directory: directory)
        let url = "https://publisher.example/report"
        let subscription = Subscription(name: "Field reports", address: "https://publisher.example/feed", kind: "rss")
        let item = RemoteArticle(id: "report", title: "Field report", url: url, text: "", published: .distantPast, html: "")
        let link = ArticleLink(Article(item: item, subscription: subscription), hiddenText: "")
        let old = CachedArticle(text: "Field report", html: "<picture><source srcset='/cover.webp'><img src='/cover.jpg'></picture><p>Field report</p>",
                                feedHTML: "", revision: 18, publisherTitle: "Field report")
        try await cache.storeArticle(old, key: link.key)

        func makeSession(_ handler: AnyClass) -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [handler]
            return URLSession(configuration: configuration)
        }
        let offline = makeSession(OfflineCaptionPublisherProtocol.self)
        let online = makeSession(CaptionPublisherProtocol.self)
        defer { offline.invalidateAndCancel(); online.invalidateAndCancel() }
        let offlinePreparation = ArticlePreparation(cache: cache, service: FeedService(session: offline))
        let offlineContent = try await offlinePreparation.prepare(link)
        XCTAssertEqual(offlineContent, old)
        let savedDocument = ReaderDocument(link, content: offlineContent)
        let savedPage = await ReaderPage.prepare(.init(article: savedDocument, hiddenText: "", palette: .saved(), version: 0), cache: cache)
        XCTAssertNotNil(savedPage.nativeBody)

        let preparation = ArticlePreparation(cache: cache, service: FeedService(session: online))
        let refreshed = try await preparation.prepare(link)
        XCTAssertEqual(refreshed.revision, ContentRules.revision)
        XCTAssertTrue(refreshed.html.contains("<figcaption>Survey site caption</figcaption>"))
        let reopened = try await offlinePreparation.prepare(link)
        XCTAssertEqual(reopened, refreshed)
    }

    func testArticleMetadataIsOnlyUsedForAnImageFreeStory() async throws {
        let page = """
        <head><script type="application/ld+json">
        {"@type":"NewsArticle","headline":"Field report","image":{"url":"/cover.jpg"}}
        </script></head><article><h1>Field report</h1><p>\(prose("Findings from the survey."))</p>
        <figure><img src="/survey.jpg"><figcaption>Survey site</figcaption></figure></article>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        XCTAssertFalse(result.contains("cover.jpg"))
        XCTAssertTrue(result.contains("survey.jpg"))
        XCTAssertTrue(result.contains("Survey site"))
        let textOnly = page.replacingOccurrences(of: "<img src=\"/survey.jpg\">", with: "")
        let fallback = try await FeedService.extractArticle(page: textOnly, url: "https://publisher.example/story")
        XCTAssertTrue(fallback.contains("cover.jpg"))
    }

    func testPublisherLeadImageFillsImageFreeExtraction() async throws {
        let story = "<article><h1>Race report</h1><p>\(prose("Race report text."))</p></article>"
        let metadata = "<meta property='og:image' content='/media/race.jpg'>"
        let url = "https://publisher.example/story"
        let result = try await FeedService.extractArticle(page: metadata + story, url: url)
        XCTAssertTrue(result.contains("https://publisher.example/media/race.jpg"))
        let illustrated = story.replacingOccurrences(of: "</p>", with: "</p><img src='/action.jpg'>")
        let existing = try await FeedService.extractArticle(page: metadata + illustrated, url: url)
        XCTAssertTrue(existing.contains("action.jpg"))
        XCTAssertFalse(existing.contains("/media/race.jpg"))
    }

    func testExtractionExcludesAdjacentStoryWithMatchingHeadlineStyle() async throws {
        let page = """
        <meta property="og:title" content="Restoring the riverbank">
        <main>
          <section>
            <h1 class="headline large">Restoring the riverbank</h1>
            <p>\(prose("The requested story begins here."))</p>
            <figure><img src="/photos/riverbank.jpg" alt="Restored riverbank"></figure>
            <p>\(prose("The requested story ends here."))</p>
          </section>
          <section>
            <div class="large headline">Surveying the forest</div>
            <p>\(prose("This is the adjacent story."))</p>
          </section>
        </main>
        """

        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")

        XCTAssertTrue(result.contains("The requested story begins here."))
        XCTAssertTrue(result.contains("The requested story ends here."))
        XCTAssertTrue(result.contains("https://publisher.example/photos/riverbank.jpg"))
        XCTAssertFalse(result.contains("Surveying the forest"))
        XCTAssertFalse(result.contains("This is the adjacent story."))
    }

    func testExtractionKeepsContinuationUnderSubheading() async throws {
        let page = """
        <meta property="og:title" content="Restoring the riverbank">
        <main>
          <section>
            <h1 class="headline large">Restoring the riverbank</h1>
            <p>\(prose("The first chapter begins here."))</p>
          </section>
          <section>
            <h2 class="headline large">Measuring the results</h2>
            <p>\(prose("The second chapter continues the same story."))</p>
          </section>
        </main>
        """

        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")

        XCTAssertTrue(result.contains("The first chapter begins here."))
        XCTAssertTrue(result.contains("The second chapter continues the same story."))
    }

    func testExtractionKeepsArticleMetadataAndCaptionButDropsSiteShortcutHint() async throws {
        let page = """
        <meta name="author" content="Morgan Lee"><main><article>
          <h1>The river survey</h1>
          <p>Results from the spring expedition</p>
          <div><a rel="author">Morgan Lee</a></div>
          <photo-view data-gallery='{"images":[{"src":"/photos/river.jpg","caption":"The <i>upper</i> river","credit":"Field team"}]}'></photo-view>
          <p>\(prose("Press Ctrl+Enter in the sample application."))</p>
          <div v-if="desktop">Flag an error by pressing Ctrl+Enter.</div>
        </article></main>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        for text in ["Results from the spring expedition", "Morgan Lee", "<figcaption>The upper river — Field team</figcaption>"] {
            XCTAssertEqual(result.components(separatedBy: text).count, 2)
        }
        XCTAssertTrue(result.contains("https://publisher.example/photos/river.jpg"))
        XCTAssertTrue(result.contains("Press Ctrl+Enter in the sample application."))
        XCTAssertFalse(result.contains("Flag an error"))
    }

    func testExtractionOmitsFooterControlsFromImageOnlyStory() async throws {
        let page = """
        <main><article>
          <figure><img src="https://publisher.example/photo.jpg"><figcaption>Field survey</figcaption></figure>
          <footer><span>Report a typo<br>Press Ctrl+Enter</span><div>Tap to report</div></footer>
        </article></main>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        XCTAssertTrue(result.contains("photo.jpg"))
        XCTAssertTrue(result.contains("Field survey"))
        XCTAssertFalse(result.contains("Report a typo"))
        XCTAssertFalse(result.contains("Tap to report"))
    }

    func testExtractionKeepsUncaptionedGalleryImagesAndRemovesRepeatedTitle() async throws {
        let page = """
        <meta property="og:title" content="River survey"><main><article>
          <h1>River survey</h1><p>\(prose("The survey begins."))</p>
          <photo-view data-gallery='{"images":[{"src":"/one.jpg","caption":null},{"src":"/two.jpg"}]}'></photo-view>
          <h2>Further findings</h2><p>\(prose("The survey continues."))</p>
        </article></main>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        XCTAssertTrue(result.contains("/one.jpg"))
        XCTAssertTrue(result.contains("/two.jpg"))
        XCTAssertTrue(result.contains("Further findings"))
        XCTAssertFalse(result.contains("River survey"))
    }

    func testExtractionExcludesRecommendationsOutsideSemanticArticle() async throws {
        let page = """
        <main><article><h1>River survey</h1><p>\(prose("The requested story."))</p></article>
        <section><h2>Popular Stories</h2>
          <article><h3>Other news</h3><p>\(prose("An unrelated story."))</p></article>
        </section></main>
        """
        let result = try await FeedService.extractArticle(page: page, url: "https://publisher.example/story")
        XCTAssertTrue(result.contains("The requested story."))
        XCTAssertFalse(result.contains("Popular Stories"))
        XCTAssertFalse(result.contains("An unrelated story."))
    }

    private func prose(_ opening: String) -> String {
        opening + """
         Local volunteers recorded changes across the site over several months. The survey team compared observations from each visit, recorded the results in a field notebook, and discussed the findings with residents before publishing the report.
        """
    }
}

private class CaptionPublisherProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(headlinePhotoPage.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class OfflineCaptionPublisherProtocol: CaptionPublisherProtocol {
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
}

private final class RejectedArticleProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
