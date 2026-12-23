import Foundation
import Synchronization
@testable import DenKit

// The double mirrors den-edge's route table (one branch per documented status), so it is one long switchboard.
// swiftlint:disable file_length type_body_length cyclomatic_complexity function_body_length

/// A stateful stand-in for den-edge's library log and its profiles-v1 §9.1 key-reset lock, answering exactly the
/// routes, statuses and bodies of `wire/profiles-v1.md` §9.1. Tests inject a lost response (the request is applied,
/// the answer never arrives) at a named route to prove every ambiguous outcome is resolved by lookup.
final class ProfileResetFakeEdge: HTTPClient, @unchecked Sendable {
    struct Row: Equatable { var k: String; var seq: Int; var v: String }

    struct Library {
        var token: String
        var wireMin: Int
        /// The library's member proof (`LibraryWire.Keys.member`), which another library names to be created.
        var memberProof = ""
        /// `PUT /lib/{id}/member` done: only a registered library's proof can name it to start a new library.
        var registered = false
        var rows: [Row] = []
        var head = 0
        var counter = 3
        var retired = false
        var member: MemberLock?
    }

    struct MemberLock {
        var attempt: String
        var lock: String
        var successor: String
        var household: String
        var source: [String: Any]
        var retiredBy: String?
    }

    struct Reset {
        var attempt: String
        var owner: String
        var state: String
        var successor: String
        var members: [[String: String]]
        var lock: String
        var fence: [String: Any]
        /// True for the acquiring attempt; a recovery owner is proven only by presenting the successor's credential.
        var proven = true
        var recoveredBy: [String: String] = [:]
        var recoveryOutcome: [String: String] = [:]
        var preexisting: Set<String> = []
    }

    struct State {
        struct WireRefusal { var minimum: Int? }
        struct RouteRefusal { let kind: String; var remaining: Int; let minimum: Int? }
        var libraries: [String: Library] = [:]
        var resets: [String: Reset] = [:]
        var stored: [String: (signature: String, answer: [String: Any])] = [:]
        /// Lost responses still to come: the `nth` (0-based) future request whose route starts with `kind`.
        var lost: [(kind: String, remaining: Int)] = []
        var requests: [String] = []
        var nextLock = 0
        /// Set after a library-log write names a store generation other than the fake's, to prove a stale one fails.
        var generation = "g1"
        /// New libraries one address may start per window, other than a reset's declared successors (den-edge's
        /// `NEW_PER_WINDOW`); a reset starts four at once, so it only passes through the exemption.
        var newPerWindow = 3
        var created = 0
        var refuseNextLibraryRequestBodyless = false
        /// Terminal wire refusals still to come for one named route. A nil minimum models a stripped body/header.
        var refused: [RouteRefusal] = []
        /// A targeted ambiguous-commit regression: ignore ordinary setup lookups and refuse the first one after POST.
        var lookupAfterCommitRefusal: WireRefusal?
    }

    let state = Mutex(State())

    // MARK: Test controls

    func seed(id: String, token: String, memberProof: String, wireMin: Int, rows: [(k: String, v: String)],
              registered: Bool = false) {
        state.withLock { state in
            var library = Library(token: token, wireMin: wireMin, memberProof: memberProof, registered: registered)
            for row in rows {
                library.head += 1
                library.rows.append(Row(k: row.k, seq: library.head, v: row.v))
            }
            state.libraries[id] = library
        }
    }

    /// The `nth` next request of `kind` (`acquire`, `batch`, `commit`, `retire`, `lookup`, …) is applied but its
    /// response is lost (a transport failure), as when the process dies after sending it.
    func loseResponse(_ kind: String, nth: Int = 0) { state.withLock { $0.lost.append((kind, nth)) } }

    func refuseNextLibraryRequest() { state.withLock { $0.refuseNextLibraryRequestBodyless = true } }

    func refuse(_ kind: String, nth: Int = 0, minimum: Int? = nil) {
        state.withLock { $0.refused.append(State.RouteRefusal(kind: kind, remaining: nth, minimum: minimum)) }
    }

    func refuseFirstLookupAfterCommit(minimum: Int? = nil) {
        state.withLock { $0.lookupAfterCommitRefusal = .init(minimum: minimum) }
    }

    /// How many requests of `kind` the fake has served.
    func count(_ kind: String) -> Int { state.withLock { $0.requests.filter { $0.hasPrefix(kind + ":") }.count } }

    var requests: [String] { state.withLock { $0.requests } }
    func library(_ id: String) -> Library? { state.withLock { $0.libraries[id] } }
    func reset(_ id: String) -> Reset? { state.withLock { $0.resets[id] } }

    func mutate(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }

    // MARK: HTTPClient

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let outcome = state.withLock { Self.handle(&$0, request) }
        if outcome.lost { throw URLError(.networkConnectionLost) }
        let body = (try? JSONSerialization.data(withJSONObject: outcome.body, options: [.sortedKeys])) ?? Data()
        var headers = outcome.headers
        headers["Content-Type"] = "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: outcome.status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        return (body, response)
    }

    private struct Outcome {
        var status: Int
        var body: [String: Any]
        var headers: [String: String] = [:]
        var lost = false
    }

    private static func json(_ status: Int, _ body: [String: Any], headers: [String: String] = [:]) -> Outcome {
        Outcome(status: status, body: body, headers: headers)
    }

    private static func refuse(_ status: Int, _ error: String) -> Outcome { json(status, ["error": error]) }

    // MARK: Routing

    private static func handle(_ state: inout State, _ request: URLRequest) -> Outcome {
        guard let url = request.url, let range = url.path.range(of: "/lib/") else { return refuse(404, "not_found") }
        let parts = url.path[range.upperBound...].split(separator: "/").map(String.init)
        guard let id = parts.first else { return refuse(404, "not_found") }
        let rest = Array(parts.dropFirst())
        let method = request.httpMethod ?? "GET"
        let route = routeName(method: method, id: id, rest: rest)
        state.requests.append(route)
        if state.refuseNextLibraryRequestBodyless {
            state.refuseNextLibraryRequestBodyless = false
            return json(426, [:])
        }
        let kind = String(route.split(separator: ":").first ?? "")
        if kind == "lookup", let refusal = state.lookupAfterCommitRefusal,
           state.requests.contains(where: { $0.hasPrefix("commit:") }) {
            state.lookupAfterCommitRefusal = nil
            return json(426, [:], headers: refusal.minimum.map { ["x-den-wire-min": String($0)] } ?? [:])
        }
        if let index = state.refused.firstIndex(where: { $0.kind == kind && $0.remaining == 0 }) {
            let refusal = state.refused.remove(at: index)
            return json(426, [:], headers: refusal.minimum.map { ["x-den-wire-min": String($0)] } ?? [:])
        }
        for index in state.refused.indices where state.refused[index].kind == kind {
            state.refused[index].remaining -= 1
        }
        var outcome = dispatch(&state, request, id: id, rest: rest, method: method)
        if let index = state.lost.firstIndex(where: { $0.kind == kind && $0.remaining == 0 }) {
            state.lost.remove(at: index)
            outcome.lost = true
        } else {
            for index in state.lost.indices where state.lost[index].kind == kind { state.lost[index].remaining -= 1 }
        }
        return outcome
    }

    private static func routeName(method: String, id: String, rest: [String]) -> String {
        switch (method, rest.first) {
        case ("GET", "changes"): "changes:\(id)"
        case ("POST", "batch"): "batch:\(id)"
        case ("GET", "exclusive-operation") where rest.count == 2 && rest[1] == "source": "source:\(id)"
        case ("GET", "exclusive-operation"): "lookup:\(id)"
        case ("POST", "exclusive-operation") where rest.count == 3: "commit:\(id)"
        case ("POST", "exclusive-operation"): "acquire:\(id)"
        case ("DELETE", "exclusive-operation"): "abort:\(id)"
        case ("DELETE", nil): "retire:\(id)"
        case ("PUT", "member"): "register:\(id)"
        default: "\(method) \(id) \(rest.joined(separator: "/"))"
        }
    }

    private static func dispatch(_ state: inout State, _ request: URLRequest, id: String, rest: [String],
                                 method: String) -> Outcome {
        let wire = Int(request.value(forHTTPHeaderField: "x-den-wire") ?? "") ?? 0
        if let library = state.libraries[id] {
            if request.value(forHTTPHeaderField: "x-den-library-token") != library.token {
                return refuse(403, "forbidden")
            }
            let required = library.wireMin >= 5 ? 5 : 4
            if wire != required { return json(426, ["error": "upgrade_required", "min": required]) }
        }
        switch (method, rest.first) {
        case ("GET", "changes"): return changes(&state, id: id, url: request.url!)
        case ("POST", "batch"): return batch(&state, id: id, request: request, wire: wire)
        case (_, "exclusive-operation"): return exclusive(&state, request, id: id, rest: Array(rest.dropFirst()), method: method)
        case ("DELETE", nil): return retire(&state, request, id: id)
        case ("PUT", "member"): return register(&state, request, id: id)
        default: return refuse(404, "not_found")
        }
    }

    /// `PUT /lib/{id}/member`: registers the library's member proof. Idempotent, but refused once the library is
    /// exclusively locked (as a household or as a member), and a first registration moves the library's source.
    private static func register(_ state: inout State, _ request: URLRequest, id: String) -> Outcome {
        guard var library = state.libraries[id] else {
            return json(404, ["generation": state.generation], headers: ["x-den-generation": state.generation])
        }
        if library.retired { return refuse(410, "library_moved") }
        guard request.value(forHTTPHeaderField: "x-den-library-member") == "\(id):\(library.memberProof)" else {
            return refuse(403, "forbidden")
        }
        if library.registered { return json(200, [:]) }
        if let reset = state.resets[id], inForce(reset) { return refuse(409, "migration_in_progress") }
        if inForce(library.member, state) { return refuse(409, "migration_in_progress") }
        library.registered = true
        library.counter += 1
        state.libraries[id] = library
        return json(200, [:])
    }

    /// A successor the named library's live lock declared, not one that already existed when the lock was acquired
    /// (`reset_lock.rs::declared_successor`): the household's lock declares its own successor and every member's, a
    /// member's lock only its own, and only while the household's lock is open.
    private static func declaresSuccessor(_ state: State, prover: String, id: String) -> Bool {
        if let reset = state.resets[prover] {
            return ["open", "committed"].contains(reset.state) && !reset.preexisting.contains(id)
                && (reset.successor == id || reset.members.contains { $0["successor"] == id })
        }
        guard let member = state.libraries[prover]?.member, member.successor == id,
              let household = state.resets[member.household], household.state == "open",
              household.attempt == member.attempt, !household.preexisting.contains(id) else { return false }
        return household.members.contains { $0["libraryId"] == prover && $0["successor"] == id }
    }

    // MARK: Library log

    private static func changes(_ state: inout State, id: String, url: URL) -> Outcome {
        guard let library = state.libraries[id] else {
            return json(404, ["generation": state.generation], headers: ["x-den-generation": state.generation])
        }
        if library.retired { return refuse(410, "library_moved") }
        let since = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "since" }?.value ?? "0") ?? 0
        let limit = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "limit" }?.value ?? "500") ?? 500
        let after = library.rows.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
        let page = Array(after.prefix(limit))
        let entries = page.map { ["k": $0.k, "seq": $0.seq, "v": $0.v] as [String: Any] }
        return json(200, ["entries": entries, "head": page.last?.seq ?? library.head,
                          "more": after.count > page.count],
                    headers: ["x-den-generation": state.generation, "x-den-wire-min": String(library.wireMin)])
    }

    private static func batch(_ state: inout State, id: String, request: URLRequest, wire: Int) -> Outcome {
        guard let body = request.httpBody,
              let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let writes = parsed["writes"] as? [[String: Any]] else { return refuse(400, "bad_request") }
        var library: Library
        if let existing = state.libraries[id] {
            library = existing
            if library.retired { return refuse(410, "library_moved") }
            if inForce(library.member, state) { return refuse(409, "migration_in_progress") }
        } else {
            // A new library is started only by a write naming `<id>:<member proof>` of a library of this store.
            let named = request.value(forHTTPHeaderField: "x-den-library-member")?.split(separator: ":").map(String.init)
            guard let named, named.count == 2, let holder = state.libraries[named[0]], holder.registered,
                  holder.memberProof == named[1] else {
                return refuse(403, "new_libraries_closed")
            }
            if !declaresSuccessor(state, prover: named[0], id: id) {
                guard state.created < state.newPerWindow else { return refuse(429, "rate_limited") }
                state.created += 1
            }
            let minimum = Int(request.value(forHTTPHeaderField: "x-den-wire-min") ?? "") ?? 4
            guard wire == (minimum >= 5 ? 5 : 4) else { return json(426, ["error": "upgrade_required", "min": minimum]) }
            library = Library(token: request.value(forHTTPHeaderField: "x-den-library-token") ?? "", wireMin: minimum)
        }
        var applied: [[String: Any]] = []
        var conflicts: [[String: Any]] = []
        for write in writes {
            guard let k = write["k"] as? String, let v = write["v"] as? String, let base = write["base"] as? Int else {
                return refuse(400, "bad_request")
            }
            let current = library.rows.first { $0.k == k }
            if base == (current?.seq ?? 0) {
                library.head += 1
                library.rows.removeAll { $0.k == k }
                library.rows.append(Row(k: k, seq: library.head, v: v))
                applied.append(["k": k, "seq": library.head])
            } else if let current {
                conflicts.append(["k": k, "seq": current.seq, "v": current.v])
            }
        }
        if !applied.isEmpty { library.counter += 1 }
        state.libraries[id] = library
        return json(200, ["head": library.head, "applied": applied, "conflicts": conflicts],
                    headers: ["x-den-generation": state.generation, "x-den-wire-min": String(library.wireMin)])
    }

    // MARK: Exclusive operation

    private static func sourceBody(_ state: State, id: String) -> [String: Any]? {
        guard let library = state.libraries[id] else { return nil }
        let digest = try? ProfilesSnapshotDigests.source(
            libraryID: id, generation: library.counter, base: library.head, wireMin: library.wireMin,
            rows: library.rows.sorted { $0.seq < $1.seq }.map { .init(k: $0.k, seq: $0.seq, v: $0.v) })
        return ["generation": library.counter, "head": digest ?? ""]
    }

    private static func signature(_ request: URLRequest) -> String {
        guard let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func newLock(_ state: inout State) -> String {
        state.nextLock += 1
        return "lock-" + String(format: "%032x", state.nextLock)
    }

    private static func exclusive(_ state: inout State, _ request: URLRequest, id: String, rest: [String],
                                  method: String) -> Outcome {
        guard let library = state.libraries[id], library.wireMin >= 4 else { return refuse(404, "not_found") }
        switch (method, rest.count) {
        case ("GET", 1) where rest[0] == "source":
            if library.retired { return refuse(410, "library_moved") }
            return json(200, ["source": sourceBody(state, id: id) ?? [:]])
        case (_, 1) where rest[0] != "source" && !isID32(rest[0]),
             (_, 2) where rest[1] == "successor" && !isID32(rest[0]):
            // A malformed attempt is a bad request wherever the surface takes one.
            return refuse(400, "bad_request")
        case ("GET", 1): return lookup(state, id: id, attempt: rest[0])
        case ("POST", 0): return acquire(&state, request, id: id)
        case ("POST", 2) where rest[1] == "successor": return commit(&state, request, id: id, attempt: rest[0])
        case ("DELETE", 1): return abort(&state, id: id, attempt: rest[0])
        default: return refuse(404, "not_found")
        }
    }

    private static func isID32(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private static func openBody(_ reset: Reset, id: String, attempt: String, state: String? = nil) -> [String: Any] {
        [
            "attempt": attempt, "state": state ?? "open", "purpose": "key-reset", "role": "household",
            "library": id, "wireMin": 5, "lock": reset.lock, "fence": reset.fence,
            "successor": reset.successor, "members": reset.members,
        ]
    }

    private static func inForce(_ reset: Reset) -> Bool { ["open", "committed", "retiring"].contains(reset.state) }

    /// A member lock binds only the household record of its own attempt, and only while that is non-terminal; a
    /// void lock (aborted household, or a household record since replaced) refuses nothing.
    private static func inForce(_ member: MemberLock?, _ state: State) -> Bool {
        guard let member, let reset = state.resets[member.household] else { return false }
        return reset.attempt == member.attempt && inForce(reset)
    }

    private static func acquire(_ state: inout State, _ request: URLRequest, id: String) -> Outcome {
        // A retired library answers 410 to every acquire or takeover, a repeat of an answer it once stored included.
        guard state.libraries[id]?.retired != true else { return refuse(410, "library_moved") }
        guard let body = request.httpBody,
              let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let attempt = parsed["attempt"] as? String, let purpose = parsed["purpose"] as? String,
              let source = parsed["expectedSource"] as? [String: Any] else { return refuse(400, "bad_request") }
        let signature = signature(request)
        let storedKey = "\(id)/\(attempt)/\(purpose)"
        if let stored = state.stored[storedKey] {
            return stored.signature == signature ? json(200, stored.answer) : refuse(409, "migration_attempt_mismatch")
        }
        if purpose == "key-reset-recovery" { return takeover(&state, request, id: id, attempt: attempt, source: source) }
        guard let role = parsed["role"] as? String, let successor = parsed["successor"] as? String else {
            return refuse(400, "bad_request")
        }
        let current = sourceBody(state, id: id) ?? [:]
        func sameSource() -> Bool {
            (source["generation"] as? Int) == (current["generation"] as? Int)
                && (source["head"] as? String) == (current["head"] as? String)
        }
        if role == "household" {
            guard let members = parsed["members"] as? [[String: String]], !members.isEmpty,
                  members.map({ $0["libraryId"] ?? "" }) == members.map({ $0["libraryId"] ?? "" }).sorted() else {
                return refuse(400, "bad_request")
            }
            if let reset = state.resets[id], inForce(reset) { return refuse(409, "migration_in_progress") }
            guard sameSource() else { return refuse(409, "migration_source_changed") }
            let reset = Reset(attempt: attempt, owner: attempt, state: "open", successor: successor, members: members,
                              lock: newLock(&state), fence: [
                                  "generation": current["generation"] ?? 0,
                                  "base": state.libraries[id]?.head ?? 0, "head": current["head"] ?? "",
                              ],
                              preexisting: Set(([successor] + members.compactMap { $0["successor"] })
                                  .filter { state.libraries[$0] != nil }))
            state.resets[id] = reset
            let answer = openBody(reset, id: id, attempt: attempt)
            state.stored[storedKey] = (signature, answer)
            return json(200, answer)
        }
        guard let household = parsed["household"] as? String, let hh = state.resets[household],
              hh.state == "open", hh.owner == attempt,
              hh.members.contains(where: { $0["libraryId"] == id && $0["successor"] == successor }) else {
            return refuse(409, "migration_in_progress")
        }
        if inForce(state.libraries[id]?.member, state) { return refuse(409, "migration_in_progress") }
        guard sameSource() else { return refuse(409, "migration_source_changed") }
        let lock = newLock(&state)
        let fence: [String: Any] = ["generation": current["generation"] ?? 0,
                                    "base": state.libraries[id]?.head ?? 0, "head": current["head"] ?? ""]
        state.libraries[id]?.member = MemberLock(attempt: attempt, lock: lock, successor: successor,
                                                 household: household, source: fence)
        let answer: [String: Any] = [
            "attempt": attempt, "state": "open", "purpose": "key-reset", "role": "profile", "library": id,
            "wireMin": 4, "lock": lock, "fence": fence, "successor": successor, "household": household,
        ]
        state.stored[storedKey] = (signature, answer)
        return json(200, answer)
    }

    private static func takeover(_ state: inout State, _ request: URLRequest, id: String, attempt: String,
                                 source: [String: Any]) -> Outcome {
        guard var reset = state.resets[id], inForce(reset) else { return refuse(409, "migration_in_progress") }
        let current = sourceBody(state, id: id) ?? [:]
        guard (source["generation"] as? Int) == (current["generation"] as? Int),
              (source["head"] as? String) == (current["head"] as? String),
              (reset.fence["generation"] as? Int) == (current["generation"] as? Int) else {
            return refuse(409, "migration_in_progress")
        }
        let proof = request.value(forHTTPHeaderField: "x-den-successor-token")
        if let proof {
            guard let successor = state.libraries[reset.successor], !successor.retired, successor.token == proof else {
                return refuse(409, "migration_in_progress")
            }
        }
        let storedKey = "\(id)/\(attempt)/key-reset-recovery"
        let previous = reset.owner
        let phase = reset.state
        func takenOver() -> Outcome {
            reset.recoveredBy[previous] = attempt
            reset.owner = attempt
            reset.proven = proof != nil
            state.resets[id] = reset
            var answer = openBody(reset, id: id, attempt: attempt)
            answer["purpose"] = "key-reset-recovery"
            answer["recovers"] = ["attempt": previous, "phase": phase, "successor": reset.successor,
                                  "members": reset.members] as [String: Any]
            answer["members"] = nil
            answer["successor"] = nil
            state.stored[storedKey] = (signature(request), answer)
            return json(200, answer)
        }
        switch phase {
        case "open": return takenOver()
        case "committed":
            if proof != nil { return takenOver() }
            reset.state = "aborted"
            reset.recoveredBy[previous] = attempt
            reset.recoveryOutcome[attempt] = "aborted"
            state.resets[id] = reset
            let answer: [String: Any] = ["attempt": attempt, "state": "completed", "outcome": "aborted"]
            state.stored[storedKey] = (signature(request), answer)
            return json(200, answer)
        default:
            return proof != nil ? takenOver() : refuse(409, "migration_in_progress")
        }
    }

    private static func lookup(_ state: State, id: String, attempt: String) -> Outcome {
        if state.libraries[id]?.retired == true { return retiredLookup(state, id: id, attempt: attempt) }
        if let reset = state.resets[id] {
            if attempt == reset.attempt {
                if let recovery = reset.recoveredBy[attempt] {
                    var answer: [String: Any] = ["attempt": attempt, "state": "recovered", "recovery": recovery]
                    if let outcome = reset.recoveryOutcome[recovery] { answer["outcome"] = outcome }
                    return json(200, answer)
                }
                switch reset.state {
                case "open": return json(200, openBody(reset, id: id, attempt: attempt))
                case "committed", "retiring": return json(200, openBody(reset, id: id, attempt: attempt,
                                                                       state: "committed"))
                case "aborted": return json(200, ["attempt": attempt, "state": "aborted", "library": id])
                default: return json(200, ["attempt": attempt, "state": "retired", "library": id,
                                           "successor": reset.successor])
                }
            }
            if attempt == reset.owner, let stored = state.stored["\(id)/\(attempt)/key-reset-recovery"] {
                // A live recovery answers its stored open body: `recovers`, and no successor or members.
                return json(200, stored.answer)
            }
            if let outcome = reset.recoveryOutcome[attempt] {
                return json(200, ["attempt": attempt, "state": "completed", "outcome": outcome])
            }
        }
        // A live member knows only the attempt that locked it; authority following the household is for a retired one.
        if let member = state.libraries[id]?.member, member.attempt == attempt {
            if state.resets[member.household]?.state == "aborted" {
                return json(200, ["attempt": attempt, "state": "aborted", "library": id])
            }
            return json(200, ["attempt": attempt, "state": "open", "purpose": "key-reset", "role": "profile",
                              "library": id, "wireMin": 4, "lock": member.lock, "fence": member.source,
                              "successor": member.successor, "household": member.household])
        }
        return refuse(404, "unknown_attempt")
    }

    /// The durable tombstone of a retired library (`marker_json`): the retiring attempt and the one that acquired
    /// get `retired`; a recovery that finished the household gets `completed`, the attempt it replaced `recovered`;
    /// a member's retirement is also visible to the household's current owner.
    private static func retiredLookup(_ state: State, id: String, attempt: String) -> Outcome {
        if let reset = state.resets[id] {
            if let recovery = reset.recoveredBy[attempt], attempt == reset.attempt {
                return json(200, ["attempt": attempt, "state": "recovered", "recovery": recovery, "outcome": "retired"])
            }
            if attempt == reset.owner, attempt != reset.attempt {
                return json(200, ["attempt": attempt, "state": "completed", "outcome": "retired"])
            }
            if attempt == reset.attempt || attempt == reset.owner {
                return json(200, ["attempt": attempt, "state": "retired", "library": id, "successor": reset.successor])
            }
        }
        if let member = state.libraries[id]?.member,
           member.attempt == attempt || state.resets[member.household]?.owner == attempt {
            return json(200, ["attempt": attempt, "state": "retired", "library": id, "successor": member.successor])
        }
        return refuse(404, "unknown_attempt")
    }

    private static func commit(_ state: inout State, _ request: URLRequest, id: String, attempt: String) -> Outcome {
        guard var reset = state.resets[id], reset.owner == attempt, reset.attempt == attempt, reset.state != "aborted",
              let body = request.httpBody,
              let successor = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["successor"] as? String
        else { return refuse(409, "migration_in_progress") }
        guard successor == reset.successor else { return refuse(409, "migration_attempt_mismatch") }
        // A replay is the stored answer only while committed; once the door is crossed it is refused.
        if reset.state == "retiring" { return refuse(409, "migration_in_progress") }
        if reset.state == "committed" { return json(200, openBody(reset, id: id, attempt: attempt, state: "committed")) }
        let complete = reset.members.allSatisfy { member in
            member["libraryId"].flatMap { state.libraries[$0]?.member?.attempt } == attempt
        }
        guard complete else { return refuse(409, "locks_incomplete") }
        guard let candidate = state.libraries[successor], !candidate.retired, candidate.wireMin >= 5,
              !candidate.rows.isEmpty else { return refuse(409, "successor_not_ready") }
        reset.state = "committed"
        state.resets[id] = reset
        return json(200, openBody(reset, id: id, attempt: attempt, state: "committed"))
    }

    private static func abort(_ state: inout State, id: String, attempt: String) -> Outcome {
        if state.libraries[id]?.retired == true { return refuse(410, "library_moved") }
        guard var reset = state.resets[id] else { return refuse(404, "not_found") }
        let recovery = attempt != reset.attempt
        func done() -> Outcome {
            recovery ? json(200, ["attempt": attempt, "state": "completed", "outcome": "aborted"])
                : json(200, ["attempt": attempt, "state": "aborted", "library": id])
        }
        if reset.state == "aborted", reset.owner == attempt || reset.recoveryOutcome[attempt] == "aborted" { return done() }
        guard reset.owner == attempt, reset.state == "open" else { return refuse(409, "migration_in_progress") }
        reset.state = "aborted"
        if recovery { reset.recoveryOutcome[attempt] = "aborted" }
        state.resets[id] = reset
        return done()
    }

    // MARK: Retirement

    private static func retire(_ state: inout State, _ request: URLRequest, id: String) -> Outcome {
        guard var library = state.libraries[id] else { return refuse(404, "not_found") }
        guard let attempt = request.value(forHTTPHeaderField: "x-den-exclusive-attempt") else {
            return refuse(409, "migration_in_progress")
        }
        guard attempt.count == 32 else { return refuse(400, "bad_request") }
        let successor = request.value(forHTTPHeaderField: "x-den-successor") ?? ""
        let household = state.resets[id] != nil ? id : library.member?.household
        guard let householdID = household, var reset = state.resets[householdID] else {
            return refuse(409, "lock_not_held")
        }
        let declared = householdID == id ? reset.successor : library.member?.successor
        if library.retired {
            let owner = reset.owner == attempt || reset.attempt == attempt
            return owner && successor == declared ? json(200, ["deleted": true]) : refuse(410, "library_moved")
        }
        guard reset.state != "aborted" else { return refuse(409, "lock_not_held") }
        guard reset.owner == attempt else { return refuse(409, "migration_in_progress") }
        guard successor == declared else { return refuse(409, "successor_mismatch") }
        guard reset.proven else { return refuse(409, "migration_in_progress") }
        guard reset.state == "committed" || reset.state == "retiring" else {
            return refuse(409, "successor_not_committed")
        }
        if householdID == id {
            let allRetired = reset.members.allSatisfy { member in
                member["libraryId"].flatMap { state.libraries[$0]?.retired } == true
            }
            guard reset.state == "retiring", allRetired else { return refuse(409, "locks_held") }
        }
        guard request.value(forHTTPHeaderField: "x-den-generation") == state.generation else {
            return refuse(409, "generation_changed")
        }
        if reset.state == "committed" { reset.state = "retiring" }
        if householdID == id {
            reset.state = "retired"
            if reset.owner != reset.attempt { reset.recoveryOutcome[reset.owner] = "retired" }
        }
        state.resets[householdID] = reset
        library.retired = true
        library.member?.retiredBy = attempt
        state.libraries[id] = library
        return json(200, ["deleted": true])
    }
}
// swiftlint:enable file_length type_body_length cyclomatic_complexity function_body_length
