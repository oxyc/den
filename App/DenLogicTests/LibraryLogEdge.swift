import DenKit
import Foundation
import Testing

/// den-edge's `/lib` routes for several libraries, as a move uses them: `changes` (404 for a library nobody wrote,
/// 410 for one deleted, naming its successor), compare-and-set `batch` starting a library at the minimum its first
/// write names, and `DELETE`, which refuses a head the library has moved past (`x-den-base`) and retires the id.
final class LogEdge: HTTPClient, @unchecked Sendable {
    private struct InjectedRow {
        let source: String
        let k: String
        let v: String
    }

    struct Library {
        var rows: [String: (seq: Int, v: String)] = [:]
        var head = 0
        var wireMinimum = 2
        /// The `x-den-library-member` header on the write that started it.
        var member: String?
    }
    private let lock = NSLock()
    private var libraries: [String: Library] = [:]
    /// Each retired id, with the successor its `DELETE` named.
    private var retired: [String: String?] = [:]
    /// The next `DELETE` answers this status — after retiring the library (`applied`, as den-edge does when cleanup
    /// fails past the retirement, or a proxy's replay meets the first copy's work), or before.
    var failDelete: (status: Int, applied: Bool)?
    /// The next `DELETE` applies but its answer is lost, and den-edge can't be reached for a while after.
    var loseDeleteAnswer = false
    var unreachable = false
    /// Refuse only library protocol routes from this wire or older. Auxiliary request counters then prove the host
    /// retires those roots after the refusal instead of hiding them behind another synthetic transport.
    var refuseWireThrough: Int?
    /// Refuse only a provisional move client, identified by its proof of membership in the old library.
    var refuseMemberRoutes = false
    /// Refuse the first write of a library nobody started, as den-edge does for a device that is no member.
    var refuseNewLibraries = false
    private var requestCountValue = 0
    /// A den-edge from before successor tags: it ignores `x-den-successor`, so its `410` names none.
    var legacy = false
    /// A deterministic move-race hook: when a reset first probes its fresh destination, put this row into the
    /// source. The following source move read must see it before any destination batch is sent.
    private var rowOnOtherLibraryRead: InjectedRow?
    private var batchDestinations: [String] = []
    struct AssistantRequest {
        let method: String
        let path: String
        let member: String?
        let body: Data?
    }
    /// `/assistant/…` requests as sent, each answered 204 — but a drain, answered with the queue, and an ack.
    private var assistantRequests: [AssistantRequest] = []
    /// The library queue as `/assistant/drain` hands it out, until `/assistant/ack` takes it.
    private var assistantQueue: [(seq: Int, sealed: String)] = []
    /// Managed playback uses a distinct queue but the same household membership proof.
    private var playbackReceiptRequests: [AssistantRequest] = []
    private var playbackReceiptQueue: [(seq: Int, sealed: String)] = []
    /// A receipt-only network outage leaves ordinary library sync available, as a real partial Edge failure can.
    var playbackReceiptsUnavailable = false
    /// Fail one ack before applying it, so Edge redelivers and the client's replay record must suppress effects.
    var failNextPlaybackReceiptAck = false

    /// What `/recovery` answers: 403 is den-edge refusing the member proof. Each ask is counted.
    var recoveryStatus = 404
    private var recoveryAsks = 0
    var recoveryRequests: Int { lock.withLock { recoveryAsks } }
    var requestCount: Int { lock.withLock { requestCountValue } }

    var assistant: [AssistantRequest] { lock.withLock { assistantRequests } }
    var playbackReceipts: [AssistantRequest] { lock.withLock { playbackReceiptRequests } }
    /// A request den-mcp sealed and appended to the library queue.
    func queueAssistant(_ sealed: String) {
        lock.withLock { assistantQueue.append((seq: (assistantQueue.last?.seq ?? 0) + 1, sealed: sealed)) }
    }
    func queuePlaybackReceipt(_ sealed: String) {
        lock.withLock {
            playbackReceiptQueue.append((seq: (playbackReceiptQueue.last?.seq ?? 0) + 1, sealed: sealed))
        }
    }
    func count(_ id: String) -> Int { lock.withLock { libraries[id]?.rows.count ?? 0 } }
    func member(_ id: String) -> String? { lock.withLock { libraries[id]?.member } }
    func exists(_ id: String) -> Bool { lock.withLock { libraries[id] != nil } }
    func successor(_ id: String) -> String?? { lock.withLock { retired[id] } }
    func wroteBatch(toOtherThan id: String) -> Bool { lock.withLock { batchDestinations.contains { $0 != id } } }
    /// How many batches were written to library `id`.
    func batches(to id: String) -> Int { lock.withLock { batchDestinations.filter { $0 == id }.count } }
    func serveOnOtherLibraryRead(_ source: String, k: String, v: String) {
        lock.withLock { rowOnOtherLibraryRead = InjectedRow(source: source, k: k, v: v) }
    }
    /// A row another device wrote into library `id`, which the next pull reads.
    func serve(_ id: String, k: String, v: String) {
        lock.withLock {
            var library = libraries[id] ?? Library()
            library.head += 1
            library.rows[k] = (library.head, v)
            libraries[id] = library
        }
    }
    /// Library `id` at `minimum`, as a household is once its split into profiles commits.
    func setWireMinimum(_ id: String, _ minimum: Int) {
        lock.withLock {
            var library = libraries[id] ?? Library()
            library.wireMinimum = minimum
            libraries[id] = library
        }
    }
    /// Every row of library `id`, opened with `keys`: the names, and the rows that open as rows.
    func opened(_ id: String, keys: LibraryWire.Keys) -> [(name: String, row: WireRow?)] {
        let rows = lock.withLock { libraries[id]?.rows ?? [:] }
        return rows.map { k, value in
            switch LibraryWire.openEntry(k: k, v: value.v, keys: keys) {
            case .row(let row): (row.name, row)
            case .profileDirectory, .invalidProfileDirectory: ("profiles", nil)
            default: ("unreadable", nil)
            }
        }
    }
    func retire(_ id: String, successor: String?) {
        lock.withLock {
            libraries[id] = nil
            retired[id] = successor
        }
    }

    struct Answer {
        var status: Int
        var body: [String: Any]
        var library: Library?
        /// The answer never arrives.
        var lost = false
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let id = parts.count > 1 ? parts[1] : ""
        let action = parts.count > 2 ? parts[2] : ""
        let answer: Answer? = lock.withLock {
            requestCountValue += 1
            if unreachable { return nil }
            if parts.first == "lib", let refused = refuseWireThrough,
               (request.value(forHTTPHeaderField: "x-den-wire").flatMap(Int.init) ?? 0) <= refused {
                return Answer(status: 426, body: [:])
            }
            if parts.first == "lib", refuseMemberRoutes,
               request.value(forHTTPHeaderField: "x-den-library-member") != nil {
                return Answer(status: 426, body: [:])
            }
            if parts.first == "assistant" { return assistant(request, url) }
            if url.path.hasPrefix("/playback/receipts/") { return playbackReceiptAnswer(request, url) }
            if url.path == "/recovery" {
                recoveryAsks += 1
                return Answer(status: recoveryStatus, body: recoveryStatus == 403 ? ["error": "forbidden"] : [:])
            }
            if let successor = retired[id] {
                return Answer(status: 410, body: ["error": "library_moved", "successor": successor ?? NSNull()])
            }
            switch (request.httpMethod ?? "GET", action) {
            case ("DELETE", ""): return delete(id, request)
            case ("POST", "batch"): return batch(id, request)
            case ("GET", "changes"): return changes(id, url)
            default: return Answer(status: libraries[id] == nil ? 404 : 200, body: [:], library: libraries[id])
            }
        }
        guard let answer, !answer.lost else { throw URLError(.notConnectedToInternet) }
        var headers = ["x-den-generation": "g"]
        if let library = answer.library { headers["x-den-wire-min"] = String(library.wireMinimum) }
        let response = try #require(HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil,
                                                    headerFields: headers))
        return (try JSONSerialization.data(withJSONObject: answer.body), response)
    }

    /// Called under `lock`. Recorded as sent; a drain is answered with the queue, an ack takes from it.
    private func assistant(_ request: URLRequest, _ url: URL) -> Answer {
        assistantRequests.append(AssistantRequest(
            method: request.httpMethod ?? "GET", path: url.path,
            member: request.value(forHTTPHeaderField: "x-den-library-member"), body: request.httpBody))
        if url.path == "/assistant/drain" {
            return Answer(status: 200, body: ["messages": assistantQueue.map { ["seq": $0.seq, "sealed": $0.sealed] }])
        }
        if url.path == "/assistant/ack",
           let upTo = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Int])?["upTo"] {
            assistantQueue.removeAll { $0.seq <= upTo }
            return Answer(status: 200, body: [:])
        }
        return Answer(status: 204, body: [:])
    }

    /// Called under `lock`. A failed drain or ack preserves the queue for a harmless retry.
    private func playbackReceiptAnswer(_ request: URLRequest, _ url: URL) -> Answer? {
        playbackReceiptRequests.append(AssistantRequest(
            method: request.httpMethod ?? "GET", path: url.path,
            member: request.value(forHTTPHeaderField: "x-den-library-member"), body: request.httpBody))
        if playbackReceiptsUnavailable { return nil }
        if url.path == "/playback/receipts/drain" {
            return Answer(status: 200, body: [
                "messages": playbackReceiptQueue.map { ["seq": $0.seq, "sealed": $0.sealed] },
            ])
        }
        if url.path == "/playback/receipts/ack",
           let upTo = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Int])?["upTo"] {
            if failNextPlaybackReceiptAck {
                failNextPlaybackReceiptAck = false
                return Answer(status: 503, body: ["error": "unavailable"])
            }
            playbackReceiptQueue.removeAll { $0.seq <= upTo }
            return Answer(status: 200, body: [:])
        }
        return Answer(status: 404, body: [:])
    }

    /// Called under `lock`.
    private func delete(_ id: String, _ request: URLRequest) -> Answer {
        guard let library = libraries[id] else { return Answer(status: 404, body: ["error": "not_found"]) }
        if let base = request.value(forHTTPHeaderField: "x-den-base").flatMap(Int.init), base != library.head {
            return Answer(status: 409, body: ["error": "head_changed"], library: library)
        }
        let failing = failDelete
        failDelete = nil
        if let failing, !failing.applied { return Answer(status: failing.status, body: ["error": "internal"]) }
        libraries[id] = nil
        retired[id] = .some(legacy ? nil : request.value(forHTTPHeaderField: "x-den-successor"))
        let lost = loseDeleteAnswer
        if lost { unreachable = true; loseDeleteAnswer = false }
        if let failing { return Answer(status: failing.status, body: ["error": "library_moved"]) }
        return Answer(status: 200, body: ["deleted": true], lost: lost)
    }

    /// Called under `lock`.
    private func batch(_ id: String, _ request: URLRequest) -> Answer {
        batchDestinations.append(id)
        if refuseNewLibraries, libraries[id] == nil {
            return Answer(status: 403, body: ["error": "new_libraries_closed"])
        }
        var library = libraries[id] ?? Library(
            wireMinimum: request.value(forHTTPHeaderField: "x-den-wire-min").flatMap(Int.init) ?? 2,
            member: request.value(forHTTPHeaderField: "x-den-library-member"))
        let sent = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [[String: Any]]]
        var applied: [[String: Any]] = [], conflicts: [[String: Any]] = []
        for write in sent?["writes"] ?? [] {
            guard let k = write["k"] as? String, let base = write["base"] as? Int,
                  let v = write["v"] as? String else { continue }
            guard (library.rows[k]?.seq ?? 0) == base else {
                conflicts.append(["k": k, "seq": library.rows[k]?.seq ?? 0, "v": library.rows[k]?.v ?? NSNull()])
                continue
            }
            library.head += 1
            library.rows[k] = (library.head, v)
            applied.append(["k": k, "seq": library.head])
        }
        libraries[id] = library
        return Answer(status: 200, body: ["head": library.head, "applied": applied, "conflicts": conflicts],
                      library: library)
    }

    /// Called under `lock`.
    private func changes(_ id: String, _ url: URL) -> Answer {
        if let pending = rowOnOtherLibraryRead, id != pending.source {
            var source = libraries[pending.source] ?? Library()
            source.head += 1
            source.rows[pending.k] = (source.head, pending.v)
            libraries[pending.source] = source
            rowOnOtherLibraryRead = nil
        }
        guard let library = libraries[id] else { return Answer(status: 404, body: ["error": "not_found"]) }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let since = Int(query.first { $0.name == "since" }?.value ?? "") ?? 0
        let entries = library.rows.filter { $0.value.seq > since }.sorted { $0.value.seq < $1.value.seq }
            .map { ["k": $0.key, "seq": $0.value.seq, "v": $0.value.v] as [String: Any] }
        return Answer(status: 200, body: ["entries": entries, "head": library.head, "more": false], library: library)
    }
}

/// The Keychain, noting for each library key written whether the library it replaces was already gone: the
/// other TVs follow `libraryKey` through iCloud, so it must never name a library still being filled.
final class WatchedKeychain: SecureStore, @unchecked Sendable {
    let inner = InMemorySecureStore()
    var keyWrites: [Bool] = []
    var oldLibraryGone: () -> Bool = { true }
    func string(for key: SecretKey) -> String? { inner.string(for: key) }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        if key == .libraryKey, inner.string(for: key) != nil { keyWrites.append(oldLibraryGone()) }
        return inner.set(value, for: key)
    }
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        let result = inner.replace(value, replacing: expected, for: key)
        if key == .libraryKey, result == .replaced { keyWrites.append(oldLibraryGone()) }
        return result
    }
    func removeAll() { inner.removeAll() }
}
