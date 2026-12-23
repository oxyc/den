@testable import DenLibraryClient
@testable import DenKit
import CryptoKit
import Dispatch
import Foundation
import Synchronization
import Testing

@MainActor
@Suite("Recovery code service")
struct RecoveryCodeServiceTests {
    @Test("confirmation groups normalize without retaining ceremony state")
    func groupNormalization() {
        #expect(RecoveryCodeService.normalizedGroup(" ab-cd \n") == "ABCD")
    }

    @Test("redemption keeps the key capability opaque until adoption")
    func opaqueRedemption() async {
        let expected = Data(repeating: 0x42, count: 32)
        let redemption = RecoveryCodeService.Redemption(key: expected)
        let result = await redemption.adopt { key in key == expected }
        #expect(result)
    }

    @Test("a profile switch abandons an unconfirmed draft")
    func profileSwitchAbandonsDraft() async throws {
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows()
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))

        authority.set("owner-b")
        #expect(await draft.confirm(lastGroup: String(draft.code.suffix(4))) == .authorityLost)
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
        #expect(http.methods() == ["POST", "DELETE"])
    }

    @Test("authority lost while making never returns a draft")
    func authorityLostWhileMaking() async {
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows()
        let http = RecoveryServiceHTTP(onPost: { authority.set(nil) })
        let service = makeService(rows: rows, http: http, authority: authority)

        guard case .unavailable = await service.make() else {
            Issue.record("A stale Owner ceremony was returned")
            return
        }
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
        #expect(http.methods() == ["POST", "DELETE"])
    }

    @Test("status does no recovery work after authority changes while acquiring the keeper")
    func authorityLostWhileLoadingStatus() async {
        let gate = RecoveryWriteGate()
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows()
        let http = RecoveryServiceHTTP()
        let keeper = makeKeeper(rows: rows, http: http)
        let service = RecoveryCodeService(
            keeper: {
                await gate.pause()
                return keeper
            },
            libraryKey: { Data(repeating: 0x42, count: 32) },
            authority: { authority.get() }
        )

        let status = Task { await service.status() }
        await gate.started()
        authority.set("owner-b")
        await gate.open()

        #expect(await status.value == nil)
        #expect(http.methods().isEmpty)
    }

    @Test("turn off does no recovery work after authority changes while acquiring the keeper")
    func authorityLostBeforeTurnOff() async {
        let gate = RecoveryWriteGate()
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows()
        let http = RecoveryServiceHTTP()
        let keeper = makeKeeper(rows: rows, http: http)
        let service = RecoveryCodeService(
            keeper: {
                await gate.pause()
                return keeper
            },
            libraryKey: { Data(repeating: 0x42, count: 32) },
            authority: { authority.get() }
        )

        let turnOff = Task { await service.turnOff() }
        await gate.started()
        authority.set(nil)
        await gate.open()

        #expect(!(await turnOff.value))
        #expect(http.methods().isEmpty)
    }

    @Test("turn off never reports success to a replaced authority")
    func authorityLostDuringTurnOff() async throws {
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(onWrite: { write in
            if write == 3 { authority.set(nil) }
        })
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))
        #expect(await draft.confirm(lastGroup: String(draft.code.suffix(4))) == .confirmed)

        #expect(!(await service.turnOff()))
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
    }

    @Test("authority lost during confirmation revokes the newly live code")
    func authorityLostDuringConfirmation() async throws {
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(onWrite: { write in
            if write == 2 { authority.set(nil) }
        })
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))

        #expect(await draft.confirm(lastGroup: String(draft.code.suffix(4))) == .authorityLost)
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
        #expect(http.methods() == ["POST", "DELETE"])
    }

    @Test("a refused durable revocation keeps the edge entry for consistent retry")
    func refusedRevocationDoesNotDeleteEdge() async throws {
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(
            onWrite: { write in if write == 2 { authority.set(nil) } },
            refusesAttempt: { $0 == 3 }
        )
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))

        #expect(await draft.confirm(lastGroup: String(draft.code.suffix(4))) == .revocationFailed)
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).values.first?.state == .live)
        #expect(http.methods() == ["POST"], "the edge entry must remain while its durable live row remains")
    }

    @Test("cancel during confirmation defers exact cleanup until promotion settles")
    func cancelDuringConfirmation() async throws {
        let gate = RecoveryWriteGate()
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(beforeWrite: { attempt in
            if attempt == 2 { await gate.pause() }
        })
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))

        let confirmation = Task { await draft.confirm(lastGroup: String(draft.code.suffix(4))) }
        await gate.started()
        await draft.cancel()
        await gate.open()

        #expect(await confirmation.value == .failed)
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
        #expect(http.methods() == ["POST", "DELETE"])
    }

    @Test("a held confirmation left to its commit owner remains live")
    func heldConfirmationRemainsCommitted() async throws {
        let gate = RecoveryWriteGate()
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(beforeWrite: { attempt in
            if attempt == 2 { await gate.pause() }
        })
        let http = RecoveryServiceHTTP()
        let service = makeService(rows: rows, http: http, authority: authority)
        let draft = try #require(await draft(from: service))

        let confirmation = Task { await draft.confirm(lastGroup: String(draft.code.suffix(4))) }
        await gate.started()
        await gate.open()

        #expect(await confirmation.value == .confirmed)
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).values.map(\.state) == [.live])
        #expect(http.methods() == ["POST"])
    }

    @Test("an invalidated held creation abandons only its result and a clean retry succeeds")
    func invalidatedHeldCreationAllowsRetry() async throws {
        let firstWrite = RecoveryWriteGate()
        let firstDeletion = RecoverySignal()
        let authority = RecoveryAuthority("owner-a")
        let rows = RecoveryServiceRows(beforeWrite: { attempt in
            if attempt == 1 { await firstWrite.pause() }
        })
        let http = RecoveryServiceHTTP(onDelete: {
            Task { await firstDeletion.fire() }
        })
        let service = makeService(rows: rows, http: http, authority: authority)
        let creation = service.creation()
        var published: [RecoveryCodeService.Draft] = []

        #expect(creation.start { result in
            if case .ready(let draft) = result { published.append(draft) }
        })
        await firstWrite.started()

        creation.invalidate()
        #expect(!creation.isRunning)

        let retryPublished = RecoverySignal()
        #expect(creation.start { result in
            if case .ready(let draft) = result {
                published.append(draft)
                Task { await retryPublished.fire() }
            }
        })
        await retryPublished.wait()
        let retry = try #require(published.first)
        #expect(!creation.isRunning)

        await firstWrite.open()
        await firstDeletion.wait()

        #expect(published.count == 1, "the invalidated creation must never publish its one-time code")
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).count == 1,
                "late cleanup must preserve the retry's distinct pending ceremony")

        await retry.cancel()
        #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty)
        #expect(http.methods().filter { $0 == "POST" }.count == 2)
        #expect(http.methods().filter { $0 == "DELETE" }.count == 2)
    }

    @Test("separate services serialize a canceled derivation and publish only the current creation")
    func crossServiceHeldDerivation() async throws {
        let derivation = HeldServiceDerivation()
        let firstRows = RecoveryServiceRows()
        let firstHTTP = RecoveryServiceHTTP()
        let first = makeService(
            rows: firstRows, http: firstHTTP, authority: RecoveryAuthority("owner-a"), derive: derivation.derive
        ).creation()
        var stalePublished = false

        #expect(first.start { result in
            if case .ready = result { stalePublished = true }
        })
        await derivation.waitForStart(1)
        first.invalidate()

        let retryRows = RecoveryServiceRows()
        let retryHTTP = RecoveryServiceHTTP()
        let retry = makeService(
            rows: retryRows, http: retryHTTP, authority: RecoveryAuthority("owner-b"), derive: derivation.derive
        ).creation()
        let retryPublished = RecoverySignal()
        var currentDraft: RecoveryCodeService.Draft?
        #expect(retry.start { result in
            if case .ready(let draft) = result {
                currentDraft = draft
                Task { await retryPublished.fire() }
            }
        })

        try await Task.sleep(for: .milliseconds(30))
        #expect(derivation.starts == 1)
        #expect(derivation.maximumActive == 1)
        #expect(currentDraft == nil)

        derivation.release()
        await derivation.waitForStart(2)
        #expect(!stalePublished, "the canceled presentation must not receive the late one-time code")
        #expect(RecoveryEntry.entries(in: await firstRows.recoveryRow().row).isEmpty)
        #expect(firstHTTP.methods().isEmpty, "cancellation before derivation settles must not begin a ceremony")
        #expect(derivation.maximumActive == 1)

        derivation.release()
        await retryPublished.wait()
        let draft = try #require(currentDraft)
        #expect(!retry.isRunning)
        #expect(derivation.starts == 2, "one worker per admitted presentation attempt")
        #expect(derivation.active == 0)

        await draft.cancel()
        #expect(RecoveryEntry.entries(in: await retryRows.recoveryRow().row).isEmpty)
        #expect(retryHTTP.methods() == ["POST", "DELETE"])
    }

    private func makeService(rows: RecoveryServiceRows, http: RecoveryServiceHTTP,
                             authority: RecoveryAuthority,
                             derive: @escaping @Sendable (String) throws -> RecoveryCode.Derived
                                 = RecoveryCode.derive) -> RecoveryCodeService {
        let keeper = makeKeeper(rows: rows, http: http, derive: derive)
        return RecoveryCodeService(
            keeper: { keeper },
            libraryKey: { Data(repeating: 0x42, count: 32) },
            authority: { authority.get() }
        )
    }

    private func makeKeeper(rows: RecoveryServiceRows, http: RecoveryServiceHTTP,
                            derive: @escaping @Sendable (String) throws -> RecoveryCode.Derived
                                = RecoveryCode.derive) -> RecoveryKeeper {
        RecoveryKeeper(
            rows: rows,
            client: RecoveryClient(http: http, baseURL: URL(string: "https://edge.test")!, keys: nil),
            libraryID: "library",
            device: "device",
            defaults: UserDefaults(suiteName: "recovery-service-\(UUID().uuidString)")!,
            derive: derive
        )
    }

    private func draft(from service: RecoveryCodeService) async -> RecoveryCodeService.Draft? {
        guard case .ready(let draft) = await service.make() else { return nil }
        return draft
    }
}

private final class HeldServiceDerivation: @unchecked Sendable {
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
        return RecoveryCode.Derived(
            locator: String(repeating: started == 1 ? "a" : "b", count: 32),
            wrapKey: SymmetricKey(data: Data(repeating: UInt8(started), count: 32))
        )
    }

    func release() { permits.signal() }

    func waitForStart(_ target: Int) async {
        if starts >= target { return }
        for await started in startsStream where started >= target { return }
    }
}

private final class RecoveryAuthority: @unchecked Sendable {
    private let value: Mutex<String?>

    init(_ value: String?) { self.value = Mutex(value) }
    func get() -> String? { value.withLock { $0 } }
    func set(_ value: String?) { self.value.withLock { $0 = value } }
}

private final class RecoveryServiceRows: RecoveryRows, @unchecked Sendable {
    private struct State { var row: SettingsRow?; var sequence = 0; var writes = 0 }
    private let state = Mutex(State())
    private let onWrite: @Sendable (Int) -> Void
    private let refusesAttempt: @Sendable (Int) -> Bool
    private let beforeWrite: @Sendable (Int) async -> Void

    init(onWrite: @escaping @Sendable (Int) -> Void = { _ in },
         refusesAttempt: @escaping @Sendable (Int) -> Bool = { _ in false },
         beforeWrite: @escaping @Sendable (Int) async -> Void = { _ in }) {
        self.onWrite = onWrite
        self.refusesAttempt = refusesAttempt
        self.beforeWrite = beforeWrite
    }

    func recoveryRow() async -> (row: SettingsRow?, seq: Int) {
        state.withLock { ($0.row, $0.sequence) }
    }

    func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool {
        let attempt = state.withLock { state in
            state.writes += 1
            return state.writes
        }
        await beforeWrite(attempt)
        let result = state.withLock { state -> (Bool, Int) in
            guard !refusesAttempt(attempt) else { return (false, attempt) }
            guard state.sequence == seq else { return (false, attempt) }
            state.row = row
            state.sequence += 1
            return (true, attempt)
        }
        guard result.0 else { return false }
        onWrite(result.1)
        return true
    }

    func pullToHead() async -> Bool { true }
    func recoveryReadOnly() async -> Bool { false }
    func deviceNames() async -> [String: String] { [:] }
}

private actor RecoveryWriteGate {
    private var didStart = false
    private var isOpen = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var openWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        didStart = true
        startWaiter?.resume()
        startWaiter = nil
        guard !isOpen else { return }
        await withCheckedContinuation { openWaiter = $0 }
    }

    func started() async {
        guard !didStart else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func open() {
        isOpen = true
        openWaiter?.resume()
        openWaiter = nil
    }
}

private actor RecoverySignal {
    private var didFire = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        didFire = true
        waiter?.resume()
        waiter = nil
    }

    func wait() async {
        guard !didFire else { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

private final class RecoveryServiceHTTP: HTTPClient, @unchecked Sendable {
    private let seen = Mutex<[String]>([])
    private let onPost: @Sendable () -> Void
    private let onDelete: @Sendable () -> Void

    init(onPost: @escaping @Sendable () -> Void = {},
         onDelete: @escaping @Sendable () -> Void = {}) {
        self.onPost = onPost
        self.onDelete = onDelete
    }

    func methods() -> [String] { seen.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        seen.withLock { $0.append(method) }
        if method == "POST" { onPost() }
        if method == "DELETE" { onDelete() }
        return (
            Data("{}".utf8),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }
}
