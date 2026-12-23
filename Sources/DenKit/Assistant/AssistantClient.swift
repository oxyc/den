import Foundation

/// A sealed request waiting in the library's queue at den-edge (den-spec wire/assistant-v1.md §9). `seq` orders the
/// queue and is what an acknowledgement names.
public struct AssistantMessage: Decodable, Sendable, Equatable {
    public let seq: Int
    public let sealed: String

    public init(seq: Int, sealed: String) {
        self.seq = seq
        self.sealed = sealed
    }
}

/// A TV's own lane of the TV queue (den-spec assistant-v1 §16 *TV lanes*): its id, derived from its household play key,
/// and the name it gives it, which den-mcp asks for a play by.
public struct AssistantLane: Sendable, Equatable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// den-edge's `/assistant/drain` and `/assistant/ack`: the queue an assistant's writes wait in until a device opens
/// them. Both prove membership with the library's `<id>:<member>` (the `x-den-library-member` header), the way every
/// other library call outside the log does.
public struct AssistantClient: Sendable {
    public enum Drained: Equatable, Sendable {
        case messages([AssistantMessage])
        /// This den-edge has no assistant queue (it answers 404 or 405): nothing is asked of it for a while.
        case unsupported
        /// The endpoint exists, but this household has no usable membership authority for it.
        case unavailable
        /// Throttled, unreachable or unreadable; logged. `retryAfter` is the wait a 429 named.
        case failed(retryAfter: TimeInterval?)
    }

    static let memberHeader = "x-den-library-member"
    /// The wait after a 429 that names none.
    static let defaultRetryAfter: TimeInterval = 60

    private let http: any HTTPClient
    private let baseURL: URL
    private let keys: LibraryWire.Keys

    public init(http: any HTTPClient, baseURL: URL, keys: LibraryWire.Keys) {
        self.http = http
        self.baseURL = baseURL
        self.keys = keys
    }

    /// `?queue=tv`, and `&tv=<lane>` for a TV's own lane.
    private static func queueItems(_ queue: AssistantQueue, lane: AssistantLane?) -> [URLQueryItem] {
        guard queue == .tv else { return [] }
        let tv = lane.map { [URLQueryItem(name: "tv", value: $0.id)] } ?? []
        return [URLQueryItem(name: "queue", value: queue.rawValue)] + tv
    }

    private static func drainURL(_ base: URL, queue: AssistantQueue, lane: AssistantLane?, wait: Int?) -> URL {
        var url = base.appending(path: "assistant/drain")
        var items = queueItems(queue, lane: lane)
        if let wait { items.append(URLQueryItem(name: "wait", value: String(wait))) }
        if !items.isEmpty { url.append(queryItems: items) }
        return url
    }

    /// Every waiting message, oldest first, none removed. With `wait` den-edge may hold an empty drain that many
    /// seconds until a message arrives (§9); an early empty answer is possible, so the caller paces its polls.
    /// `queue` is the library's (the default) or the TV's (§16): `?queue=tv`, drained only by a TV in the foreground.
    /// `lane` is this TV's own lane of it, named in the drain's body so den-mcp can ask for this TV by name.
    public func drain(queue: AssistantQueue = .library, lane: AssistantLane? = nil, wait: Int? = nil) async -> Drained {
        var request = URLRequest(url: Self.drainURL(baseURL, queue: queue, lane: lane, wait: wait))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        if queue == .tv, let lane {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            // `results: 1` says this lane reports what became of each play (den-spec play-results-v1 §6).
            struct Body: Encodable { let name: String; let results = 1 }
            request.httpBody = try? JSONEncoder().encode(Body(name: lane.name))
        }
        if let wait {
            request.timeoutInterval = TimeInterval(wait + 10)
            request.allowHeldAnswer(timeout: request.timeoutInterval)
        }
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.denedge, "assistant: drain failed: \(DenLog.errorClass(error))")
            }
            return .failed(retryAfter: nil)
        }
        switch response.statusCode {
        case 200:
            struct Wire: Decodable { let messages: [AssistantMessage] }
            do {
                return .messages(try JSONDecoder().decode(Wire.self, from: data).messages)
            } catch {
                DenLog.shared.error(.denedge, "assistant: drain answer unreadable: \(DenLog.errorClass(error))")
                return .failed(retryAfter: nil)
            }
        case 404, 405:
            return .unsupported
        case 429:
            let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).map { max($0, 1) }
                ?? Self.defaultRetryAfter
            DenLog.shared.notice(.denedge, "assistant: drain throttled — waiting \(Int(wait))s")
            return .failed(retryAfter: wait)
        default:
            DenLog.shared.error(.denedge, "assistant: drain answered \(response.statusCode)")
            return .failed(retryAfter: nil)
        }
    }

    /// How den-edge answered a projection write (den-spec assistant-v1 §15).
    public enum Published: Equatable, Sendable {
        case stored
        /// No session with the read scope names the grant: nothing is stored for it until the connection is made.
        case unknownGrant
        /// This den-edge has no projection endpoint (it answers 404 or 405 without naming a grant).
        case unsupported
        /// Throttled, refused or unreachable; logged. `retryAfter` is the wait a 429 named.
        case failed(retryAfter: TimeInterval?)
    }

    /// `PUT /assistant/projection/{grant}`: the whole sealed set, replacing the grant's projection atomically.
    public func publishProjection(grant: String, set: String, parts: [String]) async -> Published {
        struct Body: Encodable { let set: String; let parts: [String] }
        var request = URLRequest(url: baseURL.appending(path: "assistant/projection/\(grant)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try? JSONEncoder().encode(Body(set: set, parts: parts))
        request.timeoutInterval = 60   // up to 17 MiB
        return await send(request, what: "projection publish")
    }

    /// `DELETE /assistant/projection/{grant}`: drop a grant's projection. Also succeeds when there was none.
    public func deleteProjection(grant: String) async -> Published {
        var request = URLRequest(url: baseURL.appending(path: "assistant/projection/\(grant)"))
        request.httpMethod = "DELETE"
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        return await send(request, what: "projection delete")
    }

    private func send(_ request: URLRequest, what: String) async -> Published {
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.denedge, "assistant: \(what) failed: \(DenLog.errorClass(error))")
            }
            return .failed(retryAfter: nil)
        }
        switch response.statusCode {
        case 200, 204:
            return .stored
        case 404, 405:
            struct Refusal: Decodable { let error: String? }
            if (try? JSONDecoder().decode(Refusal.self, from: data))?.error == "unknown_grant" { return .unknownGrant }
            return .unsupported
        case 429:
            let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).map { max($0, 1) }
                ?? Self.defaultRetryAfter
            DenLog.shared.notice(.denedge, "assistant: \(what) throttled — waiting \(Int(wait))s")
            return .failed(retryAfter: wait)
        default:
            DenLog.shared.error(.denedge, "assistant: \(what) answered \(response.statusCode)")
            return .failed(retryAfter: nil)
        }
    }

    /// Remove every message with `seq ≤ upTo`, from the queue (and lane) they were drained from. Idempotent. True when
    /// den-edge confirmed.
    @discardableResult
    public func acknowledge(upTo seq: Int, queue: AssistantQueue = .library, lane: AssistantLane? = nil) async -> Bool {
        var url = baseURL.appending(path: "assistant/ack")
        let items = Self.queueItems(queue, lane: lane)
        if !items.isEmpty { url.append(queryItems: items) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try? JSONEncoder().encode(["upTo": seq])
        do {
            let (_, response) = try await http.data(for: request)
            guard response.statusCode == 200 else {
                DenLog.shared.error(.denedge, "assistant: ack answered \(response.statusCode) — the queue is delivered again")
                return false
            }
            return true
        } catch {
            DenLog.shared.error(.denedge, "assistant: ack failed — the queue is delivered again: \(DenLog.errorClass(error))")
            return false
        }
    }

    /// `POST /play/result`: one sealed result of a Play on TV request (den-spec play-results-v1 §5). Best effort: a
    /// refusal or a failure is logged and the result is dropped, and never changes playback.
    public func postPlayResult(address: String, sealed: String) async {
        struct Body: Encodable { let address: String; let sealed: String }
        var request = URLRequest(url: baseURL.appending(path: "play/result"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try? JSONEncoder().encode(Body(address: address, sealed: sealed))
        do {
            let (_, response) = try await http.data(for: request)
            if response.statusCode != 204 {
                DenLog.shared.info(.denedge, "play result: den-edge answered \(response.statusCode)")
            }
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.info(.denedge, "play result: post failed: \(DenLog.errorClass(error))")
            }
        }
    }

    /// Opaque managed-playback completion receipts use the household membership proof but no assistant grant.
    public func drainPlaybackReceipts(wait: Int? = nil) async -> Drained {
        var url = baseURL.appending(path: "playback/receipts/drain")
        if let wait { url.append(queryItems: [URLQueryItem(name: "wait", value: String(wait))]) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        if let wait {
            request.timeoutInterval = TimeInterval(wait + 10)
            request.allowHeldAnswer(timeout: request.timeoutInterval)
        }
        do {
            let (data, response) = try await http.data(for: request)
            switch response.statusCode {
            case 200:
                struct Wire: Decodable { let messages: [AssistantMessage] }
                return .messages(try JSONDecoder().decode(Wire.self, from: data).messages)
            case 404, 405:
                return .unsupported
            case 401, 403:
                DenLog.shared.error(.denedge, "playback receipts: drain unavailable (\(response.statusCode))")
                return .unavailable
            case 429:
                let delay = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    ?? Self.defaultRetryAfter
                return .failed(retryAfter: max(delay, 1))
            default:
                DenLog.shared.error(.denedge, "playback receipts: drain answered \(response.statusCode)")
                return .failed(retryAfter: nil)
            }
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.denedge, "playback receipts: drain failed: \(DenLog.errorClass(error))")
            }
            return .failed(retryAfter: nil)
        }
    }

    @discardableResult
    public func acknowledgePlaybackReceipts(upTo seq: Int) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "playback/receipts/ack"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try? JSONEncoder().encode(["upTo": seq])
        do {
            let (_, response) = try await http.data(for: request)
            guard response.statusCode == 200 else {
                DenLog.shared.error(.denedge, "playback receipts: ack answered \(response.statusCode)")
                return false
            }
            return true
        } catch {
            DenLog.shared.error(.denedge, "playback receipts: ack failed: \(DenLog.errorClass(error))")
            return false
        }
    }

    func publishDropbox(publicKey: String) async -> Bool {
        struct Body: Encodable { let pk: String }
        var request = URLRequest(url: baseURL.appending(path: "assistant/dropbox"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try? JSONEncoder().encode(Body(pk: publicKey))
        do {
            let (_, response) = try await http.data(for: request)
            if response.statusCode == 204 { return true }
            DenLog.shared.error(.denedge, "playback receipts: drop-box publish answered \(response.statusCode)")
        } catch {
            DenLog.shared.error(.denedge, "playback receipts: drop-box publish failed: \(DenLog.errorClass(error))")
        }
        return false
    }
}
