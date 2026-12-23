import Foundation

/// Talks to den-edge's library record log (`/lib/{id}/…`, den-spec wire/library-v2.md §2): an ordered mailbox of
/// sealed rows with compare-and-set per row. The rows are sealed before they get here, so this client and
/// den-edge only ever handle ciphertext; the write token travels in a header.
public struct LibraryLogClient: Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public let k: String
        public let seq: Int
        public let v: String
    }

    public struct Changes: Decodable, Sendable {
        public let entries: [Entry]
        public let head: Int
        public let more: Bool
        /// den-edge's store (den-spec library-v2 §2): a different one means what this device read is from another.
        public var generation: String?
        public var wireMinimum: Int?
        /// No library under this id: nobody has written it, or the store lost it.
        public var missing = false

        enum CodingKeys: String, CodingKey { case entries, head, more, generation }
    }

    /// Write `v` under `k` if the row's sequence is still `base` (0 for a new row).
    public struct Write: Encodable, Sendable {
        public let k: String
        public let base: Int
        public let v: String
    }

    public struct Batch: Decodable, Sendable {
        public struct Applied: Decodable, Sendable { public let k: String; public let seq: Int }
        /// The row as it stands, for a write whose `base` was stale. `v` is nil when there is no row — or when the
        /// response ran past den-edge's 2 MiB of conflict values (`omitted`, library-v4 §13), and the row is read
        /// from `/changes` instead.
        public struct Conflict: Decodable, Sendable {
            public let k: String
            public let seq: Int
            public let v: String?
            public var omitted: Bool?
        }
        public let head: Int
        public let applied: [Applied]
        public let conflicts: [Conflict]
        public var generation: String?
        public var wireMinimum: Int?
    }

    public struct Rewrite: Decodable, Sendable {
        public let rewrite: String
        public let base: Int
    }

    public struct Commit: Decodable, Sendable {
        public var generation: String?
        public var wireMinimum: Int?
    }

    public enum LogError: Error, Equatable {
        case unreachable(String)
        /// HTTP 426 is itself the compatibility fact. Proxies may remove both redundant minimum sources.
        case upgradeRequired(minimum: Int?)
        case rewriteInProgress(retryAfter: TimeInterval?)
        /// An exclusive first-profile setup owns the household mutation lock. Reads remain available; callers pause
        /// writes until the matching setup resumes or an Owner-authorized restore releases it.
        case profileSetupInProgress
        case generationChanged(String?)
        /// `410 library_moved`: the library was deleted, its id retired — a key reset moved it. `successor` is the id
        /// of the library it moved to, when the reset named one.
        case libraryMoved(successor: String?)
        /// `409 head_changed`: a key reset's `DELETE` came after a write it didn't copy.
        case headChanged
        /// `403 new_libraries_closed`: den-edge holds no log for this library and will not start one for this device
        /// (`NEW_LIBRARIES=members`: only a write carrying another library's member proof on that store may).
        case newLibrariesClosed
        case refused(status: Int, reason: String)
    }

    static let tokenHeader = "x-den-library-token"
    /// On a write that starts a library, `<id>:<member>` of another library this device holds on the same den-edge:
    /// with `NEW_LIBRARIES=members`, den-edge starts no library without it.
    static let memberHeader = "x-den-library-member"
    static let wireHeader = "x-den-wire"
    static let generationHeader = "x-den-generation"
    static let wireMinimumHeader = "x-den-wire-min"
    public static let wireVersion = 4
    /// den-edge's cap on writes per batch.
    public static let maxWrites = 200
    /// den-edge's body cap on `/batch` and `/rewrite/:rid/rows` (library-v4 §13), applied independently of the
    /// row-count cap. A v4 document can be 256 KiB sealed, so a request splits by bytes, not only by count.
    static let maxRewriteBodyBytes = 2 * 1024 * 1024

    /// `writes` split into requests den-edge accepts: at most `maxWrites` each, and each body within
    /// `maxRewriteBodyBytes`. One write that cannot fit even alone is refused.
    static func rewriteBatches(_ writes: [Write]) throws -> [[Write]] {
        let encoder = JSONEncoder()
        let envelopeBytes = #"{"writes":[]}"#.utf8.count
        var batches: [[Write]] = []
        var batch: [Write] = []
        var bytes = envelopeBytes
        for write in writes {
            let writeBytes = try encoder.encode(write).count
            guard envelopeBytes + writeBytes <= maxRewriteBodyBytes else {
                throw LogError.refused(status: 413, reason: "rewrite_row_too_large")
            }
            let added = writeBytes + (batch.isEmpty ? 0 : 1)
            if batch.count == maxWrites || bytes + added > maxRewriteBodyBytes {
                batches.append(batch)
                batch = []
                bytes = envelopeBytes
            }
            batch.append(write)
            bytes += writeBytes + (batch.count == 1 ? 0 : 1)
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }

    private let http: any HTTPClient
    private let baseURL: URL
    private let keys: LibraryWire.Keys
    private let member: LibraryWire.Keys?
    let wireVersion: Int

    /// `member` is a library this device already holds there, when `keys`' library is new: a TV moving its library
    /// to a new key names the old one.
    public init(http: any HTTPClient, baseURL: URL, keys: LibraryWire.Keys, member: LibraryWire.Keys? = nil,
                wireVersion: Int = Self.wireVersion) {
        self.http = http
        self.baseURL = baseURL
        self.keys = keys
        self.member = member
        self.wireVersion = wireVersion
    }

    /// The rows written after `since`, oldest first. A library nobody has written yet has none. With `wait`, den-edge
    /// may hold the request that many seconds until a write lands when there is nothing after `since` (library-v2 §2).
    public func changes(since: Int, limit: Int = 500, generation: String = "0", wait: Int? = nil) async throws -> Changes {
        var components = URLComponents(url: baseURL.appending(path: "lib/\(keys.id)/changes"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "since", value: String(since)), URLQueryItem(name: "limit", value: String(limit))]
            + (wait.map { [URLQueryItem(name: "wait", value: String($0))] } ?? [])
        guard let url = components?.url else { throw LogError.unreachable("bad URL") }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let wait {
            request.timeoutInterval = TimeInterval(wait + 10)
            request.allowHeldAnswer(timeout: request.timeoutInterval)
        }
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        let (data, response) = try await send(request)
        if response.statusCode == 404 {
            // Nobody has written the library — or the store lost it, which its generation says.
            struct Missing: Decodable { let generation: String? }
            let bodyGeneration = (try? JSONDecoder().decode(Missing.self, from: data))?.generation
            let generation = try coherentGeneration(bodyGeneration, response)
            return Changes(entries: [], head: since, more: false,
                           generation: generation,
                           wireMinimum: response.value(forHTTPHeaderField: Self.wireMinimumHeader).flatMap(Int.init),
                           missing: true)
        }
        var changes = try decode(Changes.self, data, response)
        changes.generation = try coherentGeneration(changes.generation, response)
        changes.wireMinimum = response.value(forHTTPHeaderField: Self.wireMinimumHeader).flatMap(Int.init)
        return changes
    }

    /// The generation in a `/changes` body and its public header are two carriers of one authority fact. Keep
    /// compatibility with a peer that supplies only one, but never erase a contradiction by preferring either.
    private func coherentGeneration(_ body: String?, _ response: HTTPURLResponse) throws -> String? {
        let header = response.value(forHTTPHeaderField: Self.generationHeader)
        if let body, let header, body != header {
            throw LogError.unreachable("inconsistent library generation evidence")
        }
        return header ?? body
    }

    /// `wireMinimum` is the minimum a library this batch starts is created at (library-v4 §12); den-edge ignores it
    /// for a library that already holds rows.
    public func batch(_ writes: [Write], generation: String = "0", wireMinimum: Int? = nil) async throws -> Batch {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/batch"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        if let wireMinimum { request.setValue(String(wireMinimum), forHTTPHeaderField: Self.wireMinimumHeader) }
        if let member { request.setValue("\(member.id):\(member.member)", forHTTPHeaderField: Self.memberHeader) }
        request.httpBody = try JSONEncoder().encode(["writes": writes])
        let (data, response) = try await send(request)
        var batch = try decode(Batch.self, data, response)
        batch.generation = response.value(forHTTPHeaderField: Self.generationHeader) ?? batch.generation
        batch.wireMinimum = response.value(forHTTPHeaderField: Self.wireMinimumHeader).flatMap(Int.init)
        return batch
    }

    public func beginRewrite(generation: String = "0") async throws -> Rewrite {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/rewrite"))
        request.httpMethod = "POST"
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        let (data, response) = try await send(request)
        return try decode(Rewrite.self, data, response)
    }

    public func stageRewrite(_ rewrite: String, writes: [Write], generation: String = "0") async throws {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/rewrite/\(rewrite)/rows"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        request.httpBody = try JSONEncoder().encode(["writes": writes])
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw error(data, response) }
    }

    public func commitRewrite(_ rewrite: String, base: Int, wireMinimum: Int = 3,
                              generation: String = "0") async throws -> Commit {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/rewrite/\(rewrite)/commit"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        request.httpBody = try JSONEncoder().encode(["base": base, "wireMin": wireMinimum])
        let (data, response) = try await send(request)
        var commit = try decode(Commit.self, data, response)
        commit.generation = response.value(forHTTPHeaderField: Self.generationHeader) ?? commit.generation
        commit.wireMinimum = response.value(forHTTPHeaderField: Self.wireMinimumHeader).flatMap(Int.init)
        return commit
    }

    public func abortRewrite(_ rewrite: String, generation: String = "0") async throws {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/rewrite/\(rewrite)"))
        request.httpMethod = "DELETE"
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        let (data, response) = try await send(request)
        guard response.statusCode == 200 || response.statusCode == 404 else {
            throw error(data, response)
        }
    }

    /// Delete the whole library: its rows, and its claim on the id. What a rekey does to the log it leaves.
    public func delete(generation: String = "0") async throws {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)"))
        request.httpMethod = "DELETE"
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        let (data, response) = try await send(request)
        guard response.statusCode == 200 || response.statusCode == 404 else {
            throw error(data, response)
        }
    }

    /// End this library after a move to `successor` (den-spec library-v4 §12): deleted only when its head is still
    /// `base`, the head the move copied it through, and with `successor` named in its `410` from then on. Only a `200`
    /// returns: a library already gone was deleted by someone else, which is not this move's end. A den-edge from
    /// before `x-den-base` ignores both headers.
    public func end(base: Int, successor: String, generation: String) async throws {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)"))
        request.httpMethod = "DELETE"
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        request.setValue(String(base), forHTTPHeaderField: Self.baseHeader)
        request.setValue(successor, forHTTPHeaderField: Self.successorHeader)
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw error(data, response) }
    }

    static let baseHeader = "x-den-base"
    static let successorHeader = "x-den-successor"

    /// Register the proof used by relayed household services. A missing, not-yet-written library is harmless:
    /// the next sync tries again after its first batch creates the log.
    public func registerMember(generation: String = "0") async throws -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "lib/\(keys.id)/member"))
        request.httpMethod = "PUT"
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: Self.memberHeader)
        request.setValue(generation, forHTTPHeaderField: Self.generationHeader)
        let (data, response) = try await send(request)
        guard response.statusCode == 200 || response.statusCode == 404 else {
            throw error(data, response)
        }
        return response.statusCode == 200
    }

    /// The home check (den-spec routes-v1 §3): whether this den-edge's log holds a row that opens under the library
    /// key, which no device without the key can produce. An empty or unreachable log fails.
    public func holdsLibrary() async -> Bool {
        (try? await checkedHoldsLibrary()) ?? false
    }

    /// The typed form used by production route probes, where compatibility must not collapse into ordinary absence.
    public func checkedHoldsLibrary() async throws -> Bool {
        let page = try await changes(since: 0, limit: 1)
        guard let entry = page.entries.first else { return false }
        return (try? LibraryWire.open(k: entry.k, v: entry.v, keys: keys)) != nil
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue(keys.token, forHTTPHeaderField: Self.tokenHeader)
        request.setValue(String(wireVersion), forHTTPHeaderField: Self.wireHeader)
        do {
            return try await http.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()   // the caller gave up; not a fact about the server
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LogError.unreachable(String(describing: error))
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ response: HTTPURLResponse) throws -> T {
        guard response.statusCode == 200, let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw error(data, response)
        }
        return value
    }

    private func error(_ data: Data, _ response: HTTPURLResponse) -> LogError {
        struct Body: Decodable { var error: String?; var min: Int?; var successor: String? }
        let body = try? JSONDecoder().decode(Body.self, from: data)
        switch (response.statusCode, body?.error) {
        case (410, _):
            return .libraryMoved(successor: body?.successor)
        case (409, "head_changed"):
            return .headChanged
        // 426 is reserved by den-edge's library routes for the wire-minimum gate. Do not make the
        // safety boundary depend on its small JSON body surviving a proxy or an interrupted response.
        case (426, _):
            return .upgradeRequired(minimum: body?.min
                ?? response.value(forHTTPHeaderField: Self.wireMinimumHeader).flatMap(Int.init))
        case (409, "rewrite_in_progress"):
            return .rewriteInProgress(retryAfter: response.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init))
        case (409, "migration_in_progress"):
            return .profileSetupInProgress
        case (409, "generation_changed"):
            return .generationChanged(response.value(forHTTPHeaderField: Self.generationHeader))
        case (403, "new_libraries_closed"):
            return .newLibrariesClosed
        default:
            return .refused(status: response.statusCode, reason: String(decoding: data.prefix(200), as: UTF8.self))
        }
    }
}
