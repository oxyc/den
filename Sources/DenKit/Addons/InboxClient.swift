import CryptoKit
import Foundation

/// A message the phone pushed to the TV's companion inbox (EPIC-companion-phone). Either add an
/// addon, or add a title to the watchlist. Decoded from the den-edge `/inbox/drain` payload;
/// malformed entries are dropped rather than failing the whole batch.
public enum CompanionMessage: Sendable, Equatable {
    case addon(URL)
    case watchlist(WatchlistPush)
    case play(PlayPush)
    case transport(PlaybackTransportPush)
    /// The user's BYO TMDB key, set on the phone and synced to the TV (COMP-10).
    case tmdbKey(String)
    /// A BYO metadata-service key set on the phone and synced to the TV — `service` is a whitelisted
    /// name ("omdb" for IMDb/RT ratings, "doesthedogdie" for content warnings). Extensible without a
    /// new message type per key.
    case apiKey(service: String, key: String)
    /// What the linked device calls itself ("Mac · Chrome"), sent when that changes, so the TV's list of
    /// linked devices names it — links made before devices said, too.
    case device(name: String, deviceID: String?)
}

/// A household transport command for the title already playing on one TV. The content coordinates make a delayed
/// command harmless after the viewer has moved on to another title; `sentAt` comes from the authenticated envelope.
public struct PlaybackTransportPush: Sendable, Equatable {
    public enum Action: String, Sendable, Equatable { case play, pause, skip }

    public let action: Action
    public let tmdbId: Int
    public let mediaType: MediaType
    public let season: Int?
    public let episode: Int?
    public let offsetSeconds: Double?
    public let sentAt: Date?

    public init(action: Action, tmdbId: Int, mediaType: MediaType, season: Int?, episode: Int?,
                offsetSeconds: Double? = nil, sentAt: Date? = nil) {
        self.action = action
        self.tmdbId = tmdbId
        self.mediaType = mediaType
        self.season = season
        self.episode = episode
        self.offsetSeconds = offsetSeconds
        self.sentAt = sentAt
    }

    public var identifier: MediaIdentifier { MediaIdentifier(tmdbId, mediaType) }
}

/// A "play this on the TV" push from the phone (COMP-08). Carries enough to resolve + present the
/// player; `season`/`episode` are set for a specific episode, else the TV picks a sensible default.
public struct PlayPush: Sendable, Equatable {
    public let tmdbId: Int
    public let mediaType: MediaType
    public let title: String
    public let season: Int?
    public let episode: Int?
    /// When the phone sent it. A play is now-or-never: one that waited in the queue is ignored (issue #8, N4).
    public let sentAt: Date?
    /// The sealed envelope's `id`, the secret its results are addressed and sealed under (play-results-v1 §1).
    public let requestID: String?

    public init(tmdbId: Int, mediaType: MediaType, title: String, season: Int?, episode: Int?, sentAt: Date? = nil, requestID: String? = nil) {
        self.tmdbId = tmdbId
        self.mediaType = mediaType
        self.title = title
        self.season = season
        self.episode = episode
        self.sentAt = sentAt
        self.requestID = requestID
    }

    public var identifier: MediaIdentifier { MediaIdentifier(tmdbId, mediaType) }
}

/// A watchlist add pushed from the phone. Carries just enough display to seed a `LibraryRecord`
/// without the TV re-fetching TMDB (the app maps it to a `MediaItem`).
public struct WatchlistPush: Sendable, Equatable {
    public let tmdbId: Int
    public let mediaType: MediaType
    public let title: String
    public let posterPath: String?
    public let year: Int?

    public init(tmdbId: Int, mediaType: MediaType, title: String, posterPath: String?, year: Int?) {
        self.tmdbId = tmdbId
        self.mediaType = mediaType
        self.title = title
        self.posterPath = posterPath
        self.year = year
    }

    public var identifier: MediaIdentifier { MediaIdentifier(tmdbId, mediaType) }
}

/// How a den-edge call names its link: the `inboxKey` travels in this header, never in a URL — URLs end up
/// in logs, proxies and caches.
public enum DenEdgeLink {
    public static let header = "x-den-link"
}

/// One linked device's queue: its inbox key and, for a paired link, the key its messages are sealed under.
public struct InboxLink: Sendable {
    public let inboxKey: String
    public let sealKey: SymmetricKey?

    public init(inboxKey: String, sealKey: SymmetricKey? = nil) {
        self.inboxKey = inboxKey
        self.sealKey = sealKey
    }
}

/// Drains the den-edge `/inbox` the phone pushes to (COMP-07). Single-use: a drain returns the
/// pending messages once and the relay deletes them, so applying them is idempotent per message.
public struct InboxClient: Sendable {
    let http: any HTTPClient
    let baseURL: URL
    /// Shared by every copy of this client, so a TV's poll remembers a 429's wait and an older den-edge.
    private let pacing = DrainPacing()

    public init(http: any HTTPClient, baseURL: URL) {
        self.http = http
        self.baseURL = baseURL
    }

    /// Queues one `POST /inbox/drain` may take: den-edge's `MAX_DRAIN_KEYS` (den-spec inbox-v1).
    static let drainBatchLimit = 16
    /// The wait after a 429 that names none. den-edge always sends `Retry-After`; its window is a minute.
    static let defaultRetryAfter: TimeInterval = 60

    /// What a drain poll has learned about den-edge: when a 429 said to come back, and whether this den-edge
    /// predates `POST /inbox/drain` (it answers 404 or 405), after which each queue is drained on its own.
    private final class DrainPacing: @unchecked Sendable {
        private let lock = NSLock()
        private var resumeAt: Date?
        private var singleOnly = false

        func wait(until date: Date) { lock.withLock { resumeAt = max(resumeAt ?? date, date) } }
        func isWaiting(at now: Date) -> Bool { lock.withLock { resumeAt.map { now < $0 } ?? false } }
        func useSingleDrains() { lock.withLock { singleOnly = true } }
        var usesSingleDrains: Bool { lock.withLock { singleOnly } }
    }

    /// How old a sealed message may be: the queue's lifetime on den-edge (den-spec inbox-v1 §3).
    public static let sealWindow: TimeInterval = 7 * 24 * 60 * 60
    /// How far ahead of this TV's clock a sealed message's time may be.
    static let sealAhead: TimeInterval = 24 * 60 * 60
    static let sealData = Data("den/inbox/v1".utf8)
    /// GET /inbox/drain (key in `x-den-link`) → the pending messages (empty if none). A non-200 or malformed
    /// batch yields `[]` — a companion push must never surface as an error on the TV.
    ///
    /// A paired link passes its `sealKey` (den-spec inbox-v1): then only sealed messages count — anything
    /// den-edge could have written itself is dropped — and `replay` refuses one already applied.
    public func drain(inboxKey: String, sealKey: SymmetricKey? = nil, replay: InboxReplayGuard? = nil,
                      now: Date = Date()) async -> [CompanionMessage] {
        var request = URLRequest(url: baseURL.appending(path: "inbox/drain"))
        request.setValue(inboxKey, forHTTPHeaderField: DenEdgeLink.header)
        request.cachePolicy = .reloadIgnoringLocalCacheData   // single-use drain — never a cached replay
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            DenLog.shared.error(.denedge, "inbox: drain failed: \(DenLog.errorClass(error))")
            return []
        }
        guard response.statusCode == 200 else {
            if response.statusCode == 429 { backOff(response, now: now) }
            DenLog.shared.error(.denedge, "inbox: drain answered \(response.statusCode)")
            return []
        }
        do {
            let wire = try JSONDecoder().decode(Wire.self, from: data)
            return Self.messages(wire.messages, sealKey: sealKey, replay: replay, now: now)
        } catch {
            DenLog.shared.error(.denedge, "inbox: drain answer unreadable: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Every link's queue, index-aligned with `links`: one `POST /inbox/drain` per sixteen (den-spec inbox-v1),
    /// where a TV once asked once per linked device every poll. Each queue is opened exactly as `drain(inboxKey:)`
    /// opens one. A failure is logged and reads as empty queues, never an error on the TV.
    ///
    /// den-edge refuses a request with one malformed key whole, so that chunk falls back to a drain per key and
    /// only the bad link misses out. A den-edge without the route (404/405) gets a drain per key from then on.
    /// After a 429 nothing is asked until its `Retry-After` has passed: the budget is shared with the per-key
    /// drain, so asking sooner only spends it.
    ///
    /// With `wait`, den-edge may hold the drain that many seconds until a message lands, while every queue is empty
    /// (inbox-v1 §3). Only a drain that fits one request asks: a hold on the first sixteen would delay the rest.
    public func drain(links: [InboxLink], replay: InboxReplayGuard? = nil, now: Date = Date(),
                      wait: Int? = nil) async -> [[CompanionMessage]] {
        await poll(links: links, replay: replay, now: now, wait: wait).queues
    }

    /// `drain(links:)`, with what the drain was for the held poll that paces it (`HeldPoll.Outcome`): `.changed` when
    /// a message arrived; `.failed` when a drain was throttled, unreachable or unreadable; `.quiet` for an empty
    /// answer to a held drain; `.unheld` when nothing asked for a hold — a `Retry-After` still running, more links
    /// than one request takes, or drains per link.
    public func poll(links: [InboxLink], replay: InboxReplayGuard? = nil, now: Date = Date(),
                     wait: Int? = nil) async -> (queues: [[CompanionMessage]], outcome: HeldPoll.Outcome) {
        var queues = [[CompanionMessage]](repeating: [], count: links.count)
        guard !pacing.isWaiting(at: now) else { return (queues, .unheld) }
        let wait = links.count <= Self.drainBatchLimit ? wait : nil
        var held = wait != nil
        var failed = false
        var start = 0
        drains: while start < links.count, !pacing.usesSingleDrains {
            let end = min(start + Self.drainBatchLimit, links.count)
            switch await drainBatch(Array(links[start..<end]), replay: replay, now: now, wait: wait) {
            case .drained(let batch):
                queues.replaceSubrange(start..<end, with: batch)
            case .refused:
                held = false
                queues.replaceSubrange(start..<end, with: await drainEach(Array(links[start..<end]), replay: replay, now: now))
            case .unsupported:
                DenLog.shared.notice(.denedge, "inbox: den-edge has no multi-key drain — draining each link on its own")
                pacing.useSingleDrains()
                continue
            case .stop:
                failed = true
                break drains
            }
            start = end
        }
        if !failed, start < links.count {
            held = false
            queues.replaceSubrange(start..<links.count, with: await drainEach(Array(links[start...]), replay: replay, now: now))
        }
        let outcome: HeldPoll.Outcome = if queues.contains(where: { !$0.isEmpty }) {
            .changed
        } else if Task.isCancelled {
            .cancelled
        } else if failed {
            .failed
        } else {
            held ? .quiet : .unheld
        }
        return (queues, outcome)
    }

    private enum BatchOutcome {
        case drained([[CompanionMessage]])
        /// den-edge refused the keys (400): drain them one at a time, so one bad link doesn't hold up the rest.
        case refused
        /// This den-edge predates the route.
        case unsupported
        /// Throttled, unreachable or unreadable: logged, and nothing more is asked this poll.
        case stop
    }

    private func drainBatch(_ links: [InboxLink], replay: InboxReplayGuard?, now: Date, wait: Int?) async -> BatchOutcome {
        var url = baseURL.appending(path: "inbox/drain")
        if let wait { url.append(queryItems: [URLQueryItem(name: "wait", value: String(wait))]) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let wait {
            request.timeoutInterval = TimeInterval(wait + 10)
            request.allowHeldAnswer(timeout: request.timeoutInterval)
        }
        // The keys go in the body, which den-edge never logs, as the header carries one.
        request.httpBody = try? JSONEncoder().encode(["keys": links.map(\.inboxKey)])
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            DenLog.shared.error(.denedge, "inbox: drain of \(links.count) failed: \(DenLog.errorClass(error))")
            return .stop
        }
        switch response.statusCode {
        case 200:
            break
        case 404, 405:
            return .unsupported
        case 400:
            DenLog.shared.error(.denedge, "inbox: den-edge refused the keys of \(links.count) links (\(Self.errorCode(data))) "
                                + "— draining each on its own")
            return .refused
        case 429:
            backOff(response, now: now)
            DenLog.shared.notice(.denedge, "inbox: drain throttled — waiting \(Self.retryAfter(response))s")
            return .stop
        default:
            DenLog.shared.error(.denedge, "inbox: drain of \(links.count) answered \(response.statusCode)")
            return .stop
        }
        struct Many: Decodable { let queues: [[Wire.Entry]] }
        let many: Many
        do {
            many = try JSONDecoder().decode(Many.self, from: data)
        } catch {
            DenLog.shared.error(.denedge, "inbox: drain answer unreadable: \(DenLog.errorClass(error))")
            return .stop
        }
        // den-edge emptied these queues; a misaligned answer can't be matched to its links, so it is dropped loudly.
        guard many.queues.count == links.count else {
            DenLog.shared.error(.denedge, "inbox: drain answered \(many.queues.count) queues for \(links.count) keys — dropped")
            return .stop
        }
        return .drained(zip(links, many.queues).map { link, entries in
            Self.messages(entries, sealKey: link.sealKey, replay: replay, now: now)
        })
    }

    /// A drain per link, concurrently, so one slow queue doesn't hold up the others.
    private func drainEach(_ links: [InboxLink], replay: InboxReplayGuard?, now: Date) async -> [[CompanionMessage]] {
        await withTaskGroup(of: (Int, [CompanionMessage]).self) { group in
            for (index, link) in links.enumerated() {
                group.addTask { (index, await drain(inboxKey: link.inboxKey, sealKey: link.sealKey, replay: replay, now: now)) }
            }
            var queues = [[CompanionMessage]](repeating: [], count: links.count)
            for await (index, messages) in group { queues[index] = messages }
            return queues
        }
    }

    private func backOff(_ response: HTTPURLResponse, now: Date) {
        pacing.wait(until: now.addingTimeInterval(Self.retryAfter(response)))
    }

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval {
        response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).map { max($0, 1) } ?? defaultRetryAfter
    }

    private static func errorCode(_ data: Data) -> String {
        struct Refusal: Decodable { let error: String }
        return (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "no reason given"
    }

    /// A queue's entries as messages. A paired link (`sealKey`) takes only sealed messages — anything den-edge
    /// could have written itself is dropped — and `replay` refuses one already applied. Legacy links retain their
    /// non-playback cleartext messages for migration only. Starting or controlling playback always requires a
    /// sealed, authenticated sender; inbox-v1 §5 has never authorized cleartext playback.
    private static func messages(_ entries: [Wire.Entry], sealKey: SymmetricKey?, replay: InboxReplayGuard?,
                                 now: Date) -> [CompanionMessage] {
        guard let sealKey else {
            return entries.compactMap { entry in
                guard let message = entry.message?.decoded else { return nil }
                switch message {
                case .play, .transport:
                    DenLog.shared.notice(.pairing, "inbox: dropped playback command from a legacy unsealed link")
                    return nil
                default:
                    return message
                }
            }
        }
        return entries.compactMap { (entry: Wire.Entry) -> CompanionMessage? in
            guard let sealed = entry.sealed, let opened = Self.open(sealed, key: sealKey, now: now) else {
                DenLog.shared.info(.pairing, "inbox: dropped a message on a paired link that wasn't sealed for it")
                return nil
            }
            guard replay?.admit(opened.id, now: now) ?? true else {
                DenLog.shared.info(.pairing, "inbox: dropped a sealed message already applied")
                return nil
            }
            return opened.message
        }
    }

    /// A sealed message opened and checked (den-spec inbox-v1 §3): it opens under the link's key, carries an id,
    /// and was sent within the queue's week. Nil otherwise. A play takes its time from the sealed envelope.
    static func open(_ sealed: String, key: SymmetricKey, now: Date) -> (id: String, message: CompanionMessage)? {
        struct Envelope: Decodable {
            let id: String
            let sentAt: Double
            let message: Wire.Message
        }
        guard let combined = LibraryWire.fromBase64url(sealed),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key, authenticating: sealData),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: plain),
              envelope.id.count == 32,
              envelope.id.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return nil }
        let sentAt = Date(timeIntervalSince1970: envelope.sentAt / 1000)
        guard now.timeIntervalSince(sentAt) <= sealWindow, sentAt.timeIntervalSince(now) <= sealAhead,
              var message = envelope.message.decoded else { return nil }
        if case .play(let push) = message {
            message = .play(PlayPush(tmdbId: push.tmdbId, mediaType: push.mediaType, title: push.title,
                                     season: push.season, episode: push.episode, sentAt: sentAt, requestID: envelope.id))
        } else if case .transport(let push) = message {
            message = .transport(PlaybackTransportPush(action: push.action, tmdbId: push.tmdbId,
                                                        mediaType: push.mediaType, season: push.season,
                                                        episode: push.episode,
                                                        offsetSeconds: push.offsetSeconds, sentAt: sentAt))
        }
        return (envelope.id, message)
    }

    /// DELETE /link (key in `x-den-link`): on unlinking, erase what the link left on den-edge — its inbox, and the
    /// plugins and settings it shared — so a device the TV no longer trusts can't read or add to them. Returns
    /// whether den-edge confirmed; a failure is logged, and the link is gone from the TV either way.
    @discardableResult
    public func forget(inboxKey: String) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "link"))
        request.httpMethod = "DELETE"
        request.setValue(inboxKey, forHTTPHeaderField: DenEdgeLink.header)
        do {
            let (_, response) = try await http.data(for: request)
            guard response.statusCode == 200 else {
                DenLog.shared.error(.denedge, "unlink: den-edge answered \(response.statusCode) — the link's data stays")
                return false
            }
            return true
        } catch {
            DenLog.shared.error(.denedge, "unlink: den-edge unreachable — the link's data stays: \(DenLog.errorClass(error))")
            return false
        }
    }

    private struct Wire: Decodable {
        let messages: [Entry]

        /// One queued message: a cleartext one, or a paired device's sealed one, which only its link key opens.
        struct Entry: Decodable {
            let message: Message?
            let sealed: String?

            init(from decoder: any Decoder) throws {
                message = try? Message(from: decoder)
                sealed = (try? Sealed(from: decoder))?.sealed
            }
        }

        struct Sealed: Decodable { let sealed: String }

        struct Message: Decodable {
            let type: String
            let manifestUrl: String?
            let tmdbId: Int?
            let mediaType: String?
            let title: String?
            let posterPath: String?
            let year: Int?
            let season: Int?
            let episode: Int?
            let key: String?
            let service: String?
            let name: String?
            let deviceId: String?
            let action: String?
            let offsetSeconds: Double?
            /// Unix ms.
            let sentAt: Double?

            /// BYO metadata-service keys the companion may set (never the sensitive Keychain items — tracker
            /// tokens, the PIN, Jellyfin/Plex tokens). Keep in step with the app's `apiKey` dispatch.
            static let allowedServices: Set<String> = ["omdb", "doesthedogdie"]

            /// Map a wire message to a typed `CompanionMessage`, dropping anything malformed.
            var decoded: CompanionMessage? {
                switch type {
                case "addon":
                    guard let raw = manifestUrl, let url = URL(string: raw),
                          AddonClient.acceptsAddonURL(url) else { return nil }   // https, or http on the LAN
                    return .addon(url)
                case "watchlist":
                    guard let tmdbId, let mediaType = mediaType.flatMap(MediaType.init(rawValue:)),
                          mediaType != .person, let title, !title.isEmpty else { return nil }
                    return .watchlist(WatchlistPush(tmdbId: tmdbId, mediaType: mediaType, title: title,
                                                    posterPath: posterPath, year: year))
                case "play":
                    guard let tmdbId, let mediaType = mediaType.flatMap(MediaType.init(rawValue:)),
                          mediaType != .person, let title, !title.isEmpty else { return nil }
                    return .play(PlayPush(tmdbId: tmdbId, mediaType: mediaType, title: title,
                                          season: season, episode: episode,
                                          sentAt: sentAt.map { Date(timeIntervalSince1970: $0 / 1000) }))
                case "transport":
                    guard let action = action.flatMap(PlaybackTransportPush.Action.init(rawValue:)),
                          let tmdbId, let mediaType = mediaType.flatMap(MediaType.init(rawValue:)),
                          mediaType != .person,
                          action == .skip ? offsetSeconds.map({ $0.isFinite && abs($0) <= 600 }) == true
                              : offsetSeconds == nil else { return nil }
                    return .transport(PlaybackTransportPush(action: action, tmdbId: tmdbId,
                                                             mediaType: mediaType, season: season,
                                                             episode: episode,
                                                             offsetSeconds: offsetSeconds,
                                                             sentAt: sentAt.map {
                                                                 Date(timeIntervalSince1970: $0 / 1000)
                                                             }))
                case "tmdbKey":
                    guard let key, !key.isEmpty else { return nil }
                    return .tmdbKey(key)
                case "apiKey":
                    guard let service, Self.allowedServices.contains(service), let key, !key.isEmpty else { return nil }
                    return .apiKey(service: service, key: key)
                case "device":
                    // den-edge already trims and bounds it; a TV behind an older den-edge still gets a short name.
                    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                    guard deviceId.map(Pairing.isStampDeviceID) ?? true else { return nil }
                    return .device(name: String(name.prefix(40)), deviceID: deviceId)
                default:
                    return nil
                }
            }
        }
    }
}
