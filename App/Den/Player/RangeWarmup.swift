import DenKit
import Foundation

/// Pull the first few megabytes of a cached source so its CDN has the file hot when playback opens it.
///
/// A debrid link's first open often times out or answers 400 while the CDN is still pulling the file into
/// its own cache; doing that pull minutes early turns the next episode's cold open into a warm one. Bounded:
/// only a 206 that starts at byte 0 is read, a server that ignores Range is cancelled before any body, and
/// the read stops at `limit`. A redirect to another host carries only the Range header — the caller's
/// headers (debrid auth) are meant for the resolver, not for whoever it redirects to.
final class RangeWarmup: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let limit = 20 * 1024 * 1024

    private let originHost: String?
    private var received = 0
    private var outcome: String?
    private var continuation: CheckedContinuation<String, Never>?

    private init(originHost: String?) { self.originHost = originHost }

    /// Warm `url` and log what happened. Never throws and never affects playback — at worst the next
    /// episode opens cold, as it did before.
    static func warm(_ url: URL, headers: [String: String]?) async {
        let url = OriginRoutes.shared.local(url)   // at home, the ticket's LAN address
        let result = await RangeWarmup(originHost: url.host).run(url, headers: headers)
        DenLog.shared.info(.player, "next-episode warm-up: \(result)")
    }

    private func run(_ url: URL, headers: [String: String]?) async -> String {
        var request = URLRequest(url: url, timeoutInterval: 20)
        headers?.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue("bytes=0-\(Self.limit - 1)", forHTTPHeaderField: "Range")
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let result = await withCheckedContinuation { continuation in
            self.continuation = continuation
            session.dataTask(with: request).resume()
        }
        session.finishTasksAndInvalidate()
        return result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, target.host != originHost else { return completionHandler(request) }
        var stripped = URLRequest(url: target, timeoutInterval: request.timeoutInterval)
        stripped.setValue("bytes=0-\(Self.limit - 1)", forHTTPHeaderField: "Range")
        completionHandler(stripped)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let range = http?.value(forHTTPHeaderField: "Content-Range") ?? ""
        guard http?.statusCode == 206, range.hasPrefix("bytes 0-") else {
            outcome = "not warmed — HTTP \(http?.statusCode ?? 0)\(range.isEmpty ? " without a byte range" : "")"
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += data.count
        guard received >= Self.limit else { return }
        outcome = "warmed \(received / 1_048_576) MiB"
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result = outcome ?? error.map { "failed after \(received / 1_048_576) MiB: \($0.localizedDescription)" }
            ?? "warmed \(received / 1_048_576) MiB (the whole file)"
        continuation?.resume(returning: result)
        continuation = nil
    }
}
