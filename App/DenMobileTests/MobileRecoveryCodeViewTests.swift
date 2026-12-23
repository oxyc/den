@testable import Den
@testable import DenKit
import CryptoKit
import DenLibraryClient
import Dispatch
import Foundation
import Synchronization
import SwiftUI
import Testing

@Suite("Mobile recovery code lifetime")
@MainActor
struct MobileRecoveryCodeViewTests {
    @Test("backgrounding ends an unconfirmed draft")
    func backgroundLifetime() {
        #expect(MobileRecoveryCodeView.endsDraft(for: .background))
        #expect(!MobileRecoveryCodeView.endsDraft(for: .active))
        #expect(!MobileRecoveryCodeView.endsDraft(for: .inactive))
    }

    @Test("a profile or authority generation change ends an unconfirmed draft")
    func authorityLifetime() {
        #expect(MobileRecoveryCodeView.endsDraft(
            previousAuthorizationID: "session-4:profile-owner",
            currentAuthorizationID: "session-5:profile-owner"
        ))
        #expect(MobileRecoveryCodeView.endsDraft(
            previousAuthorizationID: "session-4:profile-owner",
            currentAuthorizationID: "session-4:profile-kid"
        ))
        #expect(!MobileRecoveryCodeView.endsDraft(
            previousAuthorizationID: "session-4:profile-owner",
            currentAuthorizationID: "session-4:profile-owner"
        ))
    }

    @Test("background during confirmation preserves a committed code and ends only a still-pending ceremony")
    func confirmationLifetime() {
        #expect(!MobileRecoveryCodeView.abandonsAfterPresentationEnd(.confirmed))
        #expect(!MobileRecoveryCodeView.abandonsAfterPresentationEnd(.authorityLost))
        #expect(!MobileRecoveryCodeView.abandonsAfterPresentationEnd(.revocationFailed))
        #expect(!MobileRecoveryCodeView.abandonsAfterPresentationEnd(.lost("replaced")))
        #expect(MobileRecoveryCodeView.abandonsAfterPresentationEnd(.failed))
        #expect(MobileRecoveryCodeView.abandonsAfterPresentationEnd(.incorrectGroup))
    }

    @Test("backgrounding discards recovery redemption input and opened-key confirmation")
    func redemptionLifetime() {
        #expect(MobileRecoveryRedeemView.endsSensitiveState(for: .background))
        #expect(!MobileRecoveryRedeemView.endsSensitiveState(for: .active))
        #expect(!MobileRecoveryRedeemView.endsSensitiveState(for: .inactive))
    }

    // The two lifecycle routes run the complete held worker, cleanup, retry, and publication contract.
    @Test("background and profile replacement serialize a held derivation and fence its code")
    // swiftlint:disable:next function_body_length
    func heldDerivationLifetime() async throws {
        for lifetime in MobileRecoveryLifetime.allCases {
            let derivation = HeldMobileRecoveryDerivation()
            let rows = MobileRecoveryRows()
            let http = MobileRecoveryHTTP()
            let keeper = RecoveryKeeper(
                rows: rows,
                client: RecoveryClient(http: http, baseURL: URL(string: "https://edge.test")!, keys: nil),
                libraryID: "library",
                device: "device",
                defaults: UserDefaults(suiteName: "mobile-recovery-\(UUID().uuidString)")!,
                derive: derivation.derive
            )
            let service = RecoveryCodeService(
                keeper: { keeper },
                libraryKey: { Data(repeating: 0x42, count: 32) },
                authority: { "owner" }
            )
            let owner = MobileRecoveryCreationOwner(service: service)
            var published: [RecoveryCodeService.Draft] = []
            let currentPublished = MobileRecoveryCount()

            #expect(owner.start { result in
                if case .ready(let draft) = result { published.append(draft) }
            })
            await derivation.waitForStart(1)
            switch lifetime {
            case .background:
                #expect(owner.endPresentation(for: .background) == true)
            case .profileReplacement:
                #expect(owner.replaceAuthority(previous: "owner-a", current: "owner-b") == true)
            }
            #expect(!owner.isRunning)

            #expect(owner.start { result in
                if case .ready(let draft) = result {
                    published.append(draft)
                    Task { await currentPublished.fire() }
                }
            })
            try await Task.sleep(for: .milliseconds(30))
            #expect(derivation.starts == 1, "\(lifetime)")
            #expect(derivation.maximumActive == 1, "\(lifetime)")
            #expect(published.isEmpty, "\(lifetime)")

            derivation.release()
            await derivation.waitForStart(2)
            #expect(published.isEmpty, "the stale presentation cannot expose its code, \(lifetime)")
            #expect(http.methods().isEmpty, "stale cancellation must stop before ceremony work, \(lifetime)")
            #expect(derivation.maximumActive == 1, "\(lifetime)")

            derivation.release()
            await currentPublished.wait(for: 1)
            let draft = try #require(published.first)
            #expect(published.count == 1, "\(lifetime)")
            #expect(derivation.starts == 2, "one worker per admitted presentation, \(lifetime)")
            #expect(derivation.active == 0, "\(lifetime)")
            #expect(!owner.isRunning, "\(lifetime)")

            await draft.cancel()
            #expect(RecoveryEntry.entries(in: await rows.recoveryRow().row).isEmpty, "\(lifetime)")
            #expect(http.methods().filter { $0 == "POST" }.count == 1, "\(lifetime)")
            #expect(http.methods().filter { $0 == "DELETE" }.count == 1, "\(lifetime)")
        }
    }
}

private enum MobileRecoveryLifetime: CaseIterable { case background, profileReplacement }

private final class HeldMobileRecoveryDerivation: @unchecked Sendable {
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

private final class MobileRecoveryRows: RecoveryRows, @unchecked Sendable {
    private struct State { var row: SettingsRow?; var sequence = 0 }
    private let state = Mutex(State())

    func recoveryRow() async -> (row: SettingsRow?, seq: Int) {
        state.withLock { ($0.row, $0.sequence) }
    }

    func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool {
        state.withLock { state in
            guard state.sequence == seq else { return false }
            state.row = row
            state.sequence += 1
            return true
        }
    }

    func pullToHead() async -> Bool { true }
    func recoveryReadOnly() async -> Bool { false }
    func deviceNames() async -> [String: String] { [:] }
}

private actor MobileRecoveryCount {
    private var value = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fire() {
        value += 1
        let ready = waiters.filter { $0.0 <= value }
        waiters.removeAll { $0.0 <= value }
        for waiter in ready { waiter.1.resume() }
    }

    func wait(for target: Int) async {
        guard value < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }
}

private final class MobileRecoveryHTTP: HTTPClient, @unchecked Sendable {
    private let seen = Mutex<[String]>([])

    func methods() -> [String] { seen.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        seen.withLock { $0.append(method) }
        return (
            Data("{}".utf8),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }
}
