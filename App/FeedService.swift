#if SWIFT_PACKAGE
import ReaderContent
#endif
import Foundation
import SwiftSoup
import WebKit

actor FeedService {
    struct HTTPFailure: LocalizedError {
        let statusCode: Int
        let url: URL
        var errorDescription: String? {
            "The server returned HTTP \(statusCode) (\(HTTPURLResponse.localizedString(forStatusCode: statusCode)))."
        }
    }

    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()
    private let session: URLSession?

    init(session: URLSession? = nil) {
        self.session = session
    }

    func itemsWithRetry(address: String, kind: String) async throws -> [RemoteArticle] {
        try await NetworkRetry.perform { try await items(address: address, kind: kind) }
    }

    func fetch(_ raw: String) async throws -> Data {
        guard let url = URL(string: raw), url.scheme == "https" else { throw URLError(.badURL) }
        var request = URLRequest(url: url); request.timeoutInterval = 15
        let (bytes, response) = try await (session ?? Self.defaultSession).bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw HTTPFailure(statusCode: http.statusCode, url: http.url ?? url)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 5 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
    func items(address: String, kind: String) async throws -> [RemoteArticle] {
        if kind == "telegram" {
            let channel = address.replacingOccurrences(of: "@", with: "")
            guard channel.range(of: "^[A-Za-z0-9_]{5,32}$", options: .regularExpression) != nil else { throw URLError(.badURL) }
            let data = try await fetch("https://t.me/s/" + channel)
            let doc = try SwiftSoup.parse(String(decoding: data, as: UTF8.self))
            return try doc.select(".tgme_widget_message").compactMap { post in
                let id = try post.attr("data-post")
                let message = try TelegramContent.message(in: post)
                let text = message.text
                let video = try VideoPreview.telegram(post, url: "https://t.me/" + id)
                guard !text.isEmpty || !video.isEmpty else { return nil }
                guard !id.isEmpty, let date = Self.date(try post.select("time").attr("datetime")) else { return nil }
                return RemoteArticle(id: id, title: text.isEmpty ? "Telegram video" : String(text.prefix(100)), url: "https://t.me/" + id, text: text, published: date, html: (try Self.telegramImages(post)) + message.html + video)
            }
        }
        let data = try await fetch(address)
        return try FeedParser.parse(data)
    }
    func articleText(url: String) async throws -> String {
        try await articleContent(url: url).html
    }
    func articleContent(url: String) async throws -> (title: String, html: String) {
        let telegram = ContentRules.isTelegram(url)
        let data = try await fetch(telegram ? url + "?embed=1" : url)
        return try await articleContent(page: String(decoding: data, as: UTF8.self), url: url)
    }

    func articleContent(page: String, url: String) async throws -> (title: String, html: String) {
        let telegram = ContentRules.isTelegram(url)
        let metadata = try SwiftSoup.parse(page, url)
        let title = try metadata.select("meta[property=og:title]").first()?.attr("content") ?? metadata.title()
        if telegram {
            let document = try SwiftSoup.parse(page, url)
            guard let post = try document.select(".tgme_widget_message").first() else { throw URLError(.cannotParseResponse) }
            let message = try TelegramContent.message(in: post)
            let html = (try Self.telegramImages(post)) + message.html + (try VideoPreview.telegram(post, url: url))
            guard !html.isEmpty else { throw URLError(.cannotParseResponse) }
            return (title.isEmpty ? "Linked article" : title, html)
        }
        return (title.isEmpty ? "Linked article" : title, try await Self.extractArticle(page: page, url: url))
    }

    static func extractArticle(page: String, url: String) async throws -> String {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let resource = bundle.url(forResource: "Readability", withExtension: "js") else { throw URLError(.fileDoesNotExist) }
        let library = try String(contentsOf: resource, encoding: .utf8)
        let encoded = String(data: try JSONSerialization.data(withJSONObject: [page, ContentRules.adSelector, ContentRules.adLabels, ContentRules.adDisclosureSelector, ContentRules.adBlockSelector, ContentRules.bannerLinkPattern]), encoding: .utf8)!
        let script = library + """

        const [page, adSelector, adLabels, adDisclosureSelector, adBlockSelector, bannerLinkPattern] = \(encoded);
        const doc = new DOMParser().parseFromString(page, 'text/html');
        const base = doc.createElement('base');
        base.href = document.baseURI;
        doc.head.appendChild(base);
        for (const hidden of doc.querySelectorAll('[hidden]')) hidden.remove();
        for (const ad of doc.querySelectorAll(adSelector)) ad.remove();
        for (const element of doc.querySelectorAll('[aria-label]')) {
          if (adLabels.includes(element.getAttribute('aria-label').trim().toLowerCase())) element.remove();
        }
        const bannerLink = new RegExp(bannerLinkPattern, 'i');
        for (const label of doc.querySelectorAll(adDisclosureSelector)) {
          const block = label.parentElement;
          if (!block?.matches(adBlockSelector) || !adLabels.includes(label.textContent.trim().toLowerCase())) continue;
          if ([...block.querySelectorAll('a[href]:has(img, video, picture)')]
            .some(link => bannerLink.test(link.getAttribute('href')))) block.remove();
        }
        for (const link of doc.querySelectorAll('a[href]:has(img)')) {
          if (!link.textContent.trim() && bannerLink.test(link.getAttribute('href'))) link.remove();
        }
        // Readability can merge neighboring stories when they share the same layout.
        const normalizeTitle = value => value?.replace(/\\s+/g, ' ').trim();
        const pageTitles = new Set([
          doc.querySelector('meta[property="og:title"]')?.content,
          doc.querySelector('meta[name="twitter:title"]')?.content,
          doc.title
        ].map(normalizeTitle).filter(Boolean));
        const topHeading = 'h1, [role="heading"][aria-level="1"]';
        const articleElement = 'article, [role="article"]';
        const headings = [...doc.querySelectorAll(topHeading)]
          .filter(heading => pageTitles.has(normalizeTitle(heading.textContent)));
        if (headings.length === 1) {
          const heading = headings[0];
          const article = heading.closest(articleElement) || heading.closest('section');
          const next = article?.nextElementSibling;
          if (article?.querySelector('p') && next?.matches(articleElement + ', section') && next.querySelector('p')) {
            // Some layouts use the main headline's classes on a plain element in the preview.
            const classes = [...heading.classList];
            const hasOtherTitle = [...next.querySelectorAll(topHeading + ', div[class]')].some(candidate => {
              const title = normalizeTitle(candidate.textContent);
              if (!title || pageTitles.has(title)) return false;
              if (candidate.matches(topHeading)) return true;
              return classes.length > 0 && candidate.classList.length === classes.length &&
                classes.every(name => candidate.classList.contains(name)) && !candidate.querySelector('p');
            });
            if (hasOtherTitle) next.remove();
          }
        }
        // Keep inline labels and inert definitions together through extraction.
        for (const template of doc.querySelectorAll('template')) {
          const component = template.parentElement;
          const label = component?.getAttribute('text')?.trim();
          if (!label || !component.localName.includes('-')) continue;
          const definition = doc.createElement('dfn');
          definition.textContent = label;
          definition.title = template.content.textContent.trim();
          component.replaceWith(definition);
        }
        const heading = headings.length === 1 ? headings[0] : doc.querySelector('h1');
        // A page masthead can be scored alongside the story in a shared wrapper.
        for (const header of doc.querySelectorAll('header, [role="banner"]')) {
          if (heading && !header.contains(heading) &&
              !header.closest('article, [role="article"], main, [role="main"], section, aside, nav')) header.remove();
        }
        const deck = heading?.nextElementSibling;
        const summary = doc.querySelector('meta[property="og:description"]')?.content;
        const author = doc.querySelector('meta[name="author"]')?.content?.trim();
        const followedByAuthor = author && normalizeTitle(deck?.nextElementSibling?.textContent) === normalizeTitle(author);
        const subtitle = deck && (deck.matches('[itemprop="alternativeHeadline"], .subtitle, .subheadline') ||
          (deck.matches('p') && (followedByAuthor || normalizeTitle(deck.textContent) === normalizeTitle(summary))))
          ? deck.textContent.trim() : '';
        // A shortcut hint inside a conditional UI element belongs to the source site's controls.
        for (const hint of doc.querySelectorAll('[v-if], [v-show], [hidden], [aria-hidden="true"]')) {
          if (!hint.childElementCount && hint.textContent.trim().length <= 200 &&
              /(?:Ctrl|Control|Cmd|Command)\\s*\\+\\s*(?:Enter|Return)/i.test(hint.textContent)) hint.remove();
        }
        // Recover figures from inert media components that supply image records as JSON.
        const scope = heading?.closest('article, section, main') || doc.body;
        for (const element of scope.querySelectorAll('*')) {
          if (!(element instanceof HTMLUnknownElement) && !element.localName.includes('-')) continue;
          if (element.childElementCount || element.textContent.trim()) continue;
          for (const attr of element.attributes) {
            if (!attr.value.trimStart().startsWith('{')) continue;
            let data;
            try { data = JSON.parse(attr.value); } catch { continue; }
            const items = data.items || data.images;
            if (!Array.isArray(items)) continue;
            const figures = [];
            for (const item of items) {
              const src = item?.img || item?.src || item?.image;
              const label = item?.caption || item?.subtitle || item?.description;
              if (typeof src !== 'string') continue;
              let url;
              try { url = new URL(src, base.href); } catch { continue; }
              if (url.protocol !== 'https:') continue;
              const fig = doc.createElement('figure');
              const img = doc.createElement('img');
              img.src = url.href;
              const caption = doc.createElement('figcaption');
              const text = new DOMParser().parseFromString(typeof label === 'string' ? label : '', 'text/html').body.textContent.trim();
              const credit = Object.entries(item).find(([key, value]) =>
                /^(?:credit|copyright)/i.test(key) && typeof value === 'string' && value.trim() && !/^https?:/i.test(value));
              caption.textContent = [text, credit?.[1]].filter(Boolean).join(' — ');
              fig.append(img, caption);
              figures.push(fig);
            }
            if (figures.length) { element.replaceWith(...figures); break; }
          }
        }
        // Remove footer controls before Readability scores nodes or the image fallback copies them.
        for (const footer of doc.querySelectorAll('footer, [role="contentinfo"]')) footer.remove();
        // A semantic article boundary excludes sibling recommendations and sidebars.
        const primaryArticle = heading?.closest(articleElement);
        if (primaryArticle && primaryArticle.querySelector('p')) {
          doc.body.replaceChildren(primaryArticle);
        }
        const main = doc.querySelector('main, [role="main"], article');
        const imageFallback = main?.querySelector('img') ? main.innerHTML : '';
        const headline = normalizeTitle(heading?.textContent);
        // Readability can keep the story text while dropping a separate lead-photo container.
        const imageMeta = doc.head.querySelector('meta[property="og:image:secure_url"], meta[property="og:image"]')
          || doc.head.querySelector('meta[name="twitter:image"]');
        let storyPhoto;
        for (const script of doc.head.querySelectorAll('script[type="application/ld+json"]')) {
          let data;
          try { data = JSON.parse(script.textContent); } catch { continue; }
          const records = Array.isArray(data) ? data : data?.['@graph'] || [data];
          if (!Array.isArray(records)) continue;
          const story = records.find(record => record && headline &&
            normalizeTitle(record.headline) === headline &&
            [record['@type']].flat().some(type => ['Article', 'NewsArticle', 'BlogPosting'].includes(type)));
          const image = Array.isArray(story?.image) ? story.image[0] : story?.image;
          const candidate = typeof image === 'string' ? image : image?.contentUrl || image?.url;
          if (typeof candidate === 'string' && candidate.trim()) { storyPhoto = candidate; break; }
        }
        const declaredPhoto = storyPhoto || imageMeta?.content.trim();
        // Readability can discard the headline header while retaining the article body.
        // Track this placement separately from later uses of the same image URL.
        const storyHeader = heading?.closest('header');
        const headerImage = primaryArticle?.contains(storyHeader) && declaredPhoto
          ? Array.from(storyHeader.querySelectorAll('img[src]')).find(img => {
              try { return new URL(img.getAttribute('src'), base.href).href === new URL(declaredPhoto, base.href).href; }
              catch { return false; }
            }) : null;
        const headerFigure = headerImage?.closest('figure');
        const headerPhoto = headerImage && (storyHeader.contains(headerFigure) ? headerFigure
          : headerImage.closest('picture') || headerImage).cloneNode(true);
        if (headerImage) headerImage.setAttribute('data-reader-header-photo', '');
        const parsed = new Readability(doc).parse();
        const result = doc.createElement('div');
        result.innerHTML = parsed?.content || imageFallback;
        if (headerPhoto && result.textContent.trim()) {
          const retained = result.querySelector('img[data-reader-header-photo]');
          if (retained) retained.removeAttribute('data-reader-header-photo');
          else result.prepend(headerPhoto);
        }
        if (declaredPhoto && result.textContent.trim() && !result.querySelector('img, picture, video')) {
          let photo;
          try { photo = new URL(declaredPhoto, base.href); } catch {}
          if (photo?.protocol === 'https:' && !photo.username && !photo.password) {
            const img = doc.createElement('img');
            img.src = photo.href;
            result.prepend(img);
          }
        }
        // Readability can downgrade the source h1 to h2; the reader supplies the title.
        for (const node of result.querySelectorAll('h1, h2, [role="heading"][aria-level="1"]')) {
          if (headline && normalizeTitle(node.textContent) === headline) node.remove();
        }
        if (result.childNodes.length) {
          const header = doc.createElement('header');
          for (const value of [subtitle, author || parsed?.byline]) {
            const text = value?.trim();
            if (!text || [...header.children].some(line => line.textContent === text)) continue;
            const existing = [...result.querySelectorAll('p, div, [rel~=author]')].filter(node =>
              !node.querySelector('img, figure, video') && normalizeTitle(node.textContent) === normalizeTitle(text));
            for (const node of existing) node.remove();
            const line = doc.createElement('p');
            line.textContent = text;
            header.append(line);
          }
          if (header.childElementCount) result.prepend(header);
        }
        result.innerHTML;
        """
        let extractor = await ArticleExtractor()
        let html = try await extractor.extract(script: script, url: url)
        return html.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func telegramImages(_ post: Element) throws -> String {
        var html = ""
        for photo in try post.select(".tgme_widget_message_photo_wrap") {
            let style = try photo.attr("style")
            if let expression = try? NSRegularExpression(pattern: "url\\(['\"]?(.*?)['\"]?\\)"),
               let match = expression.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)),
               let range = Range(match.range(at: 1), in: style) {
                let source = String(style[range]).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
                html += "<p><img src=\"\(source)\"></p>"
            }
        }
        return html
    }
    static func date(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let date = iso.date(from: raw) { return date }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
}

final class FeedParser: NSObject, XMLParserDelegate {
    private var items: [RemoteArticle] = []
    private var fields: [String: String] = [:]
    private var element: String?
    private var entryDepth = 0
    static func parse(_ data: Data) throws -> [RemoteArticle] {
        let delegate = FeedParser(), parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false; parser.delegate = delegate
        guard parser.parse() else { throw parser.parserError ?? URLError(.cannotParseResponse) }
        return delegate.items
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        guard entryDepth > 0 else {
            if name == "item" || name == "entry" { entryDepth = 1; fields = [:] }
            return
        }
        entryDepth += 1
        guard entryDepth == 2 else { return }
        if name == "link", let href = attributes["href"] {
            if attributes["rel"] == nil || attributes["rel"] == "alternate" { fields["link"] = href }
        } else if ["link", "pubDate", "published", "updated", "dc:date"].contains(name) {
            element = name
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if entryDepth == 2, let element { fields[element, default: ""] += string }
    }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if element != nil { self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self)) }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard entryDepth > 0 else { return }
        if entryDepth == 2 { element = nil }
        entryDepth -= 1
        guard entryDepth == 0 else { return }
        func field(_ key: String) -> String { fields[key, default: ""].trimmingCharacters(in: .whitespacesAndNewlines) }
        let url = field("link")
        guard !url.isEmpty else { return }
        let date = ["pubDate", "published", "updated", "dc:date"].lazy.compactMap { FeedService.date(field($0)) }.first
        items.append(RemoteArticle(id: url, title: url, url: url, text: "", published: date ?? .distantPast, html: ""))
    }
}

@MainActor final class ArticleExtractor: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var script = ""
    func extract(script: String, url: String) async throws -> String {
        try Task.checkCancellation()
        self.script = script
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view; view.navigationDelegate = self
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    self?.finish(.failure(URLError(.timedOut)))
                }
                view.loadHTMLString("<html><body></body></html>", baseURL: URL(string: url))
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }
    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel(); timeout = nil
        webView?.stopLoading(); webView?.navigationDelegate = nil; webView = nil
        continuation.resume(with: result)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript(script) { result, error in
            if let error { self.finish(.failure(error)) }
            else { self.finish(.success(result as? String ?? "")) }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(URLError(.cannotLoadFromNetwork))) }
}
