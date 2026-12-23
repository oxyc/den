@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Public-API transport for add-on `proxyHeaders`.
///
/// AVFoundation does not expose an option for arbitrary HTTP fields. Using the similarly named, exported-but-
/// undocumented asset option is App Store fragile. A custom-scheme asset and its documented resource-loader seam
/// instead let URLSession make every request, including relative HLS children. Absolute HLS child URLs are rewritten
/// to the same custom schemes before AVFoundation sees them, so headers are not silently lost after the manifest.
final class AVHeaderResourceLoader: NSObject, AVAssetResourceLoaderDelegate,
    URLSessionDataDelegate, @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let loading: AVAssetResourceLoadingRequest
        var response: HTTPURLResponse?
        var playlist = false
        var buffered = Data()

        init(_ loading: AVAssetResourceLoadingRequest) { self.loading = loading }
    }

    private let headers: [String: String]
    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var session: URLSession!

    init(headers: [String: String]) {
        self.headers = headers
        super.init()
        let queue = OperationQueue()
        queue.name = "fi.oxy.den.avplayer.headers"
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
    }

    deinit { session?.invalidateAndCancel() }

    func invalidate() {
        session.invalidateAndCancel()
        let pending = lock.withLock {
            defer { entries.removeAll() }
            return Array(entries.values)
        }
        for entry in pending where !entry.loading.isCancelled {
            entry.loading.finishLoading(with: CancellationError())
        }
    }

    static func wrapping(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "den-\(scheme)"
        return parts.url
    }

    static func unwrapping(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["den-http", "den-https"].contains(scheme),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = String(scheme.dropFirst(4))
        return parts.url
    }

    static func rewritePlaylist(_ data: Data) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        text = text.replacingOccurrences(of: "https://", with: "den-https://")
            .replacingOccurrences(of: "http://", with: "den-http://")
        return Data(text.utf8)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let customURL = loadingRequest.request.url,
              let networkURL = Self.unwrapping(customURL) else { return false }
        var request = loadingRequest.request
        request.url = networkURL
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        if let data = loadingRequest.dataRequest {
            let start = data.currentOffset
            let range = data.requestsAllDataToEndOfResource
                ? "bytes=\(start)-"
                : "bytes=\(start)-\(start + Int64(max(0, data.requestedLength - 1)))"
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        lock.withLock { entries[task.taskIdentifier] = Entry(loadingRequest) }
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let taskID = lock.withLock {
            entries.first(where: { $0.value.loading === loadingRequest })?.key
        }
        if let taskID { session.getAllTasks { tasks in tasks.first { $0.taskIdentifier == taskID }?.cancel() } }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let entry = lock.withLock({ entries[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            _ = lock.withLock { entries.removeValue(forKey: dataTask.taskIdentifier) }
            let status = (response as? HTTPURLResponse)?.statusCode
            let error = NSError(
                domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse,
                userInfo: status.map { ["HTTPStatus": $0] } ?? [:]
            )
            entry.loading.finishLoading(with: error)
            completionHandler(.cancel)
            return
        }
        entry.response = http
        entry.playlist = Self.isPlaylist(http)
        if !entry.playlist { Self.fillContentInformation(entry.loading, from: http, length: nil) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let entry = lock.withLock({ entries[dataTask.taskIdentifier] }) else { return }
        if entry.playlist { entry.buffered.append(data) } else { entry.loading.dataRequest?.respond(with: data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: (any Error)?) {
        guard let entry = lock.withLock({ entries.removeValue(forKey: task.taskIdentifier) }) else { return }
        guard !entry.loading.isCancelled else { return }
        if let error {
            entry.loading.finishLoading(with: error)
        } else if entry.playlist, let response = entry.response {
            let rewritten = Self.rewritePlaylist(entry.buffered)
            Self.fillContentInformation(entry.loading, from: response, length: Int64(rewritten.count))
            entry.loading.dataRequest?.respond(with: rewritten)
            entry.loading.finishLoading()
        } else {
            entry.loading.finishLoading()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        var redirected = request
        for (field, value) in headers { redirected.setValue(value, forHTTPHeaderField: field) }
        completionHandler(redirected)
    }

    private static func isPlaylist(_ response: HTTPURLResponse) -> Bool {
        let mime = response.mimeType?.lowercased() ?? ""
        return mime.contains("mpegurl") || response.url?.pathExtension.lowercased() == "m3u8"
    }

    private static func fillContentInformation(_ loading: AVAssetResourceLoadingRequest,
                                               from response: HTTPURLResponse, length: Int64?) {
        guard let info = loading.contentInformationRequest else { return }
        if let mime = response.mimeType, let type = UTType(mimeType: mime)?.identifier,
           info.allowedContentTypes?.contains(type) != false {
            info.contentType = type
        }
        info.contentLength = length ?? totalLength(response)
        info.isByteRangeAccessSupported = response.value(forHTTPHeaderField: "Accept-Ranges") == "bytes"
            || response.statusCode == 206
    }

    private static func totalLength(_ response: HTTPURLResponse) -> Int64 {
        if let range = response.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last.flatMap({ Int64($0) }) { return total }
        return max(0, response.expectedContentLength)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
