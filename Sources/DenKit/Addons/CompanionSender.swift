import CryptoKit
import Foundation

private struct OutboundEnvelope<Message: Encodable>: Encodable {
    let id: String
    let sentAt: Int64
    let message: Message
}

private struct AppendBody: Encodable { let sealed: String }

/// What den-edge could establish about a receiver holding this exact inbox queue open.
///
/// `unavailable` is deliberately distinct from `notListening`: an older den-edge or a failed probe did not prove
/// that the receiver is asleep, so callers can apply the inbox-v1 rollout rule without mistaking uncertainty for
/// liveness or absence.
public enum InboxListeningState: Sendable, Equatable {
    case listening
    case notListening
    case unavailable
}

extension InboxClient {
    /// den-edge's inbox-v1 bound, checked before making a request so an oversized payload cannot be mistaken for
    /// a relay outage by a caller.
    private static let maxSealedCharacters = 4_096

    /// Ask whether a receiver is presently holding a drain on this household queue (inbox-v1 §3).
    ///
    /// The raw play capability never leaves this client: only its derived inbox credential is sent, in the same
    /// header as append. A refused, malformed, or unreachable answer is unknown rather than evidence that the TV
    /// is sleeping.
    public func listening(householdPlayKey: Data) async -> InboxListeningState {
        guard householdPlayKey.count == 32 else { return .unavailable }
        var request = URLRequest(url: baseURL.appending(path: "inbox/listening"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(Pairing.linkCredential(householdPlayKey), forHTTPHeaderField: DenEdgeLink.header)
        request.httpBody = Data("{}".utf8)
        guard let (data, response) = try? await http.data(for: request), response.statusCode == 200 else {
            return .unavailable
        }
        struct Answer: Decodable { let listening: Bool }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return .unavailable }
        return answer.listening ? .listening : .notListening
    }

    /// Add a title to the paired TV's watchlist. Watchlist changes travel on the pairing link; unlike playback,
    /// they never use the household play queue.
    public func sendWatchlist(linkKey: Data, push: WatchlistPush, now: Date = Date()) async -> Bool {
        struct Message: Encodable {
            let type = "watchlist"
            let tmdbId: Int
            let mediaType: MediaType
            let title: String
            let posterPath: String?
            let year: Int?
        }
        guard Self.validTitle(push.tmdbId, push.mediaType, push.title) else { return false }
        return await send(
            credential: Pairing.linkCredential(linkKey), key: linkKey, now: now,
            message: Message(tmdbId: push.tmdbId, mediaType: push.mediaType, title: push.title,
                             posterPath: push.posterPath, year: push.year))
    }

    /// Ask one household TV to play a title. The key is that TV's `<d>.play` value, not a pairing link key:
    /// inbox-v1 §5 gives playback-start authority only to the household queue derived from this key.
    /// `requestID` is the envelope's id, which a requester watching the TV's results (play-results-v1) derives their
    /// address from; it is 32 lowercase hex, and random when not given.
    public func sendPlay(householdPlayKey: Data, push: PlayPush, requestID: String? = nil,
                         now: Date = Date()) async -> Bool {
        struct Message: Encodable {
            let type = "play"
            let tmdbId: Int
            let mediaType: MediaType
            let title: String
            let season: Int?
            let episode: Int?
        }
        guard Self.validTitle(push.tmdbId, push.mediaType, push.title),
              Self.validCoordinates(season: push.season, episode: push.episode),
              requestID.map({ PlayResultCodec.address(forRequest: $0) != nil }) ?? true else { return false }
        return await send(
            credential: Pairing.linkCredential(householdPlayKey), key: householdPlayKey, now: now, id: requestID,
            message: Message(tmdbId: push.tmdbId, mediaType: push.mediaType, title: push.title,
                             season: push.season, episode: push.episode))
    }

    /// Control the named title already playing on one household TV. Like Play, transport uses that TV's
    /// `<d>.play` capability: paired links do not grant playback authority.
    public func sendTransport(householdPlayKey: Data, push: PlaybackTransportPush,
                              now: Date = Date()) async -> Bool {
        struct Message: Encodable {
            let type = "transport"
            let action: String
            let tmdbId: Int
            let mediaType: MediaType
            let season: Int?
            let episode: Int?
            let offsetSeconds: Double?
        }
        guard push.tmdbId > 0, push.mediaType != .person,
              Self.validCoordinates(season: push.season, episode: push.episode),
              Self.validTransport(action: push.action, offsetSeconds: push.offsetSeconds) else { return false }
        return await send(
            credential: Pairing.linkCredential(householdPlayKey), key: householdPlayKey, now: now,
            message: Message(action: push.action.rawValue, tmdbId: push.tmdbId, mediaType: push.mediaType,
                             season: push.season, episode: push.episode, offsetSeconds: push.offsetSeconds))
    }

    /// Tell a pairing host this device's label and stable library identity. This is sealed like every other
    /// paired message; den-edge sees only the link credential and ciphertext.
    public func sendDevice(linkKey: Data, name: String, deviceID: String, now: Date = Date()) async -> Bool {
        struct Device: Encodable { let type = "device"; let name: String; let deviceId: String }
        let name = Pairing.cleanLabel(name)
        guard Pairing.isStampDeviceID(deviceID), !name.isEmpty else { return false }
        return await send(credential: Pairing.linkCredential(linkKey), key: linkKey, now: now,
                          message: Device(name: name, deviceId: deviceID))
    }

    /// The one sender path for every typed message. The generic is deliberately private: callers cannot smuggle an
    /// arbitrary message type onto a link or household queue, and every public entry point validates its own fields.
    private func send<Message: Encodable>(credential: String, key: Data, now: Date, id: String? = nil,
                                          message: Message) async -> Bool {
        let milliseconds = now.timeIntervalSince1970 * 1_000
        guard key.count == 32, milliseconds.isFinite,
              milliseconds >= Double(Int64.min), milliseconds <= Double(Int64.max) else { return false }
        let envelope = OutboundEnvelope(id: id ?? LibraryWire.hex(Pairing.randomBytes(16)), sentAt: Int64(milliseconds),
                                        message: message)
        guard let plaintext = try? JSONEncoder().encode(envelope),
              let sealed = try? AES.GCM.seal(plaintext, using: Pairing.linkEncryptionKey(key),
                                             authenticating: Self.sealData),
              let combined = sealed.combined else { return false }
        let encoded = LibraryWire.base64url(combined)
        guard encoded.count <= Self.maxSealedCharacters else { return false }
        var request = URLRequest(url: baseURL.appending(path: "inbox/append"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(credential, forHTTPHeaderField: DenEdgeLink.header)
        request.httpBody = try? JSONEncoder().encode(AppendBody(sealed: encoded))
        guard let (_, response) = try? await http.data(for: request) else { return false }
        return response.statusCode == 200
    }

    private static func validTitle(_ tmdbID: Int, _ mediaType: MediaType, _ title: String) -> Bool {
        tmdbID > 0 && mediaType != .person && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Episode coordinates are either absent (let the TV choose) or a complete, positive coordinate.
    private static func validCoordinates(season: Int?, episode: Int?) -> Bool {
        switch (season, episode) {
        case (nil, nil): true
        case let (season?, episode?): season >= 0 && episode > 0
        default: false
        }
    }

    /// inbox-v1 live transport: play/pause carry no offset; skip carries one finite delta bounded to ten minutes.
    private static func validTransport(action: PlaybackTransportPush.Action, offsetSeconds: Double?) -> Bool {
        switch action {
        case .play, .pause:
            offsetSeconds == nil
        case .skip:
            offsetSeconds.map { $0.isFinite && abs($0) <= 600 } == true
        }
    }
}
