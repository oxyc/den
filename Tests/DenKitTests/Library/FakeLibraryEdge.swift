import Foundation
import Synchronization
import Testing
@testable import DenKit

/// den-edge's `/lib` record log in memory, with the same rules as `library.rs`: per-row compare-and-set on
/// `base`, sequence numbers from one counter, `changes?since` in sequence order, the token set by the first write.
final class FakeLibraryEdge: HTTPClient, @unchecked Sendable {
    struct State {
        var rows: [String: LibraryLogClient.Entry] = [:]
        var head = 0
        var token: String?
        var writes = 0
        var memberRegistrations = 0
        var generation = "gen1"
        var wireMinimum = 2
        var rewriteRows: [String: LibraryLogClient.Entry]?
        var wireVersions: [String] = []
        var generationHeaders: [String] = []
        /// No library yet: `/changes` answers 404 until the first write, which starts it at the minimum it names.
        /// Otherwise the library exists, at `wireMinimum`, before anyone in the test writes.
        var missing = false
        var firstBatchMinimum: String?
        /// Refuse opening a rewrite, or committing one, with this status and error.
        var rewriteRefusal: (status: Int, error: String)?
        var commitRefusal: (status: Int, error: String)?
        /// Refuse cleanup of an opened rewrite. `bodyless` models a proxy stripping the small 426 JSON body.
        var abortRefusal: (status: Int, bodyless: Bool)?
        /// Answer conflicts as past den-edge's 2 MiB budget: `{k, seq, omitted: true}`.
        var omitConflicts = false
        /// Deleted by a key reset: `410 library_moved` from then on, naming this successor when there is one.
        var retired: String??
        /// The `x-den-library-member` of the write that started the library.
        var firstBatchMember: String?
        /// A den-edge from before `x-den-base` and `x-den-successor`, which ignores both.
        var legacyDelete = false
        /// Runs once before a `DELETE` is applied: another device's write landing just then.
        var beforeDelete: (@Sendable (inout State) -> Void)?
        /// The next `DELETE` applies but its answer never arrives.
        var loseDeleteAnswer = false
        /// Every request fails, as when den-edge can't be reached.
        var unreachable = false
        /// The next `DELETE` answers with this status — after retiring the library (`applied`), or before.
        var failDelete: (status: Int, applied: Bool)?
        /// Refuse every batch with this status and error (`rewrite_in_progress`, an outage).
        var batchRefusal: (status: Int, error: String)?
        /// Every batch that arrived, refused or not.
        var batches = 0
    }
    let state: Mutex<State>

    init(missing: Bool = false, wireMinimum: Int = 2) {
        state = Mutex(State(wireMinimum: wireMinimum, missing: missing))
    }

        // This is the complete in-memory route table; keeping it together makes atomic rewrite assertions legible.
        // swiftlint:disable:next cyclomatic_complexity function_body_length
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let token = request.value(forHTTPHeaderField: "x-den-library-token") ?? ""
        if state.withLock(\.unreachable) { throw URLError(.notConnectedToInternet) }
        var lost = false
        var bodyless = false
        let (status, body): (Int, Any) = state.withLock { state in
            if let successor = state.retired {
                return (410, ["error": "library_moved"].merging(successor.map { ["successor": $0] } ?? [:]) { a, _ in a })
            }
            if request.httpMethod == "DELETE", !url.path.contains("/rewrite") {
                let hook = state.beforeDelete
                state.beforeDelete = nil
                hook?(&state)
                if !state.legacyDelete, let base = request.value(forHTTPHeaderField: "x-den-base").flatMap(Int.init),
                   base != state.head {
                    return (409, ["error": "head_changed"])
                }
                let failing = state.failDelete
                state.failDelete = nil
                if let failing, !failing.applied { return (failing.status, ["error": "internal"]) }
                state.retired = .some(state.legacyDelete ? nil : request.value(forHTTPHeaderField: "x-den-successor"))
                state.rows = [:]
                lost = state.loseDeleteAnswer
                state.loseDeleteAnswer = false
                if let failing { return (failing.status, ["error": "internal"]) }
                return (200, ["deleted": true])
            }
            state.wireVersions.append(request.value(forHTTPHeaderField: "x-den-wire") ?? "")
            state.generationHeaders.append(request.value(forHTTPHeaderField: "x-den-generation") ?? "")
            if url.path.hasSuffix("/member"), request.httpMethod == "PUT" {
                state.memberRegistrations += 1
                return state.token == nil ? (404, ["error": "not_found"]) : (200, ["ok": true])
            }
            if url.path.hasSuffix("/rewrite"), request.httpMethod == "POST" {
                if let refusal = state.rewriteRefusal { return (refusal.status, ["error": refusal.error]) }
                state.rewriteRows = [:]
                return (200, ["rewrite": "rewrite1", "base": state.head])
            }
            if url.path.hasSuffix("/rewrite/rewrite1/rows"), request.httpMethod == "POST" {
                let writes = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [[String: Any]]])?["writes"] ?? []
                for write in writes {
                    guard let k = write["k"] as? String, let v = write["v"] as? String else { continue }
                    state.rewriteRows?[k] = LibraryLogClient.Entry(k: k, seq: 0, v: v)
                }
                return (200, ["ok": true])
            }
            if url.path.hasSuffix("/rewrite/rewrite1/commit"), request.httpMethod == "POST" {
                if let refusal = state.commitRefusal { return (refusal.status, ["error": refusal.error]) }
                var rewritten: [String: LibraryLogClient.Entry] = [:]
                for (index, entry) in (state.rewriteRows ?? [:]).values.sorted(by: { $0.k < $1.k }).enumerated() {
                    rewritten[entry.k] = LibraryLogClient.Entry(k: entry.k, seq: index + 1, v: entry.v)
                }
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
                state.rows = rewritten
                state.head = rewritten.count
                state.rewriteRows = nil
                state.generation = state.generation == "gen1" ? "gen2" : state.generation + "+"
                state.wireMinimum = max(state.wireMinimum, body?["wireMin"] as? Int ?? 3)
                return (200, ["generation": state.generation, "wireMinimum": state.wireMinimum])
            }
            if url.path.hasSuffix("/rewrite/rewrite1"), request.httpMethod == "DELETE" {
                if let refusal = state.abortRefusal {
                    bodyless = refusal.bodyless
                    return (refusal.status, [:])
                }
                state.rewriteRows = nil
                return (200, ["ok": true])
            }
            if let expected = state.token, expected != token { return (403, ["error": "forbidden"]) }
            let wire = Int(request.value(forHTTPHeaderField: "x-den-wire") ?? "") ?? 0
            if state.wireMinimum >= 3, wire < state.wireMinimum, !state.missing {
                return (426, ["error": "upgrade_required", "min": state.wireMinimum])
            }
            if url.path.hasSuffix("/changes") {
                guard state.token != nil || !state.missing else {
                    return (404, ["error": "not_found", "generation": state.generation])
                }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let since = Int(query.first { $0.name == "since" }?.value ?? "") ?? 0
                let limit = Int(query.first { $0.name == "limit" }?.value ?? "") ?? 500
                let newer = state.rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
                let page = newer.prefix(limit).map { ["k": $0.k, "seq": $0.seq, "v": $0.v] as [String: Any] }
                return (200, ["entries": page, "head": state.head, "more": newer.count > limit, "generation": state.generation])
            }
            state.batches += 1
            if let refusal = state.batchRefusal { return (refusal.status, ["error": refusal.error]) }
            if state.token == nil, state.missing {
                state.firstBatchMinimum = request.value(forHTTPHeaderField: "x-den-wire-min")
                state.firstBatchMember = request.value(forHTTPHeaderField: "x-den-library-member")
                state.wireMinimum = max(state.wireMinimum, Int(state.firstBatchMinimum ?? "") ?? 2)
                state.missing = false
            }
            state.token = state.token ?? token
            let writes = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [[String: Any]]])?["writes"] ?? []
            var applied: [[String: Any]] = [], conflicts: [[String: Any]] = []
            for write in writes {
                guard let k = write["k"] as? String, let base = write["base"] as? Int, let v = write["v"] as? String else { continue }
                let current = state.rows[k]
                guard (current?.seq ?? 0) == base else {
                    conflicts.append(state.omitConflicts ? ["k": k, "seq": current?.seq ?? 0, "omitted": true]
                                     : ["k": k, "seq": current?.seq ?? 0, "v": current?.v ?? NSNull()])
                    continue
                }
                state.head += 1
                state.writes += 1
                state.rows[k] = LibraryLogClient.Entry(k: k, seq: state.head, v: v)
                applied.append(["k": k, "seq": state.head])
            }
            return (200, ["head": state.head, "applied": applied, "conflicts": conflicts, "generation": state.generation])
        }
        if lost { throw URLError(.networkConnectionLost) }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
            headerFields: ["x-den-generation": state.withLock(\.generation),
                           "x-den-wire-min": String(state.withLock(\.wireMinimum))])!
        return (bodyless ? Data() : try JSONSerialization.data(withJSONObject: body), response)
    }
}
