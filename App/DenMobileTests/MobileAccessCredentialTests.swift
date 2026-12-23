import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

@Suite("Mobile Access credential bootstrap")
struct MobileAccessCredentialTests {
    private final class Store: SecureStore, @unchecked Sendable {
        struct State {
            var values: [SecretKey: String]
            var failedReads: Set<SecretKey> = []
            var reads: [SecretKey] = []
            var writes = 0
        }

        private let state: Mutex<State>
        let coordinationNamespace = "mobile-access-tests"

        init(_ values: [SecretKey: String] = [:], failedReads: Set<SecretKey> = []) {
            state = Mutex(State(values: values, failedReads: failedReads))
        }

        func string(for key: SecretKey) -> String? {
            guard case .value(let value) = read(key) else { return nil }
            return value
        }

        func read(_ key: SecretKey) -> SecureRead {
            state.withLock { state in
                state.reads.append(key)
                if state.failedReads.contains(key) { return .failed }
                return state.values[key].map(SecureRead.value) ?? .missing
            }
        }

        func set(_ value: String?, for key: SecretKey) -> Bool {
            state.withLock { state in
                state.writes += 1
                state.values[key] = value
            }
            return false
        }

        func removeAll() {}

        var readKeys: [SecretKey] { state.withLock { $0.reads } }
        var writeCount: Int { state.withLock { $0.writes } }
    }

    private let old: [SecretKey: String] = [
        .cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret",
    ]

    @Test("a complete current bundle is one authority and performs no Keychain work")
    func completeBundle() {
        let store = Store(old)
        #expect(MobileAccessCredentials.resolve(
            secure: store, bundledID: "new-id", bundledSecret: "new-secret"
        ) == .available(MobileAccessCredentials(id: "new-id", secret: "new-secret"), source: .bundle))
        #expect(store.readKeys.isEmpty)
        #expect(store.writeCount == 0)
    }

    @Test("bundle rotation and app rollback each use only that installed release's complete pair")
    func bundleRotation() {
        let store = Store(old)
        let newer = MobileAccessCredentials.resolve(
            secure: store, bundledID: "new-id", bundledSecret: "new-secret"
        )
        let rolledBack = MobileAccessCredentials.resolve(
            secure: store, bundledID: "older-id", bundledSecret: "older-secret"
        )
        #expect(newer == .available(MobileAccessCredentials(id: "new-id", secret: "new-secret"), source: .bundle))
        #expect(rolledBack == .available(
            MobileAccessCredentials(id: "older-id", secret: "older-secret"), source: .bundle
        ))
        #expect(store.readKeys.isEmpty && store.writeCount == 0)
    }

    @Test("an unexpanded bundle accepts one complete legacy snapshot and relaunch repeats no writes")
    func legacyPairAndRelaunch() {
        let store = Store(old)
        let expected = MobileAccessCredentials.Resolution.available(
            MobileAccessCredentials(id: "old-id", secret: "old-secret"), source: .legacyKeychain
        )
        #expect(MobileAccessCredentials.resolve(secure: store, bundledID: "", bundledSecret: "") == expected)
        #expect(MobileAccessCredentials.resolve(secure: store, bundledID: "", bundledSecret: "") == expected)
        #expect(store.readKeys == [
            .cfAccessClientID, .cfAccessClientSecret, .cfAccessClientID, .cfAccessClientSecret,
        ])
        #expect(store.writeCount == 0)
    }

    @Test("missing and either persisted half never manufacture a mixed pair", arguments: [
        [:], [.cfAccessClientID: "old-id"], [.cfAccessClientSecret: "old-secret"],
    ] as [[SecretKey: String]])
    func incompleteLegacy(_ values: [SecretKey: String]) {
        let store = Store(values)
        #expect(MobileAccessCredentials.resolve(
            secure: store, bundledID: "bundle-id", bundledSecret: ""
        ) == .unavailable(.absentOrIncomplete))
        #expect(store.readKeys == [.cfAccessClientID, .cfAccessClientSecret])
        #expect(store.writeCount == 0)
    }

    @Test("either failed read refuses the whole fallback without identifying a member", arguments: [
        SecretKey.cfAccessClientID, .cfAccessClientSecret,
    ])
    func failedRead(_ failing: SecretKey) {
        let store = Store(old, failedReads: [failing])
        #expect(MobileAccessCredentials.resolve(
            secure: store, bundledID: "", bundledSecret: ""
        ) == .unavailable(.keychainReadFailed))
        #expect(store.readKeys == [.cfAccessClientID, .cfAccessClientSecret])
        #expect(store.writeCount == 0)
    }

    @Test("empty legacy members are not credentials")
    func emptyLegacyMember() {
        let store = Store([.cfAccessClientID: "old-id", .cfAccessClientSecret: ""])
        #expect(MobileAccessCredentials.resolve(
            secure: store, bundledID: "", bundledSecret: ""
        ) == .unavailable(.absentOrIncomplete))
        #expect(store.writeCount == 0)
    }
}
