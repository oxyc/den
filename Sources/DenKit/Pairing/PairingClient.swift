import Foundation

/// Talks to den-edge's `/pair` relay (den-spec `wire/pairing-v1.md` §2) — the host opens a session, and the two
/// sides trade CPace's four messages through write-once slots — and runs this TV's side of a pairing: `host` when it
/// shows the code, `join` when it types another device's.
public struct PairingClient: Sendable {
    public enum Slot: String, Sendable { case a, b, c, d }
    public enum SlotRead: Sendable, Equatable { case pending, message(Data), gone }
    public enum PairingClientError: Error, Equatable { case server(Int), badResponse }

    /// How a hosted pairing ended.
    public enum Outcome: Sendable, Equatable {
        /// The joiner is in: file it under `credential`, its den-edge credential, as `device`, keeping `linkKey`
        /// to open its sealed inbox messages.
        case linked(credential: String, device: String, linkKey: Data)
        /// Nobody joined before the session ended.
        case expired
        /// A check failed — a mistyped code, or a stranger's guess. The code is spent.
        case failed
        /// This TV's user said no.
        case declined
    }

    /// How joining another device's library ended.
    public enum JoinOutcome: Sendable, Equatable {
        /// In: the host's handover, carrying its library key.
        case joined(Pairing.Handover)
        /// Not a whole code.
        case mistyped
        /// No session has that code, or it ended.
        case expired
        /// Another device opened the session first.
        case claimed
        /// Too many tries from this address.
        case throttled
        /// A check failed, or the host's user said no. The code is spent.
        case failed
    }

    /// What a host makes for one pairing: random, unless a test pins it.
    public struct Secrets: Sendable {
        let sid: Data
        let secret: String
        let scalar: Data
        let linkKey: Data

        public static func random() -> Secrets {
            Secrets(sid: Pairing.randomBytes(16), secret: Pairing.newSecret(), scalar: Pairing.sampleScalar(),
                    linkKey: Pairing.randomBytes(32))
        }
    }

    /// A session's whole life on den-edge: past it, a slot never fills.
    static let sessionLength: Duration = .seconds(600)

    private let http: any HTTPClient
    private let baseURL: URL
    private let pollInterval: Duration

    public init(http: any HTTPClient, baseURL: URL, pollInterval: Duration = .seconds(1)) {
        self.http = http
        self.baseURL = baseURL
        self.pollInterval = pollInterval
    }

    /// Host one pairing: open a session and show its code, answer the joiner, check its confirmation, ask
    /// `approve` with the joiner's authenticated label, and only on yes hand over `libraryKey` and a new link key.
    /// Anything short of that ends the session on den-edge, so the code is spent on both screens.
    public func host(label: String, deviceID: String? = nil, libraryKey: Data, secrets: Secrets = .random(),
                     showCode: @Sendable (Pairing.Code) async -> Void,
                     approve: @Sendable (String) async -> Bool) async throws -> Outcome {
        guard deviceID.map(Pairing.isStampDeviceID) ?? true else { throw PairingClientError.badResponse }
        let label = Pairing.cleanLabel(label).isEmpty ? "Apple TV" : Pairing.cleanLabel(label)
        let sid = secrets.sid
        let nameplate = try await create(sid: sid)
        await showCode(Pairing.Code(nameplate: nameplate, secret: secrets.secret))
        guard let a = try await waitFor(.a, sid: sid) else { return .expired }
        guard let host = Pairing.Host(secret: secrets.secret, sid: sid, label: label, a: a, scalar: secrets.scalar),
              try await write(sid: sid, slot: .b, message: host.message),
              let c = try await waitFor(.c, sid: sid), host.confirm(c)
        else { return await ending(sid, .failed) }
        guard await approve(host.joiner) else { return await ending(sid, .declined) }
        let sealed = try host.seal(Pairing.Handover(host: label, hostDeviceId: deviceID,
                                                    linkKey: secrets.linkKey, libraryKey: libraryKey))
        guard try await write(sid: sid, slot: .d, message: sealed) else { return await ending(sid, .failed) }
        return .linked(credential: Pairing.linkCredential(secrets.linkKey), device: host.joiner, linkKey: secrets.linkKey)
    }

    /// Join the library of the device showing `code`: open its session, run CPace through the relay, and wait for
    /// the host's user to allow this device. A failed check and a declined prompt both end as `failed`, with the
    /// session deleted, so the host shows a new code.
    public func join(code: String, label: String) async throws -> JoinOutcome {
        guard let code = Pairing.parseCode(code) else { return .mistyped }
        let sid: Data
        switch try await open(nameplate: code.nameplate) {
        case .sid(let opened): sid = opened
        case .refused(let outcome): return outcome
        }
        let label = Pairing.cleanLabel(label).isEmpty ? "Apple TV" : Pairing.cleanLabel(label)
        let joiner = Pairing.Joiner(secret: code.secret, sid: sid, label: label)
        guard try await write(sid: sid, slot: .a, message: joiner.message),
              let b = try await waitFor(.b, sid: sid), let joined = joiner.finish(b),
              try await write(sid: sid, slot: .c, message: joined.message),
              let d = try await waitFor(.d, sid: sid), let handover = joined.open(d)
        else { return await ending(sid, JoinOutcome.failed) }
        return .joined(handover)
    }

    private enum Opened { case sid(Data), refused(JoinOutcome) }

    /// POST /pair/open → the session's `sid`, which den-edge trades for its nameplate once.
    private func open(nameplate: String) async throws -> Opened {
        var request = URLRequest(url: baseURL.appending(path: "pair/open"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(["nameplate": nameplate])
        let (data, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200:
            struct Wire: Decodable { let sid: String }
            guard let text = try? JSONDecoder().decode(Wire.self, from: data).sid,
                  let sid = LibraryWire.fromHex(text), sid.count == 16 else { throw PairingClientError.badResponse }
            return .sid(sid)
        case 409: return .refused(.claimed)
        case 410: return .refused(.expired)
        case 429: return .refused(.throttled)
        default: throw PairingClientError.server(response.statusCode)
        }
    }

    /// POST /pair/new → the nameplate den-edge gave the session, shown before the secret.
    public func create(sid: Data) async throws -> String {
        var request = URLRequest(url: baseURL.appending(path: "pair/new"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(["sid": LibraryWire.hex(sid)])
        let (data, response) = try await http.data(for: request)
        guard response.statusCode == 200 else { throw PairingClientError.server(response.statusCode) }
        struct Wire: Decodable { let nameplate: String }
        guard let nameplate = try? JSONDecoder().decode(Wire.self, from: data).nameplate, nameplate.count == 4 else {
            throw PairingClientError.badResponse
        }
        return nameplate
    }

    public func read(sid: Data, slot: Slot) async throws -> SlotRead {
        var request = URLRequest(url: slotURL(sid, slot))
        request.cachePolicy = .reloadIgnoringLocalCacheData   // a cached 202 would wait forever
        let (data, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200:
            struct Wire: Decodable { let m: String }
            guard let text = try? JSONDecoder().decode(Wire.self, from: data).m,
                  let message = LibraryWire.fromBase64url(text) else { throw PairingClientError.badResponse }
            return .message(message)
        case 202: return .pending
        case 410: return .gone
        default: throw PairingClientError.server(response.statusCode)
        }
    }

    /// PUT a message into its slot; false when the session is gone or the slot already holds one.
    public func write(sid: Data, slot: Slot, message: Data) async throws -> Bool {
        var request = URLRequest(url: slotURL(sid, slot))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(["m": LibraryWire.base64url(message)])
        let (_, response) = try await http.data(for: request)
        switch response.statusCode {
        case 200: return true
        case 409, 410: return false
        default: throw PairingClientError.server(response.statusCode)
        }
    }

    /// DELETE the session: a pairing that failed or was declined ends on both sides. Best effort — den-edge ends
    /// it anyway ten minutes after it began.
    public func end(sid: Data) async {
        var request = URLRequest(url: baseURL.appending(path: "pair/\(LibraryWire.hex(sid))"))
        request.httpMethod = "DELETE"
        do {
            _ = try await http.data(for: request)
        } catch {
            DenLog.shared.error(.pairing, "pairing: couldn't end the session on den-edge: \(DenLog.errorClass(error))")
        }
    }

    private func slotURL(_ sid: Data, _ slot: Slot) -> URL {
        baseURL.appending(path: "pair/\(LibraryWire.hex(sid))/\(slot.rawValue)")
    }

    /// A slot's message once it is written; nil when the session ends first.
    private func waitFor(_ slot: Slot, sid: Data) async throws -> Data? {
        let deadline = ContinuousClock.now + Self.sessionLength
        while ContinuousClock.now < deadline {
            switch try await read(sid: sid, slot: slot) {
            case .message(let message): return message
            case .gone: return nil
            case .pending: try await Task.sleep(for: pollInterval)
            }
        }
        return nil
    }

    private func ending<T>(_ sid: Data, _ outcome: T) async -> T {
        await end(sid: sid)
        return outcome
    }
}
