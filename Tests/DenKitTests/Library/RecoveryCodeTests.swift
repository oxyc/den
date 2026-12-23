import CryptoKit
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// den-spec recovery-v1 vectors (the `spec/` submodule), and the §6/§7 rules a client is held to.
@Suite("Recovery code: den-spec vectors, making, reconciling and redeeming")
@MainActor
struct RecoveryCodeTests {
    private struct Vectors: Decodable {
        struct Code: Decodable {
            struct Parsed: Decodable { let data: String?; let error: String? }
            let input: String
            let parsed: Parsed
        }
        struct Entry: Decodable {
            let random, data, code, locator, wrapKey, nonce, sealed: String
        }
        struct Swapped: Decodable { let sealed: String }
        let libraryKey: String
        let codes: [Code]
        let entries: [Entry]
        let swappedLocator: Swapped
    }

    private let vectors: Vectors
    private let base = URL(string: "https://edge.example")!

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        vectors = try JSONDecoder().decode(Vectors.self,
                                           from: Data(contentsOf: root.appending(path: "spec/vectors/recovery-v1.json")))
    }

    private var libraryKey: Data { LibraryWire.fromHex(vectors.libraryKey)! }

    @Test("codes are made and read as the vectors say")
    func test_codes() throws {
        for entry in vectors.entries {
            let made = try RecoveryCode.make(random: LibraryWire.fromHex(entry.random))
            #expect(made.code == entry.code)
            #expect(made.data == entry.data)
        }
        for code in vectors.codes {
            switch RecoveryCode.read(code.input) {
            case .success(let data): #expect(data == code.parsed.data, "\(code.input)")
            case .failure(.checksum): #expect(code.parsed.error == "checksum", "\(code.input)")
            case .failure(.mistyped): #expect(code.parsed.error == "mistyped", "\(code.input)")
            }
        }
    }

    @Test("the locator and wrap key derive, the sealed vectors seal and open, and a swapped locator does not")
    func test_sealing() throws {
        for entry in vectors.entries {
            let derived = try RecoveryCode.derive(data: entry.data)
            #expect(derived.locator == entry.locator)
            #expect(LibraryWire.hex(derived.wrapKey.withUnsafeBytes { Data($0) }) == entry.wrapKey)
            let nonce = try AES.GCM.Nonce(data: try #require(LibraryWire.fromHex(entry.nonce)))
            #expect(try RecoveryCode.seal(libraryKey: libraryKey, createdAt: 1_790_000_000_000,
                                          under: derived, nonce: nonce) == entry.sealed)
            #expect(RecoveryCode.open(entry.sealed, with: derived) == libraryKey)
        }
        let first = try RecoveryCode.derive(data: vectors.entries[0].data)
        #expect(RecoveryCode.open(vectors.swappedLocator.sealed, with: first) == nil)
    }

    @Test("a derivation past its time ends in the device error, and one in time derives (§3)")
    func test_deriveTimeout() async throws {
        let data = vectors.entries[0].data
        await #expect(throws: RecoveryKeeper.DeriveTimedOut.self) {
            try await RecoveryKeeper.timedDerive(data, op: "redeem", timeout: .zero)
        }
        let derived = try await RecoveryKeeper.timedDerive(data, op: "redeem")
        #expect(derived.locator == vectors.entries[0].locator)
        #expect(RecoveryKeeper.RedeemError.device.message
            == "This device couldn't open the code — try Den Web on a computer.")
    }

    @Test("recovery derivations share one process lane; cancellation leaves no waiter or worker behind")
    func test_deriveSerialization() async throws {
        let probe = HeldRecoveryDerivation()
        let first = Task {
            try await RecoveryKeeper.timedDerive("first", op: "make", derive: probe.derive)
        }
        await probe.waitForStart(1)

        let unrelated = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x7f, count: 32)))
        #expect(!unrelated.id.isEmpty, "ordinary library-key derivation must not wait for recovery Argon2")

        let cancelled = Task {
            try await RecoveryKeeper.timedDerive("cancelled", op: "make", derive: probe.derive)
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        let retry = Task {
            try await RecoveryKeeper.timedDerive("retry", op: "make", derive: probe.derive)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(probe.starts == 1)
        #expect(probe.maximumActive == 1)

        probe.release()
        _ = try await first.value
        await probe.waitForStart(2)
        #expect(probe.maximumActive == 1)
        probe.release()
        _ = try await retry.value

        #expect(probe.starts == 2, "the canceled waiter must never become a worker")
        #expect(probe.active == 0)
    }

    @Test("a throwing recovery derivation releases the process lane")
    func test_deriveSerializationAfterThrow() async throws {
        struct Expected: Error {}
        await #expect(throws: Expected.self) {
            try await RecoveryKeeper.timedDerive("failure", op: "make", derive: { _ in throw Expected() })
        }
        let derived = try await RecoveryKeeper.timedDerive("success", op: "make", derive: { _ in
            RecoveryCode.Derived(locator: String(repeating: "a", count: 32),
                                 wrapKey: SymmetricKey(data: Data(repeating: 0x42, count: 32)))
        })
        #expect(derived.locator == String(repeating: "a", count: 32))
    }

    // MARK: - a household: one row at den-edge, read and written compare-and-set by each device

    private func keeper(_ edge: FakeEdge, device: String, clock: Clock = Clock(), diagnostics: DenLog = .shared,
                        libraryID: String? = nil) -> (RecoveryKeeper, FakeRows) {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey))
        let rows = FakeRows(edge)
        let defaults = UserDefaults(suiteName: "recovery-\(UUID().uuidString)")!
        return (RecoveryKeeper(rows: rows, client: RecoveryClient(http: edge, baseURL: base, keys: keys),
                               libraryID: libraryID ?? keys.id, device: device, defaults: defaults,
                               now: { clock.now }, diagnostics: diagnostics), rows)
    }

    @Test("a refused recovery proof retains its outcome without disclosing authority identity")
    func refusedProofDiagnosticsAreContentFree() async throws {
        let edge = FakeEdge()
        edge.refuseList("refusal-code-sentinel")
        let osEquivalent = RingBufferSink(capacity: 10), diagnosticsRing = RingBufferSink(capacity: 10)
        let remoteEquivalent = RingBufferSink(capacity: 10)
        let diagnostics = DenLog(sinks: [osEquivalent, diagnosticsRing, remoteEquivalent], minLevel: .debug)
        let (keeper, _) = keeper(edge, device: "00000000000000a1", diagnostics: diagnostics,
                                 libraryID: "library-identity-sentinel")
        #expect(await keeper.reconcile() == nil)
        #expect(keeper.refused == "refusal-code-sentinel", "the caller still receives the typed refusal outcome")
        diagnostics.flush()
        let memberProof = try #require(edge.lastMemberProof())
        #expect(!memberProof.isEmpty)
        let forbidden = ["library-identity-sentinel", "refusal-code-sentinel", memberProof]
        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] {
            let output = sink.snapshot().map(\.message).joined(separator: "\n")
            #expect(output.contains("den-edge refused this device's library member proof (403)"))
            for value in forbidden { #expect(!output.contains(value)) }
        }
        let report = DiagnosticsBundle.build(appVersion: "1", denKitVersion: "1", engine: "test",
                                             events: diagnosticsRing.snapshot())
        for value in forbidden { #expect(!report.contains(value)) }
    }
    @Test("the entry is pending in the library before den-edge holds it, then goes live and opens the library")
    func test_make() async throws {
        let edge = FakeEdge()
        let (web, _) = keeper(edge, device: "00000000000000b2")
        let prepared = try await web.prepare(libraryKey: libraryKey)
        guard case .ok(let baseLive) = await web.begin(prepared) else { Issue.record("begin failed"); return }
        #expect(edge.stateAtFirstPost == .pending)
        #expect(await web.confirm(prepared, baseLive: baseLive) == .ok)
        #expect(edge.entries()[prepared.locator]?.state == .live)
        #expect(edge.listed().contains(prepared.locator))
        let redeemed = await RecoveryKeeper.redeem(prepared.code, http: edge, baseURL: base)
        #expect((try? redeemed.get()) == libraryKey)
    }

    @Test("a make abandoned after the POST — a crash — is nulled and deleted by the next launch's reconcile")
    func test_crash() async throws {
        let edge = FakeEdge()
        let (tv, _) = keeper(edge, device: "00000000000000a1")
        let prepared = try await tv.prepare(libraryKey: libraryKey)
        guard case .ok = await tv.begin(prepared) else { Issue.record("begin failed"); return }
        // The next launch: nothing is being made in it.
        await tv.abandonForTest(prepared.locator)
        let status = await tv.reconcile()
        #expect(status?.notices == ["Your recovery code setup didn't finish. The code you saw doesn't work; make a new one."])
        #expect(edge.entries()[prepared.locator] == nil)
        #expect(!edge.listed().contains(prepared.locator))
    }

    @Test("a make that loses to one confirmed meanwhile on another device ends its own entry")
    func test_losingMake() async throws {
        let edge = FakeEdge()
        edge.names = ["00000000000000a1": "Living room"]
        let (web, _) = keeper(edge, device: "00000000000000b2")
        let (tv, _) = keeper(edge, device: "00000000000000a1")
        let mine = try await web.prepare(libraryKey: libraryKey)
        let theirs = try await tv.prepare(libraryKey: libraryKey)
        guard case .ok(let a) = await web.begin(mine), case .ok(let b) = await tv.begin(theirs) else {
            Issue.record("begin failed"); return
        }
        #expect(await tv.confirm(theirs, baseLive: b) == .ok)
        #expect(await web.confirm(mine, baseLive: a)
                == .lost("This code wasn't saved — discard it, a code was just made on Living room."))
        #expect(edge.entries()[theirs.locator]?.state == .live)
        #expect(edge.entries()[mine.locator] == nil)
        #expect(!edge.listed().contains(mine.locator))
    }

    @Test("a live entry den-edge lost is posted again, unchanged; an unnamed listed one is deleted")
    func test_reconcile() async throws {
        let edge = FakeEdge()
        let (tv, _) = keeper(edge, device: "00000000000000a1")
        let id = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey)).id
        let live = String(repeating: "ab", count: 16)
        let stray = String(repeating: "cd", count: 16)
        let foreign = String(repeating: "ef", count: 16)
        try edge.seed([live: RecoveryEntry(state: .live, library: id, sealed: "AAAA", createdAt: 1, by: "00000000000000b2"),
                   foreign: RecoveryEntry(state: .live, library: String(repeating: "0", count: 32), sealed: "BBBB",
                                          createdAt: 1, by: "00000000000000b2")])
        edge.post(stray, sealed: "CCCC")
        let status = await tv.reconcile()
        #expect(status?.live?.locator == live)
        #expect(status?.live?.reposted == true)
        #expect(edge.listed() == [live])
        #expect(edge.entries()[foreign] == nil, "another library's entry is nulled")
    }

    @Test("a read-only library is reconciled at den-edge without a row write")
    func test_readOnly() async throws {
        let edge = FakeEdge()
        let (tv, rows) = keeper(edge, device: "00000000000000a1")
        rows.readOnly = true
        try edge.seed([String(repeating: "ef", count: 16): RecoveryEntry(state: .live, library: String(repeating: "0", count: 32),
                                                                   sealed: "B", createdAt: 1, by: "x")])
        let before = edge.seq()
        _ = await tv.reconcile()
        #expect(edge.seq() == before)
    }

    @Test("turning off ends the live entry; another device is told once")
    func test_turnOffNotice() async throws {
        let edge = FakeEdge()
        let (web, _) = keeper(edge, device: "00000000000000b2")
        let (tv, _) = keeper(edge, device: "00000000000000a1")
        let prepared = try await web.prepare(libraryKey: libraryKey)
        guard case .ok(let baseLive) = await web.begin(prepared) else { Issue.record("begin failed"); return }
        _ = await web.confirm(prepared, baseLive: baseLive)
        #expect(await tv.reconcile()?.notices == [])
        #expect(await web.turnOff())
        #expect(edge.listed().isEmpty)
        #expect(await tv.reconcile()?.notices == ["Your recovery code was turned off on another device."])
        #expect(await tv.reconcile()?.notices == [])
    }

    @Test("reconcile at launch runs at most once a day, and only a reconcile that succeeded uses up the day")
    func test_dueAtLaunch() {
        let clock = Clock()
        let (tv, _) = keeper(FakeEdge(), device: "00000000000000a1", clock: clock)
        #expect(tv.dueAtLaunch())
        #expect(tv.dueAtLaunch(), "nothing succeeded yet")
        tv.markReconciled()
        #expect(!tv.dueAtLaunch())
        clock.now += 24 * 60 * 60
        #expect(tv.dueAtLaunch())
    }

    /// The TV was off while another device replaced C1 with C2. When this pass can't read the log to its head — den-edge
    /// busy (a 503 on the bulk lane while `/recovery` answers), or a generation change met in the pull — acting on the
    /// stored row would delete C2 (the person's code) and post C1 (the replaced one) again. It must do nothing.
    @Test("a reconcile on a row it could not read to the head deletes, writes and posts nothing",
          arguments: ["busy", "generation"])
    func test_staleRowDoesNothing(_ read: String) async throws {
        let edge = FakeEdge()
        let id = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey)).id
        let c1 = String(repeating: "ab", count: 16)
        let c2 = String(repeating: "cd", count: 16)
        try edge.seed([c1: RecoveryEntry(state: .live, library: id, sealed: "AAAA", createdAt: 1, by: "b2")])
        let (tv, rows) = keeper(edge, device: "00000000000000a1")
        try edge.seed([c2: RecoveryEntry(state: .live, library: id, sealed: "CCCC", createdAt: 2, by: "b2")])
        edge.post(c2, sealed: "CCCC")
        rows.failRead(read)
        let before = edge.seq()
        #expect(await tv.reconcile() == nil)
        #expect(edge.listed() == [c2], "C2 not deleted, C1 not posted")
        #expect(edge.seq() == before, "no row write")
    }

    @Test("making a code waits on a library not yet on v4")
    func test_makingWaits() async throws {
        let edge = FakeEdge()
        let (tv, rows) = keeper(edge, device: "00000000000000a1")
        rows.readOnly = true
        let prepared = RecoveryKeeper.Prepared(code: "x", locator: String(repeating: "ab", count: 16), sealed: "AAAA",
                                               createdAt: 1)
        #expect(await tv.begin(prepared) == .waits)
        #expect(edge.seq() == 0 && edge.listed().isEmpty)
    }

    @Test("redeeming refuses a typo before any request, and says why a code doesn't open")
    func test_redeemErrors() async throws {
        let http = MockHTTPClient()
        #expect(await RecoveryKeeper.redeem("GEB2-LP9U-C63W-Q95U-NSLT-XMFA", http: http, baseURL: base) == .failure(.checksum))
        #expect(await RecoveryKeeper.redeem("GEB2", http: http, baseURL: base) == .failure(.mistyped))
        #expect(http.requestCount == 0)
        http.on("recovery/open", .json(#"{"error":"unknown_code"}"#, status: 404))
        #expect(await RecoveryKeeper.redeem(vectors.entries[0].code, http: http, baseURL: base) == .failure(.unknownCode))
        let moved = MockHTTPClient()
            .on("recovery/open", .json(#"{"sealed":"\#(vectors.entries[0].sealed)"}"#))
            .on("/changes", .json(#"{"error":"library_moved"}"#, status: 410))
        #expect(await RecoveryKeeper.redeem(vectors.entries[0].code, http: moved, baseURL: base) == .failure(.libraryMoved))
    }

    @Test("a cancelled redemption never opens the recovery locator")
    func test_cancelledRedeemDoesNotOpen() async {
        let http = MockHTTPClient()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await RecoveryKeeper.redeem(vectors.entries[0].code, http: http, baseURL: base)
        }
        #expect(await task.value == .failure(.cancelled))
        #expect(http.requestCount == 0)
        #expect(RecoveryKeeper.RedeemError.unreachable.message
            == "Couldn't reach Den. Check that this device is online.")
    }
}

private final class HeldRecoveryDerivation: @unchecked Sendable {
    private struct State { var active = 0; var maximumActive = 0; var starts = 0 }
    private let state = Mutex(State())
    private let permits = DispatchSemaphore(value: 0)
    private let startsStream: AsyncStream<Int>
    private let startsContinuation: AsyncStream<Int>.Continuation

    init() {
        (startsStream, startsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    var active: Int { state.withLock { $0.active } }
    var maximumActive: Int { state.withLock { $0.maximumActive } }
    var starts: Int { state.withLock { $0.starts } }

    func derive(_ data: String) throws -> RecoveryCode.Derived {
        let started = state.withLock { state in
            state.active += 1
            state.starts += 1
            state.maximumActive = max(state.maximumActive, state.active)
            return state.starts
        }
        startsContinuation.yield(started)
        permits.wait()
        state.withLock { $0.active -= 1 }
        let byte = UInt8(started)
        return RecoveryCode.Derived(locator: String(repeating: String(format: "%x", started), count: 32),
                                    wrapKey: SymmetricKey(data: Data(repeating: byte, count: 32)))
    }

    func release() { permits.signal() }

    func waitForStart(_ target: Int) async {
        if starts >= target { return }
        for await started in startsStream where started >= target { return }
    }
}

@MainActor
private final class Clock {
    var now = Date(timeIntervalSince1970: 1_790_000_000)
}

extension RecoveryKeeper {
    /// What a relaunch forgets: the locators this launch was making.
    func abandonForTest(_ locator: String) async {
        Self.forgetMaking(locator)
    }
}

/// den-edge for one library: its `set:recovery` row with compare-and-set, and its `/recovery` entries.
private final class FakeEdge: HTTPClient, @unchecked Sendable {
    private struct State {
        var row: SettingsRow?
        var seq = 0
        var listed: [String: String] = [:]
        var firstPostState: RecoveryEntry.State?
        var listRefusal: String?
        var lastMemberProof: String?
    }
    private let state = Mutex(State())
    var names: [String: String] = [:]

    func entries() -> [String: RecoveryEntry] { RecoveryEntry.entries(in: state.withLock { $0.row }) }
    func listed() -> Set<String> { Set(state.withLock { $0.listed.keys }) }
    func seq() -> Int { state.withLock { $0.seq } }
    func refuseList(_ code: String) { state.withLock { $0.listRefusal = code } }
    func lastMemberProof() -> String? { state.withLock { $0.lastMemberProof } }
    var stateAtFirstPost: RecoveryEntry.State? { state.withLock { $0.firstPostState } }
    func row() -> (SettingsRow?, Int) { state.withLock { ($0.row, $0.seq) } }

    func seed(_ entries: [String: RecoveryEntry]) throws {
        var row = SettingsRow(schema: 2, name: "recovery", values: [:])
        for (locator, entry) in entries {
            let json = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
            row.values[locator] = WireStamped(.string(json), at: WireStamp(t: 1, c: 0, d: "seed"))
        }
        state.withLock { s in
            s.row = row
            s.seq += 1
        }
    }

    func post(_ locator: String, sealed: String) { state.withLock { $0.listed[locator] = sealed } }

    func write(_ row: SettingsRow, basedOn seq: Int) -> Bool {
        state.withLock { s in
            guard s.seq == seq else { return false }
            s.seq += 1
            s.row = row
            return true
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let body = request.httpBody.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        func answer(_ status: Int, _ json: String) -> (Data, HTTPURLResponse) {
            (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if path.hasSuffix("/changes") { return answer(200, #"{"entries":[],"head":0,"more":false}"#) }
        if path.hasSuffix("/recovery/open") {
            guard let sealed = state.withLock({ $0.listed[body["locator"] ?? ""] }) else {
                return answer(404, #"{"error":"unknown_code"}"#)
            }
            return answer(200, #"{"sealed":"\#(sealed)"}"#)
        }
        switch request.httpMethod {
        case "GET":
            if let code = state.withLock({ state -> String? in
                state.lastMemberProof = request.value(forHTTPHeaderField: "x-den-library-member")
                return state.listRefusal
            }) {
                return answer(403, #"{"error":"\#(code)"}"#)
            }
            let entries = state.withLock { $0.listed.keys.map { #"{"locator":"\#($0)","createdAt":1,"opens":0,"lastOpenedAt":null}"# } }
            return answer(200, #"{"entries":[\#(entries.joined(separator: ","))]}"#)
        case "POST":
            let locator = body["locator"] ?? ""
            return state.withLock { s in
                if s.firstPostState == nil {
                    s.firstPostState = RecoveryEntry.entries(in: s.row)[locator]?.state
                }
                guard s.listed[locator] == nil else { return answer(409, #"{"error":"locator_taken"}"#) }
                s.listed[locator] = body["sealed"]
                return answer(201, #"{"createdAt":1}"#)
            }
        default:
            let had = state.withLock { $0.listed.removeValue(forKey: body["locator"] ?? "") != nil }
            return answer(200, #"{"deleted":\#(had)}"#)
        }
    }
}

/// One device's view of the library log: the row as it last read it, and compare-and-set writes to `FakeEdge`.
private final class FakeRows: RecoveryRows, @unchecked Sendable {
    private let edge: FakeEdge
    private let seen = Mutex<(SettingsRow?, Int)>((nil, 0))
    private let readOnlyFlag = Mutex(false)
    var readOnly: Bool {
        get { readOnlyFlag.withLock { $0 } }
        set { readOnlyFlag.withLock { $0 = newValue } }
    }

    init(_ edge: FakeEdge) {
        self.edge = edge
        seen.withLock { $0 = edge.row() }
    }

    func recoveryRow() async -> (row: SettingsRow?, seq: Int) { seen.withLock { ($0.0, $0.1) } }

    func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool {
        let written = edge.write(row, basedOn: seq)
        seen.withLock { $0 = edge.row() }
        return written
    }

    /// Why the next reads don't reach the head ("busy": a 503; "generation": a generation change met), or nil.
    private let failing = Mutex<String?>(nil)
    func failRead(_ why: String) { failing.withLock { $0 = why } }

    func pullToHead() async -> Bool {
        guard failing.withLock({ $0 }) == nil else { return false }
        seen.withLock { $0 = edge.row() }
        return true
    }
    func recoveryReadOnly() async -> Bool { readOnly }
    func deviceNames() async -> [String: String] { edge.names }
}
