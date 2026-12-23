import Foundation

extension PlayResult {
    private var rank: Int {
        switch state {
        case .preparing: 1
        case .failed: 2
        case .playing: 3
        }
    }

    /// play-results-v1 §3 *Order*: the highest state by rank, then the latest `at`, so a reordered or replayed result
    /// never moves a request back.
    public static func strongest(_ results: [PlayResult]) -> PlayResult? {
        results.reduce(nil as PlayResult?) { best, next in
            guard let best else { return next }
            if next.rank != best.rank { return next.rank > best.rank ? next : best }
            return next.at > best.at ? next : best
        }
    }
}

extension PlayResultReason {
    /// play-results-v1 §7: a failure a new request could still get past. The others need another title, another
    /// profile or nothing at all.
    public var canRetry: Bool { self == .expired || self == .failed }
}

/// Reads a request's sealed results at den-edge (`GET /play/result/{address}`, play-results-v1 §5) with the household
/// member proof.
public struct PlayResultClient: Sendable {
    /// den-edge holds a read up to this many seconds.
    public static let heldSeconds = 25

    private let http: any HTTPClient
    private let baseURL: URL
    private let member: @Sendable () -> LibraryWire.Keys?

    public init(http: any HTTPClient, baseURL: URL, member: @escaping @Sendable () -> LibraryWire.Keys?) {
        self.http = http
        self.baseURL = baseURL
        self.member = member
    }

    /// Every sealed result stored for `address`, once there are more than `after` or `wait` seconds pass. Nil when the
    /// read failed: den-edge answered an error, or was not reached.
    public func read(address: String, after: Int, wait: Int) async -> [String]? {
        guard let member = member(),
              var components = URLComponents(url: baseURL.appending(path: "play/result/\(address)"),
                                             resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "after", value: String(after)),
                                 URLQueryItem(name: "wait", value: String(wait))]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = TimeInterval(15 + wait)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\(member.id):\(member.member)", forHTTPHeaderField: "x-den-library-member")
        guard let (data, response) = try? await http.data(for: request), response.statusCode == 200 else { return nil }
        struct Answer: Decodable { let results: [String] }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.results
    }
}

/// A requester's wait on one Play on TV request's results (play-results-v1 §7): one held read at a time, until the
/// request's own `playing`, the play window ends, or the caller no longer owns the request.
public enum PlayResultWatcher {
    /// The TV's own play window: past it the receiver ignores the request, so waiting longer proves nothing.
    public static let window: TimeInterval = 120
    /// A read that came back early with nothing new is never asked again at once.
    public static let earlyDelay: Duration = .seconds(2)

    public typealias Read = @Sendable (_ address: String, _ after: Int, _ wait: Int) async -> [String]?

    /// A fresh request id: 16 random bytes as 32 lowercase hex (the household envelope's `id`).
    public static func newRequestID() -> String { LibraryWire.hex(Pairing.randomBytes(16)) }

    /// Hands each change of the strongest result to `seen`; returns at `playing`, at the end of the window, when
    /// `isCurrent` turns false or when the task is cancelled. Returns whether the wait ended without a terminal
    /// `playing`, so the caller can show the request as unconfirmed.
    @MainActor @discardableResult
    public static func watch(
        requestID: String, now: @escaping () -> Date = Date.init,
        sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        isCurrent: @escaping () -> Bool = { true }, read: Read,
        seen: (PlayResult) -> Void
    ) async -> Bool {
        guard let address = PlayResultCodec.address(forRequest: requestID) else { return true }
        let deadline = now().addingTimeInterval(window)
        var count = 0
        var shown: PlayResult?
        while !Task.isCancelled, isCurrent(), now() < deadline {
            let wait = min(PlayResultClient.heldSeconds, max(1, Int(deadline.timeIntervalSince(now()))))
            let sealed = await read(address, count, wait)
            guard !Task.isCancelled, isCurrent() else { return true }
            guard let sealed, sealed.count > count else {
                await sleep(earlyDelay)
                continue
            }
            count = sealed.count
            let best = PlayResult.strongest(sealed.compactMap { PlayResultCodec.open($0, forRequest: requestID) })
            if let best, best.state != shown?.state || best.reason != shown?.reason {
                shown = best
                seen(best)
            }
            if best?.state == .playing { return false }
        }
        return true
    }
}
