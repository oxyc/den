import Foundation
import Synchronization
import Testing
@testable import DenKit

/// A URLProtocol private to this suite — process-global handler state shared across suites is a flake
/// (see the note in `BoundedDataTests`).
private final class DownloadTestProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handler = Mutex<Handler?>(nil)
    private static let seen = Mutex<[URLRequest]>([])

    static func set(_ handler: @escaping Handler) {
        Self.handler.withLock { $0 = handler }
        Self.seen.withLock { $0 = [] }
    }
    static var requests: [URLRequest] { Self.seen.withLock { $0 } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DownloadTestProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.withLock { $0.append(request) }
        guard let handler = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// `download(_:to:maxBytes:)` streams a blob to disk and RESUMES a partial one, rather than buffering it in
/// memory on an Apple TV and restarting a dropped transfer from zero.
///
/// It was written for the dataset sync, which is gone — the corpus lives on den-atlas now and nothing in the
/// app downloads an artifact. Kept because it is the mechanism any future one would use, and because the
/// paths that delete a partial file are the ones that can lose data, so they are worth holding covered.
@Suite("streaming download + resume", .serialized)
struct StreamingDownloadTests {
    private let url = URL(string: "https://dataset.example/snapshot.bin")!

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("den-dl-\(UUID().uuidString).bin")
    }

    private func respond(status: Int, body: Data, contentLength: Int? = nil) {
        DownloadTestProtocol.set { request in
            var headers: [String: String] = [:]
            headers["Content-Length"] = String(contentLength ?? body.count)
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            return (response, body)
        }
    }

    @Test("a fresh download writes the whole body and reports its size")
    func test_freshDownload() async throws {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        let body = Data(repeating: 7, count: 4096)
        respond(status: 200, body: body)

        let written = try await DownloadTestProtocol.session()
            .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)

        #expect(written == body.count)
        #expect(try Data(contentsOf: dest) == body)
        // Nothing on disk to resume from, so no Range header should have been sent.
        #expect(DownloadTestProtocol.requests.first?.value(forHTTPHeaderField: "Range") == nil)
    }

    @Test("an interrupted download resumes from the bytes already on disk")
    func test_resumesFromPartial() async throws {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        let already = Data(repeating: 1, count: 1000)
        try already.write(to: dest)
        let rest = Data(repeating: 2, count: 500)
        respond(status: 206, body: rest)

        let written = try await DownloadTestProtocol.session()
            .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)

        #expect(written == 1500, "the total is what's on disk, not just what arrived")
        #expect(DownloadTestProtocol.requests.first?.value(forHTTPHeaderField: "Range") == "bytes=1000-")
        let onDisk = try Data(contentsOf: dest)
        #expect(onDisk.count == 1500)
        #expect(onDisk.prefix(1000) == already, "the existing bytes must be kept, not overwritten")
        #expect(onDisk.suffix(500) == rest)
    }

    @Test("a 416 means what we already hold IS the whole file")
    func test_416CompletesFromExisting() async throws {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        let already = Data(repeating: 9, count: 2048)
        try already.write(to: dest)
        respond(status: 416, body: Data())

        let written = try await DownloadTestProtocol.session()
            .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)

        #expect(written == 2048)
        // Crucially the file must survive: treating "range not satisfiable" as a failure would delete a
        // complete download and start it again from zero.
        #expect(try Data(contentsOf: dest) == already)
    }

    @Test("a server that ignores Range starts the file over rather than appending garbage")
    func test_200AfterPartialRestarts() async throws {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        try Data(repeating: 1, count: 1000).write(to: dest)
        let full = Data(repeating: 3, count: 600)
        respond(status: 200, body: full)   // 200, not 206 → the server sent the whole thing

        let written = try await DownloadTestProtocol.session()
            .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)

        #expect(written == 600, "a 200 replaces the file; appending would corrupt it")
        #expect(try Data(contentsOf: dest) == full)
    }

    @Test("a body declared over the cap is refused before it is read")
    func test_declaredOverCapRejected() async {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        respond(status: 200, body: Data(repeating: 0, count: 10), contentLength: 10_000)

        await #expect(throws: HTTPClientError.responseTooLarge) {
            _ = try await DownloadTestProtocol.session()
                .download(URLRequest(url: url), to: dest, maxBytes: 1000)
        }
        // The partial must not be left behind to be "resumed" into an over-cap file next time.
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("an HTTP error is surfaced with its status, and leaves no file")
    func test_httpErrorStatus() async {
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        respond(status: 503, body: Data("upstream down".utf8))

        await #expect(throws: HTTPClientError.httpStatus(503)) {
            _ = try await DownloadTestProtocol.session()
                .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("a transport failure propagates rather than hanging the caller")
    func test_transportFailure() async {
        struct Offline: Error {}
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        DownloadTestProtocol.set { _ in throw Offline() }

        await #expect(throws: (any Error).self) {
            _ = try await DownloadTestProtocol.session()
                .download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)
        }
    }

    @Test("the protocol's default download works for a client that doesn't stream")
    func test_defaultImplementationViaMock() async throws {
        // MockHTTPClient takes the protocol extension's buffered path — a different implementation from
        // URLSession's, and the one every test double exercises, so it needs its own assertion.
        let dest = tempFile()
        defer { try? FileManager.default.removeItem(at: dest) }
        let body = Data(repeating: 5, count: 256)
        let mock = MockHTTPClient()
        mock.on("snapshot", .ok(body))

        let written = try await mock.download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)
        #expect(written == body.count)
        #expect(try Data(contentsOf: dest) == body)

        // And its error paths. A FRESH mock per case: `on` appends and the first match wins, so
        // re-stubbing the same substring on one instance silently keeps the original stub.
        let overCap = MockHTTPClient()
        overCap.on("snapshot", .ok(Data(repeating: 1, count: 10)))
        await #expect(throws: HTTPClientError.responseTooLarge) {
            _ = try await overCap.download(URLRequest(url: url), to: dest, maxBytes: 4)
        }
        let notFound = MockHTTPClient()
        notFound.on("snapshot", .status(404))
        await #expect(throws: HTTPClientError.httpStatus(404)) {
            _ = try await notFound.download(URLRequest(url: url), to: dest, maxBytes: 1 << 20)
        }
    }
}
