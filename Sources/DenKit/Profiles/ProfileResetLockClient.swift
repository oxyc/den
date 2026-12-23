import Foundation

/// Typed transport for the exclusive key-reset lock of den-spec profiles-v1 §9.1. It decides nothing: it sends one
/// request per call, as the library it names (that library's token and exact wire), and returns what den-edge
/// answered or the refusal, so the backend can resolve every lost response by lookup rather than by guessing.
struct ProfileResetLockClient: Sendable {
    typealias ClientError = ProfilesRuntime.ClientError

    /// A library addressed with its own credentials: wire 5 for the household, wire 4 for a profile library.
    struct Library: Sendable {
        let keys: LibraryWire.Keys
        let wire: Int
    }

    struct Fence: Codable, Equatable, Sendable {
        let generation: Int
        let base: Int
        let head: String
    }

    struct Member: Codable, Equatable, Sendable {
        let libraryId: String
        let successor: String
    }

    struct Recovers: Decodable, Equatable, Sendable {
        let attempt: String
        let phase: String
        let successor: String
        let members: [Member]
    }

    /// Every body den-edge returns for an attempt: the open body, a committed lookup, and the durable terminals
    /// (`aborted`, `recovered`, `completed`, `retired`). `state` says which fields are present.
    struct Answer: Decodable, Equatable, Sendable {
        let attempt: String
        let state: String
        let purpose: String?
        let role: String?
        let library: String?
        let wireMin: Int?
        let lock: String?
        let fence: Fence?
        let successor: String?
        let members: [Member]?
        let household: String?
        let recovers: Recovers?
        let recovery: String?
        let outcome: String?
    }

    private struct SourceBody: Decodable { let source: ProfilesRuntime.Source }
    private struct HouseholdAcquire: Encodable {
        let attempt: String
        let purpose = "key-reset"
        let role = "household"
        let expectedSource: ProfilesRuntime.Source
        let successor: String
        let members: [Member]
    }
    private struct ProfileAcquire: Encodable {
        let attempt: String
        let purpose = "key-reset"
        let role = "profile"
        let expectedSource: ProfilesRuntime.Source
        let successor: String
        let household: String
    }
    private struct RecoveryOpen: Encodable {
        let attempt: String
        let purpose = "key-reset-recovery"
        let role = "household"
        let expectedSource: ProfilesRuntime.Source
    }
    private struct SuccessorBody: Encodable { let successor: String }
    private struct ErrorBody: Decodable { let error: String?; let min: Int? }

    static let attemptHeader = "x-den-exclusive-attempt"
    static let successorHeader = "x-den-successor"
    static let successorTokenHeader = "x-den-successor-token"
    static let generationHeader = "x-den-generation"

    private let http: any HTTPClient
    private let baseURL: URL

    init(http: any HTTPClient, baseURL: URL) {
        self.http = http
        self.baseURL = baseURL
    }

    func source(_ library: Library) async throws -> ProfilesRuntime.Source {
        let body: SourceBody = try await send(library, "exclusive-operation/source", method: "GET")
        try body.source.validate()
        return body.source
    }

    func acquireHousehold(_ library: Library, attempt: String, expectedSource: ProfilesRuntime.Source,
                          successor: String, members: [Member]) async throws -> Answer {
        try await send(library, "exclusive-operation", method: "POST",
                       body: HouseholdAcquire(attempt: attempt, expectedSource: expectedSource,
                                              successor: successor, members: members))
    }

    func acquireProfile(_ library: Library, attempt: String, expectedSource: ProfilesRuntime.Source,
                        successor: String, household: String) async throws -> Answer {
        try await send(library, "exclusive-operation", method: "POST",
                       body: ProfileAcquire(attempt: attempt, expectedSource: expectedSource,
                                            successor: successor, household: household))
    }

    /// The recovery takeover; `successorToken` is the successor household library's token when the caller can prove
    /// possession of the successor key.
    func recover(_ library: Library, attempt: String, expectedSource: ProfilesRuntime.Source,
                 successorToken: String?) async throws -> Answer {
        try await send(library, "exclusive-operation", method: "POST",
                       body: RecoveryOpen(attempt: attempt, expectedSource: expectedSource),
                       headers: successorToken.map { [Self.successorTokenHeader: $0] } ?? [:])
    }

    /// The stored answer for `attempt`, or nil for an attempt den-edge does not know (404).
    func lookup(_ library: Library, attempt: String) async throws -> Answer? {
        do {
            return try await send(library, "exclusive-operation/\(attempt)", method: "GET")
        } catch ClientError.refused(let status, _) where status == 404 {
            return nil
        }
    }

    func commitSuccessor(_ library: Library, attempt: String, successor: String) async throws -> Answer {
        try await send(library, "exclusive-operation/\(attempt)/successor", method: "POST",
                       body: SuccessorBody(successor: successor))
    }

    /// Abort the whole reset (household only, before the successor commit).
    func abort(_ library: Library, attempt: String) async throws -> Answer {
        try await send(library, "exclusive-operation/\(attempt)", method: "DELETE")
    }

    /// Retire a locked library and release its lock in one commit. `generation` is the library's store generation:
    /// a missing or different one is `409 generation_changed`.
    func retire(_ library: Library, attempt: String, successor: String, generation: String) async throws {
        struct Deleted: Decodable { let deleted: Bool }
        let answer: Deleted = try await send(library, nil, method: "DELETE", headers: [
            Self.attemptHeader: attempt, Self.successorHeader: successor, Self.generationHeader: generation,
        ])
        guard answer.deleted else { throw ClientError.invalidResponse }
    }

    private func send<Response: Decodable>(_ library: Library, _ path: String?, method: String,
                                           headers: [String: String] = [:]) async throws -> Response {
        try await send(library, path, method: method, body: Optional<SuccessorBody>.none, headers: headers)
    }

    private func send<Response: Decodable, Body: Encodable>(_ library: Library, _ path: String?, method: String,
                                                            body: Body?, headers: [String: String] = [:])
        async throws -> Response {
        guard baseURL.scheme == "https" || Self.isLocal(baseURL) else {
            throw ClientError.invalidRequest("insecure edge URL")
        }
        let suffix = path.map { "/\($0)" } ?? ""
        guard let url = URL(string: baseURL.appending(path: "lib/\(library.keys.id)").absoluteString + suffix) else {
            throw ClientError.invalidRequest("bad URL")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = method
        request.setValue(library.keys.token, forHTTPHeaderField: LibraryLogClient.tokenHeader)
        request.setValue(String(library.wire), forHTTPHeaderField: LibraryLogClient.wireHeader)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        do {
            let (data, response) = try await http.data(for: request)
            guard response.statusCode != 426 else {
                let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
                throw LibraryLogClient.LogError.upgradeRequired(
                    minimum: body?.min
                        ?? response.value(forHTTPHeaderField: LibraryLogClient.wireMinimumHeader).flatMap(Int.init)
                )
            }
            guard response.statusCode == 200 else {
                throw ClientError.refused(status: response.statusCode,
                                          code: (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error)
            }
            guard let answer = try? JSONDecoder().decode(Response.self, from: data) else {
                throw ClientError.invalidResponse
            }
            return answer
        } catch let error as ClientError {
            throw error
        } catch let error as LibraryLogClient.LogError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClientError.unreachable(String(describing: error))
        }
    }

    private static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}
