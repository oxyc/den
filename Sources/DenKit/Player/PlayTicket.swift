import Foundation

/// What a play ticket answers when it is asked before the engine opens it.
///
/// A source an addon lists as cached can still answer `202` for the seconds the debrid takes to add it to the
/// account (or while an add Hearth already sent is in flight). The engine cannot read a 202: its probe reads the
/// small JSON body as the file, finds no streams, writes SDR display criteria for an HDR or Dolby Vision release,
/// and later reopens the stream once it turns into a redirect — a TV mode switch and seconds of black in the middle
/// of playback. So the player asks the ticket itself, waits out the 202, and hands the engine a ticket that answers
/// with its redirect.
public enum PlayTicketAnswer: Sendable, Equatable {
    /// Hand the ticket to the engine. A redirect or the media itself, and also every answer that is neither "still
    /// preparing" nor "dead" (a 410 expired ticket, a 5xx, a transport failure): those reach the engine exactly as
    /// they did before this ask existed, and its failure classification decides what they mean.
    case open
    /// `202`: the service is still fetching the release. `progress` is 0…1 when the body says; `retryAfter` is the
    /// wait the answer named, in seconds.
    case preparing(progress: Double?, retryAfter: TimeInterval?)
    /// `404`: the service can't deliver this source at all (a release nothing can download). Waiting can't help,
    /// so the player moves on at once instead of handing the engine an answer it would only fail on.
    case dead

    /// Read one answer. Only the status and the small JSON body of a 202 are looked at.
    public static func classify(_ response: HTTPURLResponse, body: Data, now: Date = Date()) -> PlayTicketAnswer {
        if response.statusCode == 404 { return .dead }
        guard response.statusCode == 202 else { return .open }
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let progress = ((object?["progress"] as? NSNumber)?.doubleValue)
            .flatMap { $0.isFinite ? Swift.min(1, Swift.max(0, $0)) : nil }
        return .preparing(progress: progress, retryAfter: RetryPolicy.retryAfter(for: response, now: now))
    }
}

/// How a player asks a play ticket whether it can be opened yet, and waits between asks. Both native players poll
/// through one of these; tests replace it.
public struct PlayTicketAsking: Sendable {
    public var ask: @Sendable (URL, [String: String]?) async -> PlayTicketAnswer
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(ask: @escaping @Sendable (URL, [String: String]?) async -> PlayTicketAnswer = {
                    await PlayTicket.ask($0, headers: $1)
                },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.ask = ask
        self.sleep = sleep
    }
}

/// Asks a play ticket whether it can be opened yet, without following its redirect: the redirect is the answer,
/// and following it would start pulling the media.
public enum PlayTicket {
    /// How often a ticket answering 202 is asked again when it names no `Retry-After`: the cadence Hearth's play
    /// route is built to be polled at.
    public static let pollInterval: TimeInterval = 2

    /// The answer to a 202 is tiny JSON; a body past this is not one, and is not read.
    static let maximumAnswerBytes = 4 * 1_024

    /// A Hearth or scout play ticket: `…/p/<ticket>` or `…/<config>/play/<token>`. Direct links from other addons
    /// are not asked, so this costs them nothing.
    public static func isTicket(_ url: URL) -> Bool {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2, !(parts.last ?? "").isEmpty else { return false }
        return ["p", "play"].contains(parts[parts.count - 2])
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData   // a cached 202 would wait forever
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    /// Ask `url` once. Any answer but a 202 returns on its status line, before any body is read; a transport
    /// failure is `.open`, because it says nothing about the source and the engine's own open reports it.
    public static func ask(_ url: URL, headers: [String: String]?,
                           session: URLSession? = nil) async -> PlayTicketAnswer {
        var request = URLRequest(url: url)
        headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        do {
            let (body, http) = try await (session ?? Self.session).boundedData(
                for: request, maxBytes: maximumAnswerBytes, followingRedirects: false,
                answeredByHead: { $0.statusCode != 202 })
            return PlayTicketAnswer.classify(http, body: body)
        } catch {
            return .open
        }
    }
}
