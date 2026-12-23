@testable import DenKit
import DenLibraryClient
import CryptoKit
import Dispatch
import Foundation
import Synchronization
import SwiftUI
import Testing
@testable import Den

@MainActor
@Suite("Recovery code presentation")
struct RecoveryCodeModelTests {
    @Test("the real view lifecycle mapper owns every cleanup and resume route")
    func lifecycleMapping() {
        #expect(RecoveryCodePresentationLifecycle.screen(isPresented: false) == .end(.screen))
        #expect(RecoveryCodePresentationLifecycle.screen(isPresented: true) == .resume)
        #expect(RecoveryCodePresentationLifecycle.tab(settingsSelected: false) == .end(.tab))
        #expect(RecoveryCodePresentationLifecycle.tab(settingsSelected: true) == .resume)
        #expect(RecoveryCodePresentationLifecycle.scene(.background) == .end(.background))
        #expect(RecoveryCodePresentationLifecycle.scene(.active) == .resume)
        #expect(RecoveryCodePresentationLifecycle.scene(.inactive) == .ignore)
        #expect(RecoveryCodePresentationLifecycle.authorityReplacement == .replaceAuthority)

        var performed: [String] = []
        RecoveryCodePresentationLifecycle.authorityReplacement.perform(
            resume: { performed.append("resume") },
            end: { performed.append("end:\($0)") }
        )
        #expect(performed == ["end:authorityReplacement", "resume"])
    }

    @Test("every presentation loss abandons held creation once and a fresh attempt confirms")
    func heldCreationLifetime() async throws {
        for reason in RecoveryCodePresentationLifecycle.EndReason.allCases {
            let gate = RecoveryModelGate()
            let fixture = RecoveryModelFixture(beforeWrite: { attempt in
                if attempt == 1 { await gate.pause() }
            })

            fixture.model.make(fixture.app)
            await gate.started()
            #expect(fixture.model.phase == .making, "\(reason)")
            #expect(fixture.model.creationIsRunning, "\(reason)")

            fixture.model.leave(reason)
            #expect(fixture.model.phase == .idle, "\(reason)")
            #expect(fixture.model.prepared == nil, "\(reason)")
            #expect(!fixture.model.creationIsRunning, "\(reason)")

            await gate.open()
            await fixture.http.deletes.wait(for: 1)
            #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).isEmpty, "\(reason)")
            #expect(fixture.model.phase == .idle, "\(reason)")
            #expect(fixture.model.prepared == nil, "\(reason)")

            fixture.model.make(fixture.app)
            let retry = try #require(await fixture.nextDraft(afterPost: 2))
            fixture.model.typed = String(retry.code.suffix(4))
            await fixture.model.save(fixture.app)

            #expect(fixture.model.phase == .idle, "\(reason)")
            #expect(fixture.model.prepared == nil, "\(reason)")
            #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.live],
                    "\(reason)")
            #expect(fixture.keyInputs.count == 2, "one derivation input per explicit make, \(reason)")
            #expect(fixture.http.methods().filter { $0 == "POST" }.count == 2, "\(reason)")
            #expect(fixture.http.methods().filter { $0 == "DELETE" }.count == 1, "\(reason)")
        }
    }

    @Test("a creation canceled before derivation does no ceremony work and a fresh attempt succeeds")
    func heldDerivationLifetime() async throws {
        let gate = RecoveryModelGate()
        let fixture = RecoveryModelFixture(beforeKey: { await gate.pause() })

        fixture.model.make(fixture.app)
        await gate.started()
        fixture.model.leave(.screen)
        await gate.open()

        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.prepared == nil)
        #expect(!fixture.model.creationIsRunning)
        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).isEmpty)
        #expect(fixture.http.methods().isEmpty)

        fixture.model.make(fixture.app)
        let retry = try #require(await fixture.nextDraft(afterPost: 1))
        #expect(fixture.model.phase == .show)
        #expect(fixture.model.prepared === retry)
        #expect(fixture.keyInputs.count == 2)
        #expect(fixture.http.methods() == ["POST"])

        await fixture.model.cancel()
        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).isEmpty)
        #expect(fixture.http.methods() == ["POST", "DELETE"])
    }

    @Test("background and authority replacement serialize held derivations and publish only the retry")
    func heldDerivationRetryLifetime() async throws {
        for reason in [RecoveryCodePresentationLifecycle.EndReason.background, .authorityReplacement] {
            let derivation = HeldRecoveryModelDerivation()
            let fixture = RecoveryModelFixture(derive: derivation.derive)

            fixture.model.make(fixture.app)
            let firstStarted = await derivation.waitForStart(1)
            try #require(firstStarted, "creation stayed in \(fixture.model.phase)")
            fixture.model.leave(reason)
            fixture.model.make(fixture.app)

            try await Task.sleep(for: .milliseconds(30))
            #expect(derivation.starts == 1, "\(reason)")
            #expect(derivation.maximumActive == 1, "\(reason)")
            #expect(fixture.model.phase == .making, "\(reason)")
            #expect(fixture.model.prepared == nil, "\(reason)")

            derivation.release()
            let secondStarted = await derivation.waitForStart(2)
            try #require(secondStarted)
            #expect(fixture.model.phase == .making, "the stale code must not publish, \(reason)")
            #expect(fixture.model.prepared == nil, "\(reason)")
            #expect(fixture.http.methods().isEmpty, "stale cancellation must stop before ceremony work, \(reason)")
            #expect(derivation.maximumActive == 1, "\(reason)")

            derivation.release()
            let retry = try #require(await fixture.nextDraft(afterPost: 1))
            #expect(fixture.model.phase == .show, "\(reason)")
            #expect(fixture.model.prepared === retry, "\(reason)")
            #expect(derivation.starts == 2, "one worker per explicit make, \(reason)")
            #expect(derivation.active == 0, "\(reason)")
            #expect(!fixture.model.creationIsRunning, "\(reason)")

            await fixture.model.cancel()
            #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).isEmpty, "\(reason)")
            #expect(fixture.http.methods().filter { $0 == "POST" }.count == 1, "\(reason)")
            #expect(fixture.http.methods().filter { $0 == "DELETE" }.count == 1, "\(reason)")
        }
    }

    @Test("presentation loss before a confirmation commit preserves its committed outcome")
    func heldConfirmationBeforeCommit() async throws {
        let gate = RecoveryModelGate()
        let fixture = RecoveryModelFixture(beforeWrite: { attempt in
            if attempt == 2 { await gate.pause() }
        })
        let draft = try #require(await fixture.makeDraft())
        fixture.model.typed = String(draft.code.suffix(4))

        let saving = Task { await fixture.model.save(fixture.app) }
        await gate.started()
        fixture.model.leave(.background)
        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.prepared == nil)

        await gate.open()
        await saving.value

        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.live])
        #expect(fixture.http.methods() == ["POST"])
        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.prepared == nil)
        #expect(fixture.model.message == nil)
        #expect(fixture.keyInputs.count == 1)
    }

    @Test("presentation loss after the durable confirmation write cannot revoke it")
    func heldConfirmationAfterCommit() async throws {
        let gate = RecoveryModelGate()
        let fixture = RecoveryModelFixture(afterWrite: { attempt in
            if attempt == 2 { await gate.pause() }
        })
        let draft = try #require(await fixture.makeDraft())
        fixture.model.typed = String(draft.code.suffix(4))

        let saving = Task { await fixture.model.save(fixture.app) }
        await gate.started()
        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.live])
        fixture.model.leave(.screen)

        await gate.open()
        await saving.value

        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.live])
        #expect(fixture.http.methods() == ["POST"])
        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.prepared == nil)
        #expect(fixture.model.message == nil)
    }

    @Test("a failed held confirmation is cleaned once after presentation loss")
    func heldFailedConfirmation() async throws {
        let gate = RecoveryModelGate()
        let fixture = RecoveryModelFixture(
            refusesAttempt: { $0 == 2 },
            beforeWrite: { attempt in if attempt == 2 { await gate.pause() } }
        )
        let draft = try #require(await fixture.makeDraft())
        fixture.model.typed = String(draft.code.suffix(4))

        let saving = Task { await fixture.model.save(fixture.app) }
        await gate.started()
        fixture.model.leave(.tab)
        await gate.open()
        await saving.value
        await fixture.http.deletes.wait(for: 1)

        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).isEmpty)
        #expect(fixture.http.methods().filter { $0 == "DELETE" }.count == 1)
        #expect(fixture.rows.writeCount == 3)
        #expect(fixture.model.phase == .idle)
        #expect(fixture.model.prepared == nil)
        #expect(fixture.model.message == nil)
    }

    @Test("reversed creation completion cannot replace the new ceremony or its UI")
    func reversedCreationCompletion() async throws {
        let oldWrite = RecoveryModelGate()
        let fixture = RecoveryModelFixture(beforeWrite: { attempt in
            if attempt == 1 { await oldWrite.pause() }
        })

        fixture.model.make(fixture.app)
        await oldWrite.started()
        fixture.model.leave(.tab)
        fixture.model.make(fixture.app)
        let replacement = try #require(await fixture.nextDraft(afterPost: 1))
        fixture.model.typed = "KEEP"
        let replacementStatus = fixture.model.status

        await oldWrite.open()
        await fixture.http.deletes.wait(for: 1)

        #expect(fixture.model.prepared === replacement)
        #expect(fixture.model.phase == .show)
        #expect(fixture.model.typed == "KEEP")
        #expect(fixture.model.message == nil)
        #expect(fixture.model.status == replacementStatus)
        #expect(fixture.keyInputs.count == 2)
        #expect(fixture.http.methods().filter { $0 == "POST" }.count == 2)
        #expect(fixture.http.methods().filter { $0 == "DELETE" }.count == 1)
        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.pending])

        fixture.model.typed = String(replacement.code.suffix(4))
        await fixture.model.save(fixture.app)
        #expect(RecoveryEntry.entries(in: await fixture.rows.recoveryRow().row).values.map(\.state) == [.live])
    }

    @Test("confirmation cleanup classification preserves every settled outcome")
    func confirmationCleanupClassification() {
        #expect(!RecoveryCodeModel.abandonsAfterPresentationEnd(.confirmed))
        #expect(!RecoveryCodeModel.abandonsAfterPresentationEnd(.authorityLost))
        #expect(!RecoveryCodeModel.abandonsAfterPresentationEnd(.revocationFailed))
        #expect(!RecoveryCodeModel.abandonsAfterPresentationEnd(.lost("replaced")))
        #expect(RecoveryCodeModel.abandonsAfterPresentationEnd(.failed))
        #expect(RecoveryCodeModel.abandonsAfterPresentationEnd(.incorrectGroup))
    }
}

@MainActor
private final class RecoveryModelFixture {
    let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
    let rows: RecoveryModelRows
    let http: RecoveryModelHTTP
    let keyInputs = RecoveryModelCounter()
    let model: RecoveryCodeModel

    init(beforeKey: @escaping @Sendable () async -> Void = {},
         refusesAttempt: @escaping @Sendable (Int) -> Bool = { _ in false },
         beforeWrite: @escaping @Sendable (Int) async -> Void = { _ in },
         afterWrite: @escaping @Sendable (Int) async -> Void = { _ in },
         derive: @escaping @Sendable (String) throws -> RecoveryCode.Derived = RecoveryCode.derive) {
        rows = RecoveryModelRows(
            refusesAttempt: refusesAttempt, beforeWrite: beforeWrite, afterWrite: afterWrite
        )
        http = RecoveryModelHTTP()
        let keeper = RecoveryKeeper(
            rows: rows,
            client: RecoveryClient(http: http, baseURL: URL(string: "https://edge.test")!, keys: nil),
            libraryID: "library",
            device: "device",
            defaults: UserDefaults(suiteName: "recovery-model-\(UUID().uuidString)")!,
            derive: derive
        )
        let inputs = keyInputs
        let service = RecoveryCodeService(
            keeper: { keeper },
            libraryKey: {
                await beforeKey()
                inputs.increment()
                return Data(repeating: 0x42, count: 32)
            },
            authority: { "owner" }
        )
        model = RecoveryCodeModel(recovery: service)
    }

    func makeDraft() async -> RecoveryCodeService.Draft? {
        model.make(app)
        return await nextDraft(afterPost: 1)
    }

    func nextDraft(afterPost post: Int) async -> RecoveryCodeService.Draft? {
        await http.posts.wait(for: post)
        for _ in 0..<10_000 {
            if let draft = model.prepared { return draft }
            await Task.yield()
        }
        Issue.record("Recovery creation did not publish after its POST completed")
        return nil
    }
}

private final class HeldRecoveryModelDerivation: @unchecked Sendable {
    private struct State { var active = 0; var maximumActive = 0; var starts = 0 }
    private let state = Mutex(State())
    private let permits = DispatchSemaphore(value: 0)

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
        permits.wait()
        state.withLock { $0.active -= 1 }
        return RecoveryCode.Derived(
            locator: String(repeating: started == 1 ? "a" : "b", count: 32),
            wrapKey: SymmetricKey(data: Data(repeating: UInt8(started), count: 32))
        )
    }

    func release() { permits.signal() }

    func waitForStart(_ target: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if starts >= target { return true }
            await Task.yield()
        }
        return starts >= target
    }
}

private final class RecoveryModelRows: RecoveryRows, @unchecked Sendable {
    private struct State { var row: SettingsRow?; var sequence = 0; var writes = 0 }
    private let state = Mutex(State())
    private let refusesAttempt: @Sendable (Int) -> Bool
    private let beforeWrite: @Sendable (Int) async -> Void
    private let afterWrite: @Sendable (Int) async -> Void

    init(refusesAttempt: @escaping @Sendable (Int) -> Bool = { _ in false },
         beforeWrite: @escaping @Sendable (Int) async -> Void = { _ in },
         afterWrite: @escaping @Sendable (Int) async -> Void = { _ in }) {
        self.refusesAttempt = refusesAttempt
        self.beforeWrite = beforeWrite
        self.afterWrite = afterWrite
    }

    var writeCount: Int { state.withLock { $0.writes } }

    func recoveryRow() async -> (row: SettingsRow?, seq: Int) {
        state.withLock { ($0.row, $0.sequence) }
    }

    func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool {
        let attempt = state.withLock { state in
            state.writes += 1
            return state.writes
        }
        await beforeWrite(attempt)
        let wrote = state.withLock { state in
            guard !refusesAttempt(attempt), state.sequence == seq else { return false }
            state.row = row
            state.sequence += 1
            return true
        }
        if wrote { await afterWrite(attempt) }
        return wrote
    }

    func pullToHead() async -> Bool { true }
    func recoveryReadOnly() async -> Bool { false }
    func deviceNames() async -> [String: String] { [:] }
}

private actor RecoveryModelGate {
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

private final class RecoveryModelCounter: @unchecked Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}

private actor RecoveryModelAsyncCount {
    private var value = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func fire() {
        value += 1
        let ready = waiters.filter { $0.target <= value }
        waiters.removeAll { $0.target <= value }
        for waiter in ready { waiter.continuation.resume() }
    }

    func wait(for target: Int) async {
        guard value < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }
}

private final class RecoveryModelHTTP: HTTPClient, @unchecked Sendable {
    let posts = RecoveryModelAsyncCount()
    let deletes = RecoveryModelAsyncCount()
    private let seen = Mutex<[String]>([])

    func methods() -> [String] { seen.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        seen.withLock { $0.append(method) }
        if method == "POST" { await posts.fire() }
        if method == "DELETE" { await deletes.fire() }
        return (
            Data("{}".utf8),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }
}
