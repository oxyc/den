import Foundation

/// The single network seam (TESTING §1, §4). All clients depend on this protocol,
/// never on `URLSession` directly, so tests inject a deterministic fake.
///
/// `URLSession` already satisfies the shape, so production code passes a real
/// session; tests pass a `MockHTTPClient` (canned responses) or wire a
/// `MutexURLProtocol` into an ephemeral session when the real session must run.
public protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Like `data(for:)` but caps the body *during* download — rejects a declared-over-cap
    /// `Content-Length` before reading a byte, and aborts a chunked/drip body once it passes
    /// `maxBytes`. Untrusted responses (addons) must use this so a malicious/huge body can't
    /// OOM the process. Default just buffers + post-checks; transports override to stream.
    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse)

    /// Stream `request`'s body to `fileURL`, **resuming** from any bytes already there (via a `Range`
    /// request), and return the total bytes on disk. Caps at `maxBytes` (aborts a lying/dripping body). For a
    /// large blob this streams straight to disk instead of buffering the whole thing in memory, and a dropped
    /// download continues instead of restarting. The default buffers via `boundedData` (fine for small/mocked
    /// responses, no resume); `URLSession` overrides it with true streaming + `Range` resume.
    func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int
}

extension HTTPClient {
    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= maxBytes else { throw HTTPClientError.responseTooLarge }
        return (data, response)
    }

    /// Default: buffer (bounded) then write the whole file — no resume. Overwrites `fileURL`. Fine for
    /// small/mocked responses; `URLSession` overrides with a streaming + resuming implementation.
    public func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        let (data, response) = try await boundedData(for: request, maxBytes: maxBytes)
        guard (200...299).contains(response.statusCode) else { throw HTTPClientError.httpStatus(response.statusCode) }
        try data.write(to: fileURL, options: .atomic)
        return data.count
    }
}

extension URLSession {
    /// The session every app request goes out on. It has no `URLCache`: `CachingHTTPClient` is the one HTTP
    /// cache, and `URLSession.shared`'s would otherwise keep a second, silent copy beneath it — answering a
    /// request from its own store under headers `CachingHTTPClient` had already weighed, and turning the 304 of
    /// our conditional revalidation into a 200 we can't tell apart from a changed resource.
    public static let uncached: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        AppleNetworkPolicy.configure(configuration)
        return URLSession(configuration: configuration)
    }()
}

extension URLSession: HTTPClient {
    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse) = try await data(for: request, delegate: nil)
        guard let http = response as? HTTPURLResponse else {
            throw HTTPClientError.nonHTTPResponse
        }
        return (data, http)
    }

    /// Reads a response body with a hard size cap (CC-16 — an addon is untrusted input).
    ///
    /// Accumulates the **chunks** URLSession delivers, not individual bytes. The previous implementation
    /// iterated `URLSession.AsyncBytes`, which suspends and appends once per byte: on a ~100 KB addon catalog
    /// that is tens of milliseconds of pure CPU, paid per catalog and per page, and it defeated its own
    /// `reserveCapacity`. The cap is unchanged and is still enforced *incrementally* — an over-cap body is
    /// cancelled mid-flight, never fully buffered — so the security property is preserved, not traded away.
    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: maxBytes, followingRedirects: true)
    }

    /// The same streaming cap with explicit redirect authority. Probes that need the redirect itself as their
    /// healthy answer use `false`, so they never turn a tiny capability check into a media download.
    ///
    /// `answeredByHead` names responses whose status and headers are the whole answer: those return with an
    /// empty body and the transfer is cancelled before any of it is read, whatever its size.
    public func boundedData(for request: URLRequest, maxBytes: Int, followingRedirects: Bool,
                            answeredByHead: @escaping @Sendable (HTTPURLResponse) -> Bool = { _ in false })
        async throws -> (Data, HTTPURLResponse) {
        let collector = BoundedBodyCollector(maxBytes: maxBytes, followingRedirects: followingRedirects,
                                             answeredByHead: answeredByHead)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                collector.attach(continuation)
                let task = self.dataTask(with: request)
                collector.bind(task)
                task.delegate = collector
                task.resume()
            }
        } onCancel: {
            collector.cancel()
        }
    }

    /// Streaming + `Range`-resume download to disk. Resumes from an existing `fileURL` (a prior interrupted
    /// attempt), so a dropped 22 MB blob continues instead of restarting; streams to disk so it never holds
    /// the whole body in memory; caps at `maxBytes`.
    public func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        let fm = FileManager.default
        let existing = ((try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        var req = request
        if existing > 0 { req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }

        let sink = StreamingFileSink(fileURL: fileURL, existingBytes: existing, maxBytes: maxBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sink.attach(continuation)
                let task = self.dataTask(with: req)
                sink.bind(task)
                task.delegate = sink
                task.resume()
            }
        } onCancel: {
            sink.cancel()
        }
    }
}

/// Streams a response body straight to disk under a byte cap, appending to any bytes already there (a resumed
/// `Range` request), and reports the total on disk.
///
/// Delegate-driven rather than `URLSession.bytes(for:)`: the async-bytes sequence yields ONE byte per
/// suspension, so a 22 MB dataset blob cost ~22 million suspensions. Batching that sequence doesn't help — the
/// suspensions are inherent to it — so the read has to come from `didReceive data:`, which hands over whole
/// chunks. A lying or dripping body is aborted and the partial file removed, so it can't be resumed into an
/// over-cap file.
private final class StreamingFileSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let fileURL: URL
    private let existingBytes: Int
    private let maxBytes: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var total: Int
    private var continuation: CheckedContinuation<Int, any Error>?
    private var task: URLSessionDataTask?
    private var finished = false
    /// Set once the response is accepted; a 416 (we already have it all) short-circuits with what's on disk.
    private var completeFromExisting = false

    init(fileURL: URL, existingBytes: Int, maxBytes: Int) {
        self.fileURL = fileURL
        self.existingBytes = existingBytes
        self.maxBytes = maxBytes
        self.total = existingBytes
        super.init()
    }

    func attach(_ continuation: CheckedContinuation<Int, any Error>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func bind(_ task: URLSessionDataTask) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ result: Result<Int, any Error>) {
        lock.lock()
        guard !finished, let continuation else { lock.unlock(); return }
        finished = true
        self.continuation = nil
        try? handle?.close()
        handle = nil
        lock.unlock()
        continuation.resume(with: result)
    }

    private func abort(_ error: any Error) {
        lock.lock()
        try? handle?.close()
        handle = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: fileURL)
        finish(.failure(error))
        cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(HTTPClientError.nonHTTPResponse))
            return completionHandler(.cancel)
        }
        // 416 = our existing bytes already cover the whole resource → it's complete.
        if http.statusCode == 416, existingBytes > 0 {
            lock.lock(); completeFromExisting = true; lock.unlock()
            finish(.success(existingBytes))
            return completionHandler(.cancel)
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            finish(.failure(HTTPClientError.httpStatus(http.statusCode)))
            return completionHandler(.cancel)
        }
        // 206 continues (append); 200 means the server ignored Range → start over.
        let resuming = http.statusCode == 206 && existingBytes > 0
        if http.expectedContentLength > 0,
           (resuming ? existingBytes : 0) + Int(http.expectedContentLength) > maxBytes {
            finish(.failure(HTTPClientError.responseTooLarge))   // declared over-cap → reject before reading
            return completionHandler(.cancel)
        }
        do {
            let fm = FileManager.default
            if !resuming { fm.createFile(atPath: fileURL.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: fileURL)
            if resuming { try handle.seekToEnd() }
            lock.lock()
            self.handle = handle
            self.total = resuming ? existingBytes : 0
            lock.unlock()
        } catch {
            finish(.failure(error))
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let handle else { lock.unlock(); return }
        let running = total + data.count
        lock.unlock()
        if running > maxBytes {
            return abort(HTTPClientError.responseTooLarge)
        }
        do {
            try handle.write(contentsOf: data)
            lock.lock(); total = running; lock.unlock()
        } catch {
            abort(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let alreadyDone = completeFromExisting
        let bytes = total
        lock.unlock()
        if alreadyDone { return }
        if let error { return finish(.failure(error)) }
        finish(.success(bytes))
    }
}

/// Transport-level failures surfaced by the seam itself (distinct from a client's
/// status-code mapping, which each client owns — e.g. `TMDBError`).
public enum HTTPClientError: Error, Equatable, Sendable {
    /// The response was not an `HTTPURLResponse` (should not happen for http(s)).
    case nonHTTPResponse
    /// The circuit breaker is open for this dependency — fail fast (CC-05).
    case circuitOpen
    /// The response body exceeded the caller's byte cap (rejected without fully buffering).
    case responseTooLarge
    /// A non-2xx status on a path that only accepts success (e.g. the streaming `download`).
    case httpStatus(Int)
}

/// Accumulates a response body in URLSession-sized chunks while enforcing a byte cap, cancelling the transfer
/// the moment the cap is exceeded rather than buffering an oversize body and rejecting it afterwards.
///
/// A delegate is used rather than `URLSession.bytes(for:)` purely for speed: the async-bytes sequence yields one
/// `UInt8` at a time, so a 100 KB body costs 100k suspensions. `didReceive data:` hands over whole chunks.
private final class BoundedBodyCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let followingRedirects: Bool
    private let answeredByHead: @Sendable (HTTPURLResponse) -> Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?
    private var task: URLSessionDataTask?
    private var finished = false

    init(maxBytes: Int, followingRedirects: Bool, answeredByHead: @escaping @Sendable (HTTPURLResponse) -> Bool) {
        self.maxBytes = maxBytes
        self.followingRedirects = followingRedirects
        self.answeredByHead = answeredByHead
        super.init()
    }

    func attach(_ continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func bind(_ task: URLSessionDataTask) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// Resumes exactly once; later delegate callbacks (including the cancellation we trigger ourselves) no-op.
    private func finish(_ result: Result<(Data, HTTPURLResponse), any Error>) {
        lock.lock()
        guard !finished, let continuation else { lock.unlock(); return }
        finished = true
        self.continuation = nil
        buffer = Data()
        lock.unlock()
        continuation.resume(with: result)
    }

    // The completion-handler variant, not the `async` one: this runs on the session's delegate queue and takes
    // a lock, which is unavailable from an async context.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(HTTPClientError.nonHTTPResponse))
            return completionHandler(.cancel)
        }
        if answeredByHead(http) {
            finish(.success((Data(), http)))
            return completionHandler(.cancel)
        }
        // Reject a server that DECLARES an over-cap body before downloading any of it.
        if http.expectedContentLength > Int64(maxBytes) {
            finish(.failure(HTTPClientError.responseTooLarge))
            return completionHandler(.cancel)
        }
        lock.lock()
        self.response = http
        if http.expectedContentLength > 0 {
            buffer.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(followingRedirects ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let over = buffer.count + data.count > maxBytes
        if !over { buffer.append(data) }
        lock.unlock()
        // A chunked body with no declared length is capped here instead — cancel rather than keep buffering.
        if over {
            finish(.failure(HTTPClientError.responseTooLarge))
            cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(.failure(error))
            return
        }
        lock.lock()
        let body = buffer
        let http = response
        lock.unlock()
        guard let http else {
            finish(.failure(HTTPClientError.nonHTTPResponse))
            return
        }
        finish(.success((body, http)))
    }
}
