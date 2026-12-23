import CryptoKit
import Foundation

/// What a TV says back about a Play on TV request it took (den-spec wire/play-results-v1.md): that it is
/// preparing the source, that the player started, or why it did not.
public enum PlayResultState: String, Sendable, Equatable {
    case preparing, playing, failed
}

/// Why a request will not play (play-results-v1 §3).
public enum PlayResultReason: String, Sendable, Equatable {
    /// A content limit, the active profile or a parental check refused it.
    case notAllowed = "not_allowed"
    case noSource = "no_source"
    case noTrailer = "no_trailer"
    /// It reached the TV after its play window.
    case expired
    /// A newer play replaced it before it started.
    case superseded
    /// The player gave up, no page could start it, or the source failed after it was chosen.
    case failed
}

public struct PlayResult: Sendable, Equatable {
    public let state: PlayResultState
    public let reason: PlayResultReason?
    /// When the receiver observed it, Unix ms.
    public let at: Int64

    public init(state: PlayResultState, reason: PlayResultReason? = nil, at: Int64) {
        self.state = state
        self.reason = reason
        self.at = at
    }
}

/// The bytes of play-results-v1 §1–2: a request's result address and key from its id, and a sealed result.
public enum PlayResultCodec {
    static let salt = Data("den/play-result/v1".utf8)
    static let plaintextLength = 128

    /// The request's 16 secret bytes: its id is 32 lowercase hex characters.
    private static func secret(_ id: String) -> SymmetricKey? {
        guard id.utf8.count == 32, id.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              let bytes = LibraryWire.fromHex(id) else { return nil }
        return SymmetricKey(data: bytes)
    }

    private static func derive(_ id: String, info: String, count: Int) -> SymmetricKey? {
        secret(id).map {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: $0, salt: salt, info: Data(info.utf8), outputByteCount: count)
        }
    }

    private static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    /// Where the request's results are stored at den-edge: 32 hex characters.
    public static func address(forRequest id: String) -> String? {
        derive(id, info: "address", count: 16).map { LibraryWire.hex(bytes($0)) }
    }

    static func key(forRequest id: String) -> SymmetricKey? { derive(id, info: "key", count: 32) }

    private static func aad(_ address: String) -> Data { salt + Data([0]) + Data(address.utf8) }

    /// The result as JSON with sorted members, padded with spaces to exactly 128 bytes.
    static func plaintext(_ result: PlayResult) -> Data {
        var json = "{\"at\":\(result.at)"
        if let reason = result.reason { json += ",\"reason\":\"\(reason.rawValue)\"" }
        json += ",\"state\":\"\(result.state.rawValue)\",\"v\":1}"
        var data = Data(json.utf8)
        if data.count < plaintextLength { data.append(Data(repeating: 0x20, count: plaintextLength - data.count)) }
        return data
    }

    /// `nonce` is for the vectors; a real result takes a fresh random one.
    public static func seal(_ result: PlayResult, forRequest id: String, nonce: Data? = nil)
        -> (address: String, sealed: String)? {
        let sealingNonce: AES.GCM.Nonce
        do { sealingNonce = try nonce.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce() } catch { return nil }
        guard let address = address(forRequest: id), let key = key(forRequest: id),
              let box = try? AES.GCM.seal(plaintext(result), using: key, nonce: sealingNonce,
                                          authenticating: aad(address)),
              let combined = box.combined else { return nil }
        return (address, LibraryWire.base64url(combined))
    }

    /// A result opened as a requester reads it (§2): nil when it does not open or is not a v1 result.
    public static func open(_ sealed: String, forRequest id: String) -> PlayResult? {
        guard let address = address(forRequest: id), let key = key(forRequest: id),
              let combined = LibraryWire.fromBase64url(sealed),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad(address)),
              let object = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              object["v"] as? Int == 1, let at = object["at"] as? Int64 ?? (object["at"] as? Int).map(Int64.init),
              let state = (object["state"] as? String).flatMap(PlayResultState.init(rawValue:)) else { return nil }
        let reason = (object["reason"] as? String).flatMap(PlayResultReason.init(rawValue:))
        return PlayResult(state: state, reason: state == .failed ? reason ?? .failed : nil, at: at)
    }
}

/// One request's results, sent in the order play-results-v1 §3 allows: `preparing` at most once and only before a
/// terminal state, `failed` at most once and never after `playing`, `playing` once and final (it may follow `failed`
/// when the request's own player recovers). Posting is best effort: a failed post never changes playback, and a
/// requester shows the highest state it holds whatever order they arrive in.
@MainActor
public final class PlayResultReporter {
    public typealias Post = @Sendable (_ address: String, _ sealed: String) async -> Void

    private let requestID: String
    private let post: Post
    private let now: () -> Date
    private var sentPreparing = false
    private var sentFailed = false
    private var sentPlaying = false

    public init(requestID: String, post: @escaping Post, now: @escaping () -> Date = Date.init) {
        self.requestID = requestID
        self.post = post
        self.now = now
    }

    /// The request was admitted (opened, fresh, not a replay, its policy passed) and goes to the play path.
    public func preparing() {
        guard !sentPreparing, !sentFailed, !sentPlaying else { return }
        sentPreparing = true
        send(PlayResult(state: .preparing, at: milliseconds))
    }

    /// The player made for this request reports media playing.
    public func playing() {
        guard !sentPlaying else { return }
        sentPlaying = true
        send(PlayResult(state: .playing, at: milliseconds))
    }

    public func failed(_ reason: PlayResultReason) {
        guard !sentFailed, !sentPlaying else { return }
        sentFailed = true
        send(PlayResult(state: .failed, reason: reason, at: milliseconds))
    }

    public var hasPlayed: Bool { sentPlaying }

    private var milliseconds: Int64 { Int64((now().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// Every result posted so far, in order: what `delivered()` waits for.
    private var posting: Task<Void, Never>?

    /// Posts go out one after another, so den-edge receives a request's results in the order they were sent.
    private func send(_ result: PlayResult) {
        guard let (address, sealed) = PlayResultCodec.seal(result, forRequest: requestID) else { return }
        let post = post
        let previous = posting
        posting = Task {
            await previous?.value
            await post(address, sealed)
        }
    }

    /// Returns once every result sent so far has been posted.
    public func delivered() async {
        await posting?.value
    }
}

/// The reporters of the requests a TV is handling, by request id, so the household queue, the assistant queue and the
/// player a request is routed to all speak through one state machine for it.
@MainActor
public final class PlayResults {
    static let capacity = 32

    private let post: PlayResultReporter.Post
    private let now: () -> Date
    private var reporters: [String: PlayResultReporter] = [:]
    private var order: [String] = []

    public init(post: @escaping PlayResultReporter.Post, now: @escaping () -> Date = Date.init) {
        self.post = post
        self.now = now
    }

    /// Nil for a request with no usable id (one a receiver that predates ids could not have been sent).
    public func reporter(for requestID: String?) -> PlayResultReporter? {
        guard let requestID, PlayResultCodec.address(forRequest: requestID) != nil else { return nil }
        if let existing = reporters[requestID] { return existing }
        let reporter = PlayResultReporter(requestID: requestID, post: post, now: now)
        reporters[requestID] = reporter
        order.append(requestID)
        if order.count > Self.capacity { reporters[order.removeFirst()] = nil }
        return reporter
    }
}
