// swiftlint:disable file_length
import Foundation

/// The neutral source capability Hearth publishes beside a source-presentation row. The identifiers are opaque;
/// clients only echo them to the same installed Hearth authority.
public struct HearthPlaybackSource: Sendable, Equatable, Hashable {
    public let baseURL: URL
    public let contentRef: String
    public let sourceOptionID: String

    public init?(baseURL: URL, contentRef: String?, sourceOptionID: String?) {
        guard AddonClient.acceptsAddonURL(baseURL), let contentRef, !contentRef.isEmpty,
              let sourceOptionID, !sourceOptionID.isEmpty else { return nil }
        self.baseURL = baseURL
        self.contentRef = contentRef
        self.sourceOptionID = sourceOptionID
    }
}

public enum HearthPlaybackProduct: String, Sendable {
    case appleTV = "apple-tv"
    case appleMobile = "apple-mobile"
}

/// The only source-selection strategies a native client sends. Automatic delegates ranking to Hearth; explicit
/// echoes the exact option chosen in a source list.
public enum HearthPlaybackStrategy: Sendable, Equatable {
    case automatic
    case explicit(sourceOptionID: String)

    fileprivate var wire: SelectionBody {
        switch self {
        case .automatic: SelectionBody(mode: "automatic", sourceOptionId: nil)
        case .explicit(let sourceOptionID): SelectionBody(mode: "explicit", sourceOptionId: sourceOptionID)
        }
    }
}

public enum HearthPlaybackAction: String, Sendable, Equatable, Hashable {
    case prepare, start, retry, renew, replace
    case selectTracks = "select_tracks"
    case close
}

public enum HearthPlaybackAvailability: String, Sendable, Equatable {
    case preparing, ready, unavailable, failed, closed
}

public enum HearthPlaybackFailureCode: String, Sendable, Equatable {
    case notFound = "not_found"
    case notAllowed = "not_allowed"
    case temporarilyUnavailable = "temporarily_unavailable"
    case expired
    case serviceUnavailable = "service_unavailable"
    case failed

    init(wire: String) { self = Self(rawValue: wire) ?? .failed }
}

public enum HearthPlaybackFailureScope: String, Sendable, Equatable {
    case source, session, service
}

public struct HearthPlaybackFailure: Sendable, Equatable {
    public let code: HearthPlaybackFailureCode
    public let scope: HearthPlaybackFailureScope?
    public let displayText: String
    public let retryAt: Date?

    init(code: String, scope: String, displayText: String, retryAt: Int64?) {
        self.code = HearthPlaybackFailureCode(wire: code)
        self.scope = HearthPlaybackFailureScope(rawValue: scope)
        self.displayText = displayText
        self.retryAt = retryAt.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }
}

public struct HearthPlaybackDelivery: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable { case lan, remote }
    public let kind: Kind
    public let url: URL
    public let expiresAt: Date
}

public struct HearthPlaybackTrack: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable { case audio, subtitle }
    public enum Delivery: Sendable, Equatable {
        case embedded
        case sidecar(url: URL, format: String, expiresAt: Date)
    }

    public var id: String { handle }
    public let handle: String
    public let kind: Kind
    public let label: String
    public let language: String
    public let delivery: Delivery?
}

public struct HearthPlaybackTrackChoice: Sendable, Equatable {
    public let requested: String
    public let active: String?
    public let fallback: Bool
}

public struct HearthPlaybackTracks: Sendable, Equatable {
    public let audio: [HearthPlaybackTrack]
    public let subtitles: [HearthPlaybackTrack]
    public let audioSelection: HearthPlaybackTrackChoice
    public let subtitleSelection: HearthPlaybackTrackChoice

    /// True when Hearth owns server-side track inventory (e.g. Remux or managed HLS); false for direct
    /// file deliveries where embedded container tracks and external `/subtitles` lookups run locally.
    public var hasServerTracks: Bool { !audio.isEmpty || !subtitles.isEmpty }
}

public struct HearthPlaybackRepresentation: Sendable, Equatable {
    public let allowedActions: Set<HearthPlaybackAction>
    public let availability: HearthPlaybackAvailability
    public let progressPercent: Int?
    public let progressText: String?
    public let failure: HearthPlaybackFailure?
    public let delivery: HearthPlaybackDelivery?
    public let externalAction: URL?
    public let healthNotices: [String]
    public let preparationHandle: String?
    public let jobID: String?
    public let sessionID: String?
    public let continuityID: String?
    public let receiptID: String?
    public let tracks: HearthPlaybackTracks?
}

public enum HearthPlaybackClientError: Error, Sendable, Equatable {
    case updateRequired(String)
    case refused(status: Int, code: String, retryAt: Date?)
    case malformedResponse
    case transport
}

/// One versioned playback-sessions-v1 transport. It never inspects provider display text or media URLs for control.
public struct HearthPlaybackClient: Sendable {
    public static let contractVersion = 1
    public static let clientBuild = 1534

    public struct Capabilities: Sendable, Equatable {
        public let minimumClientVersion: Int
        public let playbackSessions: Int
    }

    public enum Delivery: String, Sendable { case lan, remote }

    private let http: any HTTPClient
    public let baseURL: URL
    private let product: HearthPlaybackProduct
    private let clientVersion: Int
    private let interfaceLocale: String

    public init(http: any HTTPClient, baseURL: URL, product: HearthPlaybackProduct,
                clientVersion: Int = HearthPlaybackClient.clientBuild, interfaceLocale: String) {
        self.http = http
        self.baseURL = baseURL
        self.product = product
        self.clientVersion = clientVersion
        self.interfaceLocale = interfaceLocale
    }

    public func capabilities() async throws -> Capabilities {
        let wire: CapabilitiesDTO = try await send(path: "capabilities", method: "GET", body: Optional<Empty>.none)
        guard wire.v == 1, wire.playbackSessions == 1, wire.minimumClientVersion > 0 else {
            throw HearthPlaybackClientError.malformedResponse
        }
        guard wire.minimumClientVersion <= clientVersion else {
            throw HearthPlaybackClientError.updateRequired("Update Required")
        }
        return Capabilities(minimumClientVersion: wire.minimumClientVersion,
                            playbackSessions: wire.playbackSessions)
    }

    public func prepare(source: HearthPlaybackSource, strategy: HearthPlaybackStrategy? = nil,
                        languages: HearthPlaybackLanguages? = nil, startAt: TimeInterval? = nil,
                        requestID: String = Self.requestID()) async throws -> HearthPlaybackRepresentation {
        try await representation(
            path: "preparations", method: "POST",
            body: PrepareBody(v: 1, contentRef: source.contentRef, requestId: requestID,
                              selection: (strategy ?? .explicit(sourceOptionID: source.sourceOptionID)).wire,
                              audio: languages?.audio, subtitleLanguages: languages?.subtitleLanguages,
                              originalLanguage: languages?.originalLanguage,
                              startAt: normalizedHearthStartAt(startAt))
        )
    }

    public func start(source: HearthPlaybackSource, strategy: HearthPlaybackStrategy,
                      continuityID: String? = nil, delivery: Delivery,
                      languages: HearthPlaybackLanguages? = nil, startAt: TimeInterval? = nil,
                      requestID: String = Self.requestID()) async throws -> HearthPlaybackRepresentation {
        try await representation(
            path: "sessions", method: "POST",
            body: StartBody(v: 1, contentRef: source.contentRef, preparationHandle: nil,
                            selection: strategy.wire, continuityId: continuityID, delivery: delivery.rawValue,
                            requestId: requestID, audio: languages?.audio,
                            subtitleLanguages: languages?.subtitleLanguages,
                            originalLanguage: languages?.originalLanguage,
                            startAt: normalizedHearthStartAt(startAt))
        )
    }

    public func start(preparationHandle: String, continuityID: String? = nil, delivery: Delivery,
                      requestID: String = Self.requestID()) async throws -> HearthPlaybackRepresentation {
        try await representation(
            path: "sessions", method: "POST",
            body: StartBody(v: 1, contentRef: nil, preparationHandle: preparationHandle, selection: nil,
                            continuityId: continuityID, delivery: delivery.rawValue, requestId: requestID,
                            audio: nil, subtitleLanguages: nil, originalLanguage: nil, startAt: nil)
        )
    }

    public func retry(sessionID: String, requestID: String = Self.requestID()) async throws
        -> HearthPlaybackRepresentation {
        try await representation(path: "sessions/\(sessionID)/retry", method: "POST",
                                 body: RequestBody(v: 1, requestId: requestID))
    }

    public func retry(preparationHandle: String, requestID: String = Self.requestID()) async throws
        -> HearthPlaybackRepresentation {
        try await representation(path: "preparations/\(preparationHandle)/retry", method: "POST",
                                 body: RequestBody(v: 1, requestId: requestID))
    }

    public func renew(sessionID: String, startAt: TimeInterval? = nil,
                      requestID: String = Self.requestID()) async throws
        -> HearthPlaybackRepresentation {
        try await representation(path: "sessions/\(sessionID)/renew", method: "POST",
                                 body: RenewBody(v: 1, requestId: requestID,
                                                 startAt: normalizedHearthStartAt(startAt)))
    }

    public func replace(sessionID: String, sourceOptionID: String, delivery: Delivery,
                        languages: HearthPlaybackLanguages? = nil, startAt: TimeInterval? = nil,
                        requestID: String = Self.requestID()) async throws -> HearthPlaybackRepresentation {
        try await representation(
            path: "sessions/\(sessionID)/replace", method: "POST",
            body: ReplaceBody(v: 1, requestId: requestID,
                              selection: HearthPlaybackStrategy.explicit(sourceOptionID: sourceOptionID).wire,
                              delivery: delivery.rawValue, audio: languages?.audio,
                              subtitleLanguages: languages?.subtitleLanguages,
                              originalLanguage: languages?.originalLanguage,
                              startAt: normalizedHearthStartAt(startAt))
        )
    }

    public func selectTracks(sessionID: String, audio: String? = nil, subtitle: String? = nil,
                             startAt: TimeInterval? = nil,
                             requestID: String = Self.requestID()) async throws -> HearthPlaybackRepresentation {
        try await representation(path: "sessions/\(sessionID)/tracks", method: "PUT",
                                 body: TrackBody(v: 1, requestId: requestID, audio: audio, subtitle: subtitle,
                                                 startAt: normalizedHearthStartAt(startAt)))
    }

    public func close(sessionID: String, requestID: String = Self.requestID()) async throws {
        let value: ClosedDTO = try await send(path: "sessions/\(sessionID)/close", method: "POST",
                                              body: RequestBody(v: 1, requestId: requestID))
        guard value.v == 1, value.closed, value.sessionId == sessionID else {
            throw HearthPlaybackClientError.malformedResponse
        }
    }

    public func close(preparationHandle: String, requestID: String = Self.requestID()) async throws {
        let value: ClosedDTO = try await send(path: "preparations/\(preparationHandle)/close", method: "POST",
                                              body: RequestBody(v: 1, requestId: requestID))
        guard value.v == 1, value.closed, value.preparationHandle == preparationHandle else {
            throw HearthPlaybackClientError.malformedResponse
        }
    }

    private func representation<Body: Encodable>(path: String, method: String, body: Body) async throws
        -> HearthPlaybackRepresentation {
        // Resolve relative delivery and sidecar paths against the routed response URL (e.g. Hearth on LAN),
        // not the unrewritten public manifest baseURL that den-edge does not serve /remux/s/ on.
        let (wire, responseURL): (RepresentationDTO, URL?) = try await sendWithURL(
            path: path, method: method, body: body
        )
        return try wire.value(relativeTo: responseURL ?? baseURL)
    }

    func send<Response: Decodable, Body: Encodable>(path: String, method: String, body: Body?) async throws
        -> Response {
        try await sendWithURL(path: path, method: method, body: body).0
    }

    private func sendWithURL<Response: Decodable, Body: Encodable>(
        path: String, method: String, body: Body?
    ) async throws -> (Response, URL?) {
        let url = path.split(separator: "/").reduce(baseURL.appendingPathComponent("playback")) {
            $0.appendingPathComponent(String($1))
        }
        guard AddonClient.acceptsAddonURL(url), clientVersion > 0 else {
            throw HearthPlaybackClientError.malformedResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(Self.contractVersion), forHTTPHeaderField: "x-den-playback-sessions")
        request.setValue(product.rawValue, forHTTPHeaderField: "x-den-client")
        request.setValue(String(clientVersion), forHTTPHeaderField: "x-den-client-version")
        request.setValue(interfaceLocale, forHTTPHeaderField: "x-den-interface-locale")
        if method == "GET" { request.setValue("no-store", forHTTPHeaderField: "Cache-Control") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.boundedData(for: request, maxBytes: 256 * 1_024)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HearthPlaybackClientError.transport
        }
        if response.statusCode == 426, let refusal = try? JSONDecoder().decode(UpgradeDTO.self, from: data),
           refusal.v == 1, refusal.action == "update_required", !refusal.displayText.isEmpty {
            throw HearthPlaybackClientError.updateRequired(refusal.displayText)
        }
        guard (200...299).contains(response.statusCode) else {
            let refusal = try? JSONDecoder().decode(ErrorDTO.self, from: data)
            throw HearthPlaybackClientError.refused(
                status: response.statusCode, code: refusal?.error ?? "failed",
                retryAt: refusal?.retryAt.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
            )
        }
        do { return (try JSONDecoder().decode(Response.self, from: data), response.url) } catch {
            throw HearthPlaybackClientError.malformedResponse
        }
    }

    public static func requestID() -> String { "request-\(UUID().uuidString.lowercased())" }
}

/// Owns one logical Hearth session across URL renewal, source replacement and track changes.
public actor HearthPlaybackSessionController {
    public enum OpenResult: Sendable, Equatable {
        case delivery(HearthPlaybackDelivery)
        case external(URL)
        case pending(HearthPlaybackRepresentation)
        case failed(HearthPlaybackRepresentation)
    }

    private enum PendingOperation: Sendable {
        case start(source: HearthPlaybackSource, strategy: HearthPlaybackStrategy,
                   continuityID: String?, languages: HearthPlaybackLanguages?,
                   startAt: TimeInterval?, requestID: String)
        case replace(sessionID: String, sourceOptionID: String,
                     languages: HearthPlaybackLanguages?, startAt: TimeInterval?, requestID: String)
        case tracks(sessionID: String, audio: String?, subtitle: String?,
                    startAt: TimeInterval?, requestID: String)
        case retry(sessionID: String, requestID: String)
        case renew(sessionID: String, startAt: TimeInterval?, requestID: String)
    }

    private struct Active: Sendable {
        let client: HearthPlaybackClient
        var pending: PendingOperation
        var source: HearthPlaybackSource
        var representation: HearthPlaybackRepresentation
    }

    private let http: any HTTPClient
    private let product: HearthPlaybackProduct
    private let clientVersion: Int
    private let interfaceLocale: String
    private let delivery: HearthPlaybackClient.Delivery
    private let capabilityChecks: HearthCapabilityChecks
    private var active: Active?

    public init(http: any HTTPClient, product: HearthPlaybackProduct,
                clientVersion: Int = HearthPlaybackClient.clientBuild, interfaceLocale: String,
                delivery: HearthPlaybackClient.Delivery, capabilityChecks: HearthCapabilityChecks = .init()) {
        self.http = http
        self.product = product
        self.clientVersion = clientVersion
        self.interfaceLocale = interfaceLocale
        self.delivery = delivery
        self.capabilityChecks = capabilityChecks
    }

    public var representation: HearthPlaybackRepresentation? { active?.representation }

    public func open(_ source: HearthPlaybackSource, strategy: HearthPlaybackStrategy,
                     continuityID: String? = nil, languages: HearthPlaybackLanguages? = nil,
                     startAt: TimeInterval? = nil, renewing: Bool = false) async throws -> OpenResult {
        if var current = active, current.client.baseURL == source.baseURL,
           current.source.contentRef == source.contentRef,
           let sessionID = current.representation.sessionID {
            do {
                if renewing, current.representation.allowedActions.contains(.renew) {
                    let requestID = HearthPlaybackClient.requestID()
                    let next = try await current.client.renew(sessionID: sessionID, startAt: startAt,
                                                              requestID: requestID)
                    current.pending = .renew(sessionID: sessionID, startAt: startAt, requestID: requestID)
                    current.source = source
                    current.representation = next
                    active = current
                    return classify(next)
                }
                if current.source.sourceOptionID == source.sourceOptionID {
                    current.representation = try await replay(current)
                    active = current
                    return classify(current.representation)
                }
                if current.representation.allowedActions.contains(.replace) {
                    let requestID = HearthPlaybackClient.requestID()
                    let next = try await current.client.replace(
                        sessionID: sessionID, sourceOptionID: source.sourceOptionID,
                        delivery: delivery, languages: languages, startAt: startAt, requestID: requestID)
                    current.pending = .replace(sessionID: sessionID, sourceOptionID: source.sourceOptionID,
                                               languages: languages, startAt: startAt, requestID: requestID)
                    current.source = source
                    current.representation = next
                    active = current
                    return classify(next)
                }
            } catch let error where HearthTrackMatching.isExpiredSession(error) {
                active = nil
            }
        }
        // Awaited before the start: Remux counts an owner's live sessions against its share and the host's
        // session cap, so a start racing the close can find no room the close would have made.
        await close()
        let client = HearthPlaybackClient(http: http, baseURL: source.baseURL, product: product,
                                          clientVersion: clientVersion, interfaceLocale: interfaceLocale)
        try await capabilityChecks.check(client)
        let requestID = HearthPlaybackClient.requestID()
        let representation = try await client.start(source: source, strategy: strategy, continuityID: continuityID,
                                                    delivery: delivery, languages: languages, startAt: startAt,
                                                    requestID: requestID)
        active = Active(client: client, pending: .start(source: source, strategy: strategy, continuityID: continuityID,
                                                        languages: languages, startAt: startAt, requestID: requestID),
                        source: source, representation: representation)
        return classify(representation)
    }

    public func heartbeat() async -> HearthHeartbeatStatus? {
        guard let current = active, let sessionID = current.representation.sessionID else { return nil }
        return await current.client.heartbeat(sessionID: sessionID)
    }

    /// Replays the latest idempotent operation to read the current representation without creating more work.
    public func refresh() async throws -> OpenResult? {
        guard var current = active else { return nil }
        let next = try await replay(current)
        current.representation = next
        active = current
        return classify(next)
    }

    public func retry() async throws -> OpenResult? {
        guard var current = active, let sessionID = current.representation.sessionID,
              current.representation.allowedActions.contains(.retry) else { return nil }
        let requestID = HearthPlaybackClient.requestID()
        let next = try await current.client.retry(sessionID: sessionID, requestID: requestID)
        current.pending = .retry(sessionID: sessionID, requestID: requestID)
        current.representation = next
        active = current
        return classify(next)
    }

    public func select(audio: String? = nil, subtitle: String? = nil,
                       startAt: TimeInterval? = nil) async throws -> OpenResult? {
        guard var current = active, let sessionID = current.representation.sessionID,
              current.representation.allowedActions.contains(.selectTracks) else { return nil }
        let requestID = HearthPlaybackClient.requestID()
        let next = try await current.client.selectTracks(
            sessionID: sessionID, audio: audio, subtitle: subtitle, startAt: startAt, requestID: requestID
        )
        current.pending = .tracks(sessionID: sessionID, audio: audio, subtitle: subtitle,
                                  startAt: startAt, requestID: requestID)
        current.representation = next
        active = current
        return classify(next)
    }

    public func close() async {
        guard let current = active else { return }
        active = nil
        guard let sessionID = current.representation.sessionID else { return }
        try? await current.client.close(sessionID: sessionID)
    }

    private func replay(_ current: Active) async throws -> HearthPlaybackRepresentation {
        switch current.pending {
        case .start(let source, let strategy, let continuityID, let languages, let startAt, let requestID):
            return try await current.client.start(
                source: source, strategy: strategy, continuityID: continuityID,
                delivery: delivery, languages: languages, startAt: startAt, requestID: requestID
            )
        case .replace(let sessionID, let sourceOptionID, let languages, let startAt, let requestID):
            return try await current.client.replace(
                sessionID: sessionID, sourceOptionID: sourceOptionID,
                delivery: delivery, languages: languages, startAt: startAt, requestID: requestID
            )
        case .tracks(let sessionID, let audio, let subtitle, let startAt, let requestID):
            return try await current.client.selectTracks(
                sessionID: sessionID, audio: audio, subtitle: subtitle, startAt: startAt, requestID: requestID
            )
        case .retry(let sessionID, let requestID):
            return try await current.client.retry(sessionID: sessionID, requestID: requestID)
        case .renew(let sessionID, let startAt, let requestID):
            return try await current.client.renew(sessionID: sessionID, startAt: startAt, requestID: requestID)
        }
    }

    private func classify(_ representation: HearthPlaybackRepresentation) -> OpenResult {
        if let delivery = representation.delivery { return .delivery(delivery) }
        if let external = representation.externalAction { return .external(external) }
        if representation.failure != nil { return .failed(representation) }
        return .pending(representation)
    }
}

private struct Empty: Codable {}
