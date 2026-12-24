#if SWIFT_PACKAGE
import ReaderContent
#endif
import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import WebKit
import SwiftSoup
import os

actor MediaCache {
    static let shared = MediaCache()
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Current", category: "MediaCache")
    private static let requestTimeout: TimeInterval = 60
    private static let maximumMediaBytes = 80 * 1024 * 1024
    struct Entry: Codable, Sendable { let file: URL; let mime: String; let size: Int }
    private var pending: [URL: Task<Entry, Error>] = [:]
    private struct RenditionKey: Hashable {
        let file: URL
        let sourceInode: UInt64
    }
    private let renditionEncoder = RenditionEncoder()
    private struct PendingRendition {
        let bitmap: Task<CGImage?, Never>
        let file: Task<Entry, Never>
    }
    private var pendingRenditions: [RenditionKey: PendingRendition] = [:]
    private let directory: URL
    private let limitOverride: Int?
    init(directory: URL? = nil, limitBytes: Int? = nil, session: URLSession? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ReaderMedia", isDirectory: true)
        limitOverride = limitBytes
        self.session = session ?? Self.makeSession()
    }
    private let session: URLSession
    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config)
    }
    private struct FormattedBody: Codable, Sendable {
        let signature: Data
        let html: String
        let nativeBody: NativeArticleBody?
        let cachedMedia: [String: Bool]
    }
    private var formattingRequest = UUID()
    private var lastBody: FormattedBody?
    private var bodyRevision = 0
    private var bodyNeedsSave = false
    private nonisolated var bodyFile: URL { directory.appendingPathComponent("last-formatted-body") }

    func formattedBody(_ article: ReaderDocument, hiddenText: String, speculative: Bool = false) async throws -> (html: String, reused: Bool, nativeBody: NativeArticleBody?) {
        let request = UUID()
        if !speculative { formattingRequest = request }
        let previous = lastBody
        let result = try await Task.detached(priority: speculative ? .utility : .userInitiated) {
            try self.format(article, hiddenText: hiddenText, previous: previous)
        }.value
        if !speculative, formattingRequest == request {
            lastBody = result.body
            if !result.reused {
                bodyRevision += 1
                bodyNeedsSave = true
            }
        }
        return (result.body.html, result.reused, result.body.nativeBody)
    }

    private nonisolated func format(_ article: ReaderDocument, hiddenText: String, previous: FormattedBody?) throws -> (body: FormattedBody, reused: Bool) {
        // Increment the format version when changing sanitization or media markup.
        var hash = SHA256()
        for value in ["reader-body-18", String(ContentRules.revision), article.key, article.url,
                      hiddenText, article.text, article.html, article.feedHTML] {
            let bytes = Data(value.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        let signature = Data(hash.finalize())
        let saved = previous ?? (try? Data(contentsOf: bodyFile)).flatMap { try? JSONDecoder().decode(FormattedBody.self, from: $0) }
        if let saved, saved.signature == signature, saved.cachedMedia.allSatisfy({ hasCachedMedia($0.key) == $0.value }) {
            return (saved, true)
        }

        let text = article.text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let fallback = "<p>" + text.replacingOccurrences(of: "\n", with: "<br>") + "</p>"
        let feed = ContentRules.isTelegram(article.url) ? article.feedHTML : ""
        let source = article.html.isEmpty ? feed : article.html
        let clean = try ReaderContent.html(body: source.isEmpty ? fallback : source, feed: feed, baseURL: article.url, hiddenText: hiddenText)
        let doc = try SwiftSoup.parseBodyFragment(clean)
        let nativeBody = try doc.body().flatMap(NativeArticleBody.parse)
        let media = try rewriteMedia(in: doc)
        let html = try doc.body()?.html() ?? clean
        let result = FormattedBody(signature: signature, html: html, nativeBody: nativeBody, cachedMedia: media)
        return (result, false)
    }

    func saveFormattedBody() async throws {
        guard bodyNeedsSave, let body = lastBody else { return }
        bodyNeedsSave = false
        let revision = bodyRevision
        let data = try await Task.detached(priority: .utility) { try JSONEncoder().encode(body) }.value
        guard bodyRevision == revision, data.count <= min(limit / 8, 4 * 1024 * 1024) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writeManaged(data, to: bodyFile)
        try await trimAfterWrite()
    }

    func rewrite(_ html: String) throws -> String {
        let doc = try SwiftSoup.parse(html)
        _ = try rewriteMedia(in: doc)
        return try doc.outerHtml()
    }
    private nonisolated func rewriteMedia(in doc: Document) throws -> [String: Bool] {
        var media: [String: Bool] = [:]
        for image in try doc.select("img[src], video[poster]") {
            let attr = image.tagName() == "video" ? "poster" : "src"
            if let raw = MediaURL.resolve(try image.attr(attr)), let source = MediaRequest.cachedURL(raw) {
                let cached = attr == "poster" && hasCachedMedia(raw)
                if attr == "poster" { media[raw] = cached }
                if cached { try image.attr(attr, source) }
                else {
                    try image.removeAttr(attr)
                    try image.attr("data-reader-" + attr, source)
                }
            }
            if image.tagName() == "img" { try image.attr("loading", "lazy").attr("decoding", "async") }
        }
        for video in try doc.select("video[src], source[src]") {
            let raw = try video.attr("src")
            guard let cached = MediaRequest.cachedURL(raw) else { continue }
            let available = hasCachedMedia(raw)
            media[raw] = available
            if available {
                try video.attr("src", cached)
                let player = video.tagName() == "video" ? video : video.parents().first(where: { $0.tagName() == "video" })
                try player?.attr("data-reader-video-remote", raw)
            }
        }
        for video in try doc.select("video") { try video.attr("preload", "none") }
        for frame in try doc.select("iframe[src]") {
            let source = try frame.attr("src")
            try frame.removeAttr("src")
            try frame.attr("data-reader-src", source)
        }
        return media
    }
    private nonisolated func mediaFile(_ url: String) -> URL {
        let name = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }
    private func cachedEntry(_ file: URL) -> Entry? {
        guard let data = try? Data(contentsOf: file.appendingPathExtension("json")),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        touch(file)
        return Entry(file: file, mime: entry.mime, size: entry.size)
    }
    private func touch(_ file: URL) {
        if (try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)) != nil {
            recordCacheChange(file)
        }
    }
    private nonisolated func hasCachedMedia(_ url: String) -> Bool {
        let file = mediaFile(url)
        return FileManager.default.fileExists(atPath: file.path)
            && FileManager.default.fileExists(atPath: file.appendingPathExtension("json").path)
    }
    func cachedFile(for url: URL) -> URL? {
        guard let raw = MediaURL.resolve(url.absoluteString), hasCachedMedia(raw) else { return nil }
        return mediaFile(raw)
    }
    func entry(for requestedURL: URL, force: Bool = false) async throws -> Entry {
        guard let normalized = MediaURL.resolve(requestedURL.absoluteString), let url = URL(string: normalized) else { throw URLError(.badURL) }
        let file = mediaFile(normalized)
        let metadata = file.appendingPathExtension("json")
        if !force, let entry = cachedEntry(file) { return entry }
        if let task = pending[url] { return try await task.value }
        // A forced refresh keeps the previous offline copy until replacement succeeds.
        if !force {
            try? removeEntry(file)
        }
        let task = Task {
            do { return try await self.download(url, file: file, metadata: metadata) }
            catch {
                let failure = error as NSError
                let reason = (error as? MediaDownloadError)?.localizedDescription ?? "\(failure.domain) (\(failure.code))"
                Self.logger.debug("Media download failed on \(url.host ?? "", privacy: .private): \(reason, privacy: .public)")
                throw error
            }
        }
        pending[url] = task
        defer { pending[url] = nil }
        return try await task.value
    }
    private static let imageWidthStep = 128
    private static let maximumImageWidth = 4096

    static func imageWidth(_ pixels: Double) -> Int {
        guard pixels.isFinite, pixels > 0 else { return 0 }
        // Share renditions across nearby window sizes and bound the number of variants.
        return Int((min(pixels, Double(maximumImageWidth)) / Double(imageWidthStep)).rounded(.up)) * imageWidthStep
    }

    private func renditionFile(for original: URL, width: Int) -> URL {
        directory.appendingPathComponent(original.lastPathComponent + "-w" + String(width))
    }

    func previewImage(for url: URL, displayWidth: Int) async -> CGImage? {
        if let original = try? await entry(for: url),
           !Task.isCancelled, let image = await original.decodedImage() { return image }
        // An offline reader may still have the inline copy after original eviction.
        guard !Task.isCancelled, displayWidth > 0, let raw = MediaURL.resolve(url.absoluteString),
              let copy = cachedEntry(renditionFile(for: mediaFile(raw), width: Self.imageWidth(Double(displayWidth))))
        else { return nil }
        return await copy.decodedImage()
    }

    func displayImage(for url: URL, pixelWidth: Int) async throws -> Entry {
        try await preparedDisplayImage(for: url, pixelWidth: pixelWidth, needsFile: true).entry
    }

    func preparedDisplayImage(for url: URL, pixelWidth: Int, needsFile: Bool = false) async throws -> (entry: Entry, bitmap: CGImage?) {
        let width = Self.imageWidth(Double(pixelWidth))
        guard width > 0, let normalized = MediaURL.resolve(url.absoluteString) else { return (try await entry(for: url), nil) }
        let source = mediaFile(normalized)
        let file = renditionFile(for: source, width: width)
        if let rendition = cachedEntry(file) {
            touch(source)
            return (rendition, nil)
        }

        let original = try await entry(for: url)
        let renditionMime: String
        switch original.mime {
        case "image/jpeg": renditionMime = "image/jpeg"
        case "image/png", "image/webp", "image/heic", "image/heif", "image/avif", "image/tiff":
            renditionMime = "image/png"
        default: return (original, nil)
        }
        if let size = cachedRenditionSize(file) {
            let rendition = Entry(file: file, mime: renditionMime, size: size)
            try? writeManaged(JSONEncoder().encode(rendition), to: file.appendingPathExtension("json"))
            _ = queueTrimAfterWrite()
            return (rendition, nil)
        }
        guard let inode = sourceInode(original.file) else { return (original, nil) }
        let key = RenditionKey(file: file, sourceInode: inode)
        let pending: PendingRendition
        if let existing = pendingRenditions[key] {
            pending = existing
        } else {
            let encoder = renditionEncoder
            let bitmap = Task.detached(priority: .userInitiated) {
                await encoder.downsample(original, width: width)
            }
            let write = Task(priority: .utility) {
                defer { pendingRenditions[key] = nil }
                guard let image = await bitmap.value, sourceInode(original.file) == inode,
                      let data = await encoder.encode(image, mime: renditionMime),
                      sourceInode(original.file) == inode else { return original }
                return persist(data, mime: renditionMime, original: original, file: file)
            }
            pending = PendingRendition(bitmap: bitmap, file: write)
            pendingRenditions[key] = pending
        }
        if needsFile {
            let entry = await pending.file.value
            if entry.file != original.file { return (entry, nil) }
        } else {
            let image = await pending.bitmap.value
            if sourceInode(original.file) == inode { return (original, image) }
        }
        return (try await entry(for: url), nil)
    }

    private func persist(_ data: Data, mime: String, original: Entry, file: URL) -> Entry {
        guard data.count <= Self.maximumMediaBytes, data.count + original.size + 4096 <= limit else { return original }
        do {
            let rendition = Entry(file: file, mime: mime, size: data.count)
            try writeManaged(data, to: file)
            try writeManaged(JSONEncoder().encode(rendition), to: file.appendingPathExtension("json"))
            touch(original.file)
            _ = queueTrimAfterWrite()
            return rendition
        } catch {
            return original
        }
    }

    private func cachedRenditionSize(_ file: URL) -> Int? {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 else { return nil }
        touch(file)
        return size
    }

    private func sourceInode(_ file: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    // Keep encoding off the cache actor and limit peak image memory.
    private actor RenditionEncoder {
        func downsample(_ original: Entry, width: Int) -> CGImage? {
            guard let source = CGImageSourceCreateWithURL(original.file as CFURL, nil),
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int,
                  let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int,
                  pixelWidth > 0, pixelHeight > 0 else { return nil }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let displayedWidth = (5...8).contains(orientation) ? pixelHeight : pixelWidth
            guard displayedWidth > width else { return nil }
            let longestSide = min(8192, (Double(max(pixelWidth, pixelHeight)) * Double(width) / Double(displayedWidth)).rounded(.up))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(longestSide),
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        func encode(_ image: CGImage, mime: String) -> Data? {
            let data = NSMutableData()
            let jpeg = mime == "image/jpeg"
            let type = jpeg ? UTType.jpeg : UTType.png
            guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil)
            else { return nil }
            let encoding: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.85] : [:]
            CGImageDestinationAddImage(destination, image, encoding as CFDictionary)
            guard CGImageDestinationFinalize(destination), data.length > 0 else { return nil }
            return data as Data
        }
    }

    private func download(_ url: URL, file: URL, metadata: URL) async throws -> Entry {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let maximumBytes = min(Self.maximumMediaBytes, limit - 4096)
        guard maximumBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.requestTimeout)
        let delegate = MediaDownloadLimit(bytes: maximumBytes)
        let (temporary, response): (URL, URLResponse)
        do { (temporary, response) = try await session.download(for: request, delegate: delegate) }
        catch {
            if delegate.exceeded { throw URLError(.dataLengthExceedsMaximum) }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw MediaDownloadError.status(http.statusCode) }
        let count = (try temporary.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard count > 0 else { throw URLError(.zeroByteResource) }
        guard count <= min(Self.maximumMediaBytes, limit - 4096) else { throw URLError(.dataLengthExceedsMaximum) }
        let mime = try Self.mediaType(response.mimeType, file: temporary)
        if mime.hasPrefix("image/"), let existing = cachedEntry(file),
           existing.mime == mime, existing.size == count, let inode = sourceInode(file) {
            let identical = await Task.detached(priority: .utility) {
                FileManager.default.contentsEqual(atPath: file.path, andPath: temporary.path)
            }.value
            if identical, sourceInode(file) == inode { return existing }
        }
        usageUpperBound = usageUpperBound.map { $0 + count }
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: file) }
        recordCacheChange(file)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        let entry = Entry(file: file, mime: mime, size: count)
        do { try writeManaged(JSONEncoder().encode(entry), to: metadata) }
        catch { try? FileManager.default.removeItem(at: file); throw error }
        if mime.hasPrefix("image/") {
            // Widths are bucketed, including copies whose originals were evicted.
            for width in stride(from: Self.imageWidthStep, through: Self.maximumImageWidth, by: Self.imageWidthStep) {
                try removeEntry(renditionFile(for: file, width: width))
            }
        }
        _ = queueTrimAfterWrite()
        return entry
    }

    /// A CDN may omit Content-Type or return a generic binary type for a valid photo.
    nonisolated static func mediaType(_ declared: String?, file: URL) throws -> String {
        let type = declared?.lowercased()
        if let type, type.hasPrefix("image/") || type.hasPrefix("video/") { return type }
        guard type == nil || type == "application/octet-stream" || type == "binary/octet-stream",
              let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              let identifier = CGImageSourceGetType(image) as String?,
              let detected = UTType(identifier), detected.conforms(to: .image),
              let mime = detected.preferredMIMEType else { throw MediaDownloadError.contentType(declared) }
        return mime
    }
    static let limitKey = "readerCacheLimitMB"
    private var limit: Int {
        if let limitOverride { return limitOverride }
        let stored = UserDefaults.standard.integer(forKey: Self.limitKey)
        return max(64, stored == 0 ? 512 : min(8192, stored)) * 1024 * 1024
    }
    private nonisolated func articleFile(_ key: String) -> URL {
        let name = SHA256.hash(data: Data(("article:" + key).utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }
    private static let lastArticleKey = "lastCachedArticleLink"
    static func forgetLaunchLink() { UserDefaults.standard.removeObject(forKey: lastArticleKey) }
    func remember(_ link: ArticleLink) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(link), forKey: Self.lastArticleKey)
    }
    func launchDocument() -> ReaderDocument? {
        guard let data = UserDefaults.standard.data(forKey: Self.lastArticleKey),
              let link = try? JSONDecoder().decode(ArticleLink.self, from: data),
              let content = article(link.key), content.isReadable(at: link.url) else { return nil }
        return ReaderDocument(link, content: content)
    }
    func article(_ key: String) -> CachedArticle? {
        guard let article = readArticle(key) else { return nil }
        touch(articleFile(key))
        return article
    }
    // A speculative read must not change eviction order or queue behind visible images.
    nonisolated func peekArticle(_ key: String) async -> CachedArticle? {
        readArticle(key)
    }
    private nonisolated func readArticle(_ key: String) -> CachedArticle? {
        guard let data = try? Data(contentsOf: articleFile(key)) else { return nil }
        return try? JSONDecoder().decode(CachedArticle.self, from: data)
    }
    func storeArticle(_ article: CachedArticle, key: String) async throws {
        try writeArticle(article, key: key)
        try await trimAfterWrite()
    }
    private func writeArticle(_ article: CachedArticle, key: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writeManaged(JSONEncoder().encode(article), to: articleFile(key))
    }

    /// Give visible media requests a scheduling point between individual bodies.
    func storeFeedBodies(_ batch: ArraySlice<(ArticleLink, RemoteArticle)>, revision: Int) async throws -> Set<String> {
        var changed = false
        var revised = Set<String>()
        do {
            for (link, item) in batch {
                await Task.yield()
                try Task.checkCancellation()
                // Background comparisons must not count as reading the article for LRU eviction.
                if let data = try? Data(contentsOf: articleFile(link.key)),
                   let saved = try? JSONDecoder().decode(CachedArticle.self, from: data) {
                    if saved.feedHTML == item.html { continue }
                    revised.insert(link.key)
                }
                let body = CachedArticle(text: item.text, html: item.html, feedHTML: item.html, revision: revision)
                try writeArticle(body, key: link.key)
                changed = true
            }
        } catch {
            if changed { try? await trimAfterWrite() }
            throw error
        }
        if changed { try await trimAfterWrite() }
        return revised
    }

    func migrateBatch(_ bodies: [(String, CachedArticle)]) async throws -> Set<String> {
        for (key, body) in bodies {
            await Task.yield()
            try Task.checkCancellation()
            if article(key) == nil { try writeArticle(body, key: key) }
        }
        try await trimAfterWrite()
        return Set(bodies.compactMap { key, _ in
            FileManager.default.fileExists(atPath: articleFile(key).path) ? key : nil
        })
    }
    /// Subscription refresh warms images/posters, never video data.
    func prefetchImages(_ html: String, feed: String = "", baseURL: String, force: Bool = false,
                        shouldContinue: @Sendable () async -> Bool = { true }) async throws {
        let urls = try await Task.detached(priority: .utility) {
            try Self.imageURLs(html: html, feed: feed, baseURL: baseURL)
        }.value
        var failure: Error?
        for original in urls {
            try Task.checkCancellation()
            guard await shouldContinue() else { return }
            do {
                _ = try await entry(for: original, force: force)
                try await trimAfterWrite()
            }
            catch { failure = error }
        }
        if let failure { throw failure }
    }
    private static func imageURLs(html: String, feed: String, baseURL: String) throws -> [URL] {
        let rendered = try ReaderContent.html(body: html, feed: feed, baseURL: baseURL)
        let doc = try SwiftSoup.parseBodyFragment(rendered)
        var seen = Set<URL>()
        var urls: [URL] = []
        for image in try doc.select("img[src], video[poster]") {
            let attr = image.tagName() == "img" ? "src" : "poster"
            guard let original = MediaURL.resolve(try image.attr(attr), baseURL: baseURL).flatMap(URL.init(string:)),
                  seen.insert(original).inserted else { continue }
            urls.append(original)
        }
        return urls
    }
    // Replacements and failed writes can overestimate usage. A scan resets the bound.
    private var usageUpperBound: Int?
    private var trimTask: Task<Void, Error>?
    private var changedDuringScan = Set<String>()

    private func recordCacheChange(_ file: URL) {
        guard trimTask != nil else { return }
        changedDuringScan.insert((file.pathExtension == "json" ? file.deletingPathExtension() : file).lastPathComponent)
    }

    private func writeManaged(_ data: Data, to file: URL) throws {
        usageUpperBound = usageUpperBound.map { $0 + data.count }
        try data.write(to: file, options: .atomic)
        recordCacheChange(file)
    }

    private func trimAfterWrite() async throws {
        if let task = queueTrimAfterWrite() { try await task.value }
    }

    private func queueTrimAfterWrite() -> Task<Void, Error>? {
        if let usageUpperBound, usageUpperBound <= limit { return nil }
        // Visible images can use the committed file while cache accounting catches up.
        return startTrim()
    }

    func usage() async throws -> Int {
        try await trim()
        return usageUpperBound ?? 0
    }

    private static func fileItem(_ file: URL) throws -> CachePolicy.Item? {
        let value: URLResourceValues
        do { value = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        guard let size = value.fileSize else { return nil }
        let metadata = try? file.appendingPathExtension("json").resourceValues(forKeys: [.fileSizeKey])
        return CachePolicy.Item(key: file.lastPathComponent, bytes: size + (metadata?.fileSize ?? 0), accessed: value.contentModificationDate ?? .distantPast)
    }

    private static func files(in directory: URL) throws -> [String: CachePolicy.Item] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [:] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var items: [String: CachePolicy.Item] = [:]
        for url in urls where url.pathExtension.isEmpty {
            items[url.lastPathComponent] = try fileItem(url)
        }
        return items
    }

    private func removeEntry(_ file: URL) throws {
        for url in [file, file.appendingPathExtension("json")] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
            recordCacheChange(file)
        }
    }

    private func startTrim() -> Task<Void, Error> {
        if let trimTask { return trimTask }
        let directory = directory
        let scan = Task.detached(priority: .utility) { try Self.files(in: directory) }
        let request = Task(priority: .utility) {
            defer {
                trimTask = nil
                changedDuringScan.removeAll()
            }
            var items = try await scan.value
            // Writers and visible hits can run during the scan. Re-read just their entries.
            for name in changedDuringScan {
                items[name] = try Self.fileItem(directory.appendingPathComponent(name))
            }
            try evict(from: items)
        }
        trimTask = request
        return request
    }

    func trim() async throws { try await startTrim().value }

    private func evict(from items: [String: CachePolicy.Item]) throws {
        let total = items.values.reduce(0) { $0 + $1.bytes }
        guard total > limit else { usageUpperBound = total; return }
        usageUpperBound = nil
        var remaining = total
        for name in CachePolicy.evictions(Array(items.values), limit: limit) {
            try removeEntry(directory.appendingPathComponent(name))
            remaining -= items[name]?.bytes ?? 0
        }
        usageUpperBound = remaining
    }

}

/// WebKit can stop a range request while delivering a response. Serialize
/// each callback with stop without holding a worker lock across WebKit calls.
@MainActor
final class MediaLoad {
    nonisolated let request: URLRequest
    private var task: WKURLSchemeTask?

    init(_ task: WKURLSchemeTask) { self.task = task; request = task.request }
    func stop() { task = nil }

    func send(_ callback: @MainActor (WKURLSchemeTask) -> Void) -> Bool {
        guard let task else { return false }
        callback(task)
        return self.task != nil
    }
}

@MainActor
final class MediaSchemeHandler: NSObject, WKURLSchemeHandler {
    private var loads: [ObjectIdentifier: MediaLoad] = [:]
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        let load = MediaLoad(urlSchemeTask)
        loads[id] = load
        let priority: TaskPriority = load.request.url?.scheme == "reader-image" ? .userInitiated : .utility
        Task.detached(priority: priority) { [self] in
            defer { Task { @MainActor in if self.loads[id] === load { self.loads[id] = nil } } }
            do {
                guard let url = load.request.url else { throw URLError(.badURL) }
                let entry: MediaCache.Entry
                if let image = MediaRequest.displayImageRequest(url) {
                    entry = try await MediaCache.shared.displayImage(for: image.url, pixelWidth: image.width)
                } else if let remote = MediaRequest.remoteURL(url) {
                    entry = try await MediaCache.shared.entry(for: remote)
                } else { throw URLError(.badURL) }
                let requested = load.request.value(forHTTPHeaderField: "Range")
                guard let range = MediaRequest.range(requested, size: entry.size) else {
                    let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": "bytes */\(entry.size)"])!
                    guard await load.send({ $0.didReceive(response) }) else { return }
                    _ = await load.send { $0.didFinish() }
                    return
                }
                var headers = ["Content-Type": entry.mime, "Content-Length": "\(range.count)", "Accept-Ranges": "bytes", "Access-Control-Allow-Origin": "*"]
                if requested != nil { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(entry.size)" }
                let response = HTTPURLResponse(url: url, statusCode: requested == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                guard await load.send({ $0.didReceive(response) }) else { return }
                let file = try FileHandle(forReadingFrom: entry.file)
                defer { try? file.close() }
                try file.seek(toOffset: UInt64(range.lowerBound))
                var remaining = range.count
                while remaining > 0 {
                    let data = try file.read(upToCount: min(64 * 1024, remaining)) ?? Data()
                    guard !data.isEmpty else { throw URLError(.cannotDecodeContentData) }
                    guard await load.send({ $0.didReceive(data) }) else { return }
                    remaining -= data.count
                }
                _ = await load.send { $0.didFinish() }
            } catch { _ = await load.send { $0.didFailWithError(error) } }
        }
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.stop()
    }
}

private enum MediaDownloadError: LocalizedError {
    case status(Int)
    case contentType(String?)

    var errorDescription: String? {
        switch self {
        case .status(let code): return "Media server returned HTTP \(code)."
        case .contentType(let type): return "Unsupported media content type (\(type ?? "missing"))."
        }
    }
}

private final class MediaDownloadLimit: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let limit: Int64
    private let rejected = OSAllocatedUnfairLock(initialState: false)
    var exceeded: Bool { rejected.withLock { $0 } }

    init(bytes: Int) { limit = Int64(bytes) }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            rejected.withLock { $0 = true }
            downloadTask.cancel()
        }
    }
}

extension MediaCache.Entry {
    func decodedImage() async -> CGImage? {
        await Task.detached(priority: .utility) { [file] in
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil as CGImage? }
            // Decode the selected cached file at its stored dimensions and apply EXIF orientation.
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            guard max(width, height) > 0 else { return nil as CGImage? }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}
