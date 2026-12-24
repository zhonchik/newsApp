import XCTest
import WebKit
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ReaderRuntime

@MainActor
private final class RangeTask: NSObject, WKURLSchemeTask {
    let request = URLRequest(url: URL(string: "reader-media://example.com/movie.mp4")!)
    var onResponse: (() -> Void)?
    var events: [String] = []

    func didReceive(_ response: URLResponse) {
        events.append("response")
        onResponse?()
    }
    func didReceive(_ data: Data) { events.append("data") }
    func didFinish() { events.append("finish") }
    func didFailWithError(_ error: Error) { events.append("error") }
}

final class MediaCacheTests: XCTestCase {
    @MainActor
    func testStoppingVideoRangeDuringResponseSuppressesRemainingCallbacks() async {
        let task = RangeTask()
        let load = MediaLoad(task)
        task.onResponse = {
            XCTAssertTrue(Thread.isMainThread)
            load.stop()
        }
        let response = HTTPURLResponse(url: task.request.url!, statusCode: 206,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        let accepted = await Task.detached {
            let active = await load.send { $0.didReceive(response) }
            _ = await load.send { $0.didReceive(Data([1])) }
            _ = await load.send { $0.didFinish() }
            _ = await load.send { $0.didFailWithError(URLError(.cancelled)) }
            return active
        }.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(task.events, ["response"])
    }

    func testGenericContentTypeAcceptsImageBytesAndRejectsHTMLErrorPages() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgaPj/HwAEggJ/59habAAAAABJRU5ErkJggg=="))
        try png.write(to: file)
        XCTAssertEqual(try MediaCache.mediaType("application/octet-stream", file: file), "image/png")
        XCTAssertEqual(try MediaCache.mediaType(nil, file: file), "image/png")

        try Data("<html><body>Request blocked</body></html>".utf8).write(to: file)
        XCTAssertThrowsError(try MediaCache.mediaType("application/octet-stream", file: file))
        XCTAssertThrowsError(try MediaCache.mediaType("text/html", file: file))
    }

    func testWidthSpecificImagesPersistAlongsideTheOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://example.com/image.jpg"))
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: 960, height: 480, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let photo = try XCTUnwrap(context.makeImage())
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, photo, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let original = try Data(contentsOf: file)
        let metadata = MediaCache.Entry(file: file, mime: "image/jpeg", size: original.count)
        try JSONEncoder().encode(metadata).write(to: file.appendingPathExtension("json"))

        let cache = MediaCache(directory: root, limitBytes: 1024 * 1024)
        let prepared = try await cache.preparedDisplayImage(for: url, pixelWidth: 256)
        XCTAssertEqual(prepared.bitmap?.width, 256)
        XCTAssertEqual(prepared.entry.file, file)
        let portrait = try await cache.displayImage(for: url, pixelWidth: 256)
        let landscape = try await cache.displayImage(for: url, pixelWidth: 640)
        XCTAssertNotEqual(portrait.file, file)
        XCTAssertNotEqual(landscape.file, portrait.file)
        for (entry, width) in [(portrait, 256), (landscape, 640)] {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(entry.file as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, width)
            XCTAssertEqual(image.height, width / 2)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let reopened = MediaCache(directory: root, limitBytes: 1024 * 1024, session: session)
        let reused = try await reopened.displayImage(for: url, pixelWidth: 250)
        XCTAssertEqual(reused.file, portrait.file)
        let preview = await reopened.previewImage(for: url, displayWidth: 256)
        XCTAssertEqual(preview?.width, 960)
        XCTAssertEqual(preview?.height, 480)
        let untouched = try await reopened.entry(for: url)
        XCTAssertEqual(try Data(contentsOf: untouched.file), original)
        let managedBytes = try [untouched, portrait, landscape].reduce(0) { total, entry in
            total + entry.size + (try Data(contentsOf: entry.file.appendingPathExtension("json"))).count
        }
        let reconciled = try await reopened.usage()
        XCTAssertEqual(reconciled, managedBytes)

        // The cache can evict the original separately from a display copy.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: file.appendingPathExtension("json"))
        let offline = try await reopened.displayImage(for: url, pixelWidth: 640)
        XCTAssertEqual(offline.file, landscape.file)
        XCTAssertEqual(offline.mime, "image/jpeg")
        let offlinePreview = await reopened.previewImage(for: url, displayWidth: 640)
        XCTAssertEqual(offlinePreview?.width, 640)
        XCTAssertEqual(offlinePreview?.height, 320)
    }

    func testChangedOriginalInvalidatesItsOfflineRenditionsWithoutRemovingOtherPhotos() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let photo = try XCTUnwrap(URL(string: "https://example.org/changed.jpg"))
        let otherPhoto = try XCTUnwrap(URL(string: "https://example.org/other.jpg"))
        func savedCopy(for url: URL, width: Int) throws -> URL {
            let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
            let file = directory.appendingPathComponent("\(name)-w\(width)")
            try Data([1, 2, 3]).write(to: file)
            let entry = MediaCache.Entry(file: file, mime: "image/jpeg", size: 3)
            try JSONEncoder().encode(entry).write(to: file.appendingPathExtension("json"))
            return file
        }
        let small = try savedCopy(for: photo, width: 128)
        let large = try savedCopy(for: photo, width: 4096)
        let other = try savedCopy(for: otherPhoto, width: 128)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReplacementPhotoProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: directory, session: session)
        let original = try await cache.entry(for: photo, force: true)
        XCTAssertEqual(try Data(contentsOf: original.file), ReplacementPhotoProtocol.body)
        for file in [small, large] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.appendingPathExtension("json").path))
        }
        let offline = try await cache.displayImage(for: otherPhoto, pixelWidth: 128)
        XCTAssertEqual(offline.file, other)

        let unchangedCopy = try savedCopy(for: photo, width: 128)
        _ = try await cache.entry(for: photo, force: true)
        let retained = try await cache.displayImage(for: photo, pixelWidth: 128)
        XCTAssertEqual(retained.file, unchangedCopy)
        _ = try await cache.usage()
    }

    func testTransparentWebPUsesAPNGDisplayCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://example.org/photo.webp"))
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        // Synthetic 512 × 256 translucent WebP.
        let bytes = try XCTUnwrap(Data(base64Encoded: "UklGRigAAABXRUJQVlA4TBsAAAAv/8E/EAdQjyrUqH0BAEX6/58i+p/63//+9x8A"))
        try bytes.write(to: file)
        let original = MediaCache.Entry(file: file, mime: "image/webp", size: bytes.count)
        try JSONEncoder().encode(original).write(to: file.appendingPathExtension("json"))
        let cache = MediaCache(directory: root)
        let display = try await cache.displayImage(for: url, pixelWidth: 128)
        XCTAssertEqual(display.mime, "image/png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(display.file as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 128)
        XCTAssertEqual(image.height, 64)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testFailedForcedRefreshKeepsCachedImageAndRepairsSandboxPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://example.com/image.jpg")!
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        let original = Data([1, 2, 3, 4])
        try original.write(to: file)
        let entry = MediaCache.Entry(file: URL(fileURLWithPath: "/old-sandbox/image"), mime: "image/jpeg", size: original.count)
        try JSONEncoder().encode(entry).write(to: file.appendingPathExtension("json"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: root, limitBytes: 8192, session: session)
        do {
            _ = try await cache.entry(for: url, force: true)
            XCTFail("Expected offline refresh to fail")
        } catch { }
        let cached = try await cache.entry(for: url)
        XCTAssertEqual(cached.file, file)
        XCTAssertEqual(try Data(contentsOf: cached.file), original)
    }
    func testMalformedFeedImageUsesCorrectCachedFileWithoutNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let correct = "https://cdn.example.com/gallery/2026/photo.jpg"
        let malformed = "https://cdn.example.com" + correct
        let name = SHA256.hash(data: Data(correct.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: file)
        try JSONEncoder().encode(MediaCache.Entry(file: file, mime: "image/jpeg", size: 3)).write(to: file.appendingPathExtension("json"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: root, limitBytes: 8192, session: session)
        try await cache.prefetchImages("<img src='\(malformed)'>", baseURL: "https://publisher.example/news/story")
        let entry = try await cache.entry(for: XCTUnwrap(URL(string: malformed)))
        XCTAssertEqual(entry.file, file)
        let rendered = try await cache.rewrite("<img src='\(malformed)'>")
        XCTAssertTrue(rendered.contains("reader-media://cdn.example.com/gallery/2026/photo.jpg"))
        XCTAssertFalse(rendered.contains("comhttps"))
    }
    func testPrefetchWarmsTheSameOriginalChosenByTheReader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "https://example.org/full.jpg"
        let name = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: file)
        let metadata = MediaCache.Entry(file: file, mime: "image/jpeg", size: 3)
        try JSONEncoder().encode(metadata).write(to: file.appendingPathExtension("json"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: root, session: session)

        try await cache.prefetchImages(
            "<img src='/preview.jpg' srcset='/preview.jpg 600w, /full.jpg 2400w'>",
            baseURL: "https://example.org/story"
        )
        let cached = try await cache.displayImage(for: XCTUnwrap(URL(string: original)), pixelWidth: 512)
        XCTAssertEqual(cached.file, file)
    }

    func testPrefetchUsesCachedOriginalForArticleRendition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "https://cdn.example.com/photos/image.jpg"
        let name = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: file)
        let entry = MediaCache.Entry(file: file, mime: "image/jpeg", size: 3)
        try JSONEncoder().encode(entry).write(to: file.appendingPathExtension("json"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: root, limitBytes: 8192, session: session)
        try await cache.prefetchImages(
            "<img src='https://cdn.example.com/render/400x0/photos/image.jpg'>",
            feed: "<img src='\(original)'>",
            baseURL: "https://publisher.example.com/story"
        )
    }
    func testOpeningVideoDocumentDoesNotDownloadVideo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnexpectedVideoProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = MediaCache(directory: root, limitBytes: 8192, session: session)
        let html = try await cache.rewrite("<video src='https://example.com/video.mp4' preload='metadata' controls></video>")
        XCTAssertTrue(html.contains("preload=\"none\""))
        XCTAssertTrue(html.contains("https://example.com/video.mp4"))
        try await Task.sleep(for: .milliseconds(200))
        let size = try await cache.usage()
        XCTAssertEqual(size, 0)
    }
}
private class OfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
private final class UnexpectedVideoProtocol: OfflineProtocol {
    override func startLoading() {
        XCTFail("Opening an article must not start a video download")
        super.startLoading()
    }
}

private final class ReplacementPhotoProtocol: OfflineProtocol {
    static let body = Data([4, 5, 6, 7])

    override func startLoading() {
        guard let url = request.url, url.path == "/changed.jpg",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "image/jpeg", "Content-Length": "4"]) else {
            super.startLoading()
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
