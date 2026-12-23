import DenKit
import Foundation
import Testing
@testable import Den

/// A single-use signal whose waiter suspends its task instead of blocking an async test thread. Signal remains
/// synchronous so a deliberately held SecureStore write can expose its exact ordering boundary.
private final class AsyncTestSignal: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Void, Never>)
        case signaled
    }

    private let lock = NSLock()
    private var state = State.pending

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumesImmediately = lock.withLock {
                switch state {
                case .pending:
                    state = .waiting(continuation)
                    return false
                case .signaled:
                    return true
                case .waiting:
                    preconditionFailure("AsyncTestSignal has one waiter")
                }
            }
            if resumesImmediately { continuation.resume() }
        }
    }

    func signal() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            switch state {
            case .pending:
                state = .signaled
                return nil
            case .waiting(let continuation):
                state = .signaled
                return continuation
            case .signaled:
                preconditionFailure("AsyncTestSignal can only be signaled once")
            }
        }
        continuation?.resume()
    }
}

final class ControlledSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SecretKey: String]
    private var refusals: [SecretKey: Int] = [:]
    private var writeAttempts: [SecretKey: Int] = [:]
    private var refusedAttempts: [SecretKey: Set<Int>] = [:]
    private var failedReads: Set<SecretKey> = []
    private var pausesNextAccessIDWrite = false
    private let accessIDPaused = AsyncTestSignal()
    private let resumeAccessID = DispatchSemaphore(value: 0)

    init(_ values: [SecretKey: String] = [:]) { self.values = values }

    func refuseNext(_ key: SecretKey, count: Int = 1) {
        lock.withLock { refusals[key, default: 0] += count }
    }

    func refuse(_ key: SecretKey, onAttempt attempt: Int) {
        lock.withLock { _ = refusedAttempts[key, default: []].insert(attempt) }
    }

    func failReads(for key: SecretKey) { lock.withLock { _ = failedReads.insert(key) } }

    var writeAttemptCount: Int { lock.withLock { writeAttempts.values.reduce(0, +) } }

    func pauseNextAccessIDWrite() { lock.withLock { pausesNextAccessIDWrite = true } }
    func waitForPausedAccessIDWrite() async { await accessIDPaused.wait() }
    func resumePausedAccessIDWrite() { resumeAccessID.signal() }

    func string(for key: SecretKey) -> String? { lock.withLock { values[key] } }

    func read(_ key: SecretKey) -> SecureRead {
        lock.withLock {
            if failedReads.contains(key) { return .failed }
            return values[key].map(SecureRead.value) ?? .missing
        }
    }

    func set(_ value: String?, for key: SecretKey) -> Bool {
        let (saved, pause) = lock.withLock {
            writeAttempts[key, default: 0] += 1
            if refusedAttempts[key]?.remove(writeAttempts[key] ?? 0) != nil { return (false, false) }
            if refusals[key, default: 0] > 0 {
                refusals[key, default: 0] -= 1
                return (false, false)
            }
            values[key] = value
            let pause = key == .cfAccessClientID && pausesNextAccessIDWrite
            pausesNextAccessIDWrite = pause ? false : pausesNextAccessIDWrite
            return (true, pause)
        }
        if pause {
            accessIDPaused.signal()
            resumeAccessID.wait()
        }
        return saved
    }

    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        lock.withLock {
            guard values[key] == nil else { return .present }
            values[key] = value
            return .inserted
        }
    }

    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        lock.withLock {
            guard values[key] == expected else { return .mismatch }
            values[key] = value
            return .replaced
        }
    }

    func removeAll() { lock.withLock { values.removeAll() } }
}

@MainActor
@Suite("Credential persistence refusal")
struct CredentialPersistenceTests {
    private struct SuccessHTTP: HTTPClient {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body = request.url?.host?.contains("themoviedb") == true
                ? #"{"page":1,"results":[],"total_pages":1,"total_results":0}"# : "{}"
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url ?? URL(string: "https://x")!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!)
        }
    }

    @Test("validated metadata keys remain retryable and do not reload when Keychain refuses replacement")
    func metadataKeyRefusalPreservesPriorValues() async {
        let secure = ControlledSecureStore([
            .tmdbAPIKey: "old-tmdb", .omdbAPIKey: "old-omdb", .doesTheDogDieKey: "old-warning",
        ])

        var tmdbReloaded = false
        secure.refuseNext(.tmdbAPIKey)
        let tmdb = TMDBKeyModel(http: SuccessHTTP(), secure: secure, current: "old-tmdb")
        tmdb.onSaved = { tmdbReloaded = true }
        tmdb.key = "new-tmdb"
        await save(tmdb)
        #expect(tmdb.phase == .invalid(
            "Den couldn’t save this key in Keychain. Your previous key is unchanged; try again."
        ))
        #expect(tmdb.key == "new-tmdb")
        #expect(!tmdbReloaded)
        #expect(secure.string(for: .tmdbAPIKey) == "old-tmdb")

        secure.refuseNext(.omdbAPIKey)
        let omdb = OMDbKeyModel(http: SuccessHTTP(), secure: secure, current: "old-omdb")
        omdb.key = "new-omdb"
        await save(omdb)
        guard case .invalid = omdb.phase else { Issue.record("OMDb falsely reported success"); return }
        #expect(omdb.key == "new-omdb")
        #expect(secure.string(for: .omdbAPIKey) == "old-omdb")

        secure.refuseNext(.doesTheDogDieKey)
        let warnings = ContentWarningsKeyModel(http: SuccessHTTP(), secure: secure, current: "old-warning")
        warnings.key = "new-warning"
        await save(warnings)
        guard case .invalid = warnings.phase else { Issue.record("warnings key falsely reported success"); return }
        #expect(warnings.key == "new-warning")
        #expect(secure.string(for: .doesTheDogDieKey) == "old-warning")
    }

    private func save(_ model: TMDBKeyModel) async {
        await withOwner(credential: .tmdb, fieldValue: model.key) { lease in
            await model.save(lease: lease)
        }
    }

    private func save(_ model: OMDbKeyModel) async {
        await withOwner(credential: .omdb, fieldValue: model.key) { lease in
            await model.save(lease: lease)
        }
    }

    private func save(_ model: ContentWarningsKeyModel) async {
        await withOwner(credential: .contentWarnings, fieldValue: model.key) { lease in
            await model.save(lease: lease)
        }
    }

    private func withOwner(credential: ValidatedKeySaveOwner.Credential, fieldValue: String,
                           operation: @escaping @MainActor (ValidatedKeySaveOwner.Lease) async -> Void) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let owner = ValidatedKeySaveOwner()
        owner.present()
        await owner.start(app: app, credential: credential, fieldValue: fieldValue, operation: operation)?.value
    }

    @Test("Access pair rolls back the first half, keeps input, retries, and reopens durably")
    func accessPairRollbackRetryAndReopen() {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        secure.refuseNext(.cfAccessClientSecret)
        let model = AccessTokenModel(secure: secure, clientID: "old-id", clientSecret: "old-secret")
        model.clientID = "new-id"
        model.clientSecret = "new-secret"

        model.save()

        guard case .failed = model.phase else { Issue.record("partial write falsely reported success"); return }
        #expect(model.clientID == "new-id")
        #expect(model.clientSecret == "new-secret")
        #expect(secure.string(for: .cfAccessClientID) == "old-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "old-secret")

        model.save()
        #expect(model.phase == .saved)
        let reopened = AccessTokenModel(
            secure: secure, clientID: secure.string(for: .cfAccessClientID) ?? "",
            clientSecret: secure.string(for: .cfAccessClientSecret) ?? ""
        )
        #expect(reopened.clientID == "new-id")
        #expect(reopened.clientSecret == "new-secret")
    }

    @Test("Access edit fails closed when the previous pair cannot be read")
    func accessReadFailureDoesNotReplace() {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        secure.failReads(for: .cfAccessClientID)
        let model = AccessTokenModel(secure: secure, clientID: "new-id", clientSecret: "new-secret")
        model.save()
        guard case .failed = model.phase else { Issue.record("unreadable pair falsely reported success"); return }
        #expect(secure.string(for: .cfAccessClientID) == "old-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "old-secret")
    }

    @Test("tvOS uses a complete user or household pair without touching the bundled fallback")
    func accessRuntimeStoredAuthority() {
        let secure = ControlledSecureStore([.cfAccessClientID: "stored-id", .cfAccessClientSecret: "stored-secret"])
        let pair = AppSecrets.accessCredentials(
            secure: secure, bundledID: "bundle-id", bundledSecret: "bundle-secret"
        )
        #expect(pair?.id == "stored-id")
        #expect(pair?.secret == "stored-secret")
        #expect(secure.writeAttemptCount == 0)
    }

    @Test("tvOS never combines a persisted half or failed read with the build", arguments: [
        [SecretKey.cfAccessClientID: "stored-id"], [.cfAccessClientSecret: "stored-secret"], [:],
    ] as [[SecretKey: String]])
    func accessRuntimeCompleteBundleFallback(_ values: [SecretKey: String]) {
        let secure = ControlledSecureStore(values)
        let pair = AppSecrets.accessCredentials(
            secure: secure, bundledID: "bundle-id", bundledSecret: "bundle-secret"
        )
        #expect(pair?.id == "bundle-id")
        #expect(pair?.secret == "bundle-secret")
        #expect(secure.writeAttemptCount == 0)
    }

    @Test("tvOS refuses incomplete authorities and treats bundle releases as complete pairs")
    func accessRuntimeBundleRotationAndRefusal() {
        let secure = ControlledSecureStore([.cfAccessClientID: "stored-half"])
        #expect(AppSecrets.accessCredentials(
            secure: secure, bundledID: "bundle-id", bundledSecret: ""
        ) == nil)

        let empty = ControlledSecureStore()
        let newer = AppSecrets.accessCredentials(
            secure: empty, bundledID: "new-id", bundledSecret: "new-secret"
        )
        let rolledBack = AppSecrets.accessCredentials(
            secure: empty, bundledID: "old-id", bundledSecret: "old-secret"
        )
        #expect(newer?.id == "new-id" && newer?.secret == "new-secret")
        #expect(rolledBack?.id == "old-id" && rolledBack?.secret == "old-secret")
        #expect(secure.writeAttemptCount == 0 && empty.writeAttemptCount == 0)
    }

    @Test("tvOS read failure cannot leak one stored member into the bundled pair", arguments: [
        SecretKey.cfAccessClientID, .cfAccessClientSecret,
    ])
    func accessRuntimeReadFailure(_ failing: SecretKey) {
        let secure = ControlledSecureStore([
            .cfAccessClientID: "stored-id", .cfAccessClientSecret: "stored-secret",
        ])
        secure.failReads(for: failing)
        let pair = AppSecrets.accessCredentials(
            secure: secure, bundledID: "bundle-id", bundledSecret: "bundle-secret"
        )
        #expect(pair?.id == "bundle-id" && pair?.secret == "bundle-secret")
        #expect(secure.writeAttemptCount == 0)
    }

    @Test("incoming metadata refusal is reported, remains at the log cursor, and retries durably")
    func incomingMetadataRefusalRetries() async {
        let secure = ControlledSecureStore([.tmdbAPIKey: "old-tmdb"])
        final class Box: @unchecked Sendable { var changes: [Set<String>] = [] }
        let box = Box()
        let defaults = UserDefaults(suiteName: "settings-credential-refusal-\(UUID())")!
        let bridge = SettingsLogBridge(defaults: defaults, secure: secure) { box.changes.append($0) }

        secure.refuseNext(.tmdbAPIKey)
        let first = await bridge.applyDurably(["keys": ["tmdb": .string("new-tmdb")]], stamps: [:])
        #expect(!first)
        #expect(secure.string(for: .tmdbAPIKey) == "old-tmdb")
        #expect(box.changes == [[SettingsLogBridge.credentialPersistenceFailure]])

        let retry = await bridge.applyDurably(["keys": ["tmdb": .string("new-tmdb")]], stamps: [:])
        #expect(retry)
        #expect(secure.string(for: .tmdbAPIKey) == "new-tmdb")
        #expect(box.changes.last == ["tmdb"])
    }

    @Test("incoming Access edits transact legacy split stamps and one-member updates")
    func incomingAccessCompatibilityAndRollback() async {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        final class Box: @unchecked Sendable { var changes = Set<String>() }
        let box = Box()
        let defaults = UserDefaults(suiteName: "settings-access-refusal-\(UUID())")!
        let bridge = SettingsLogBridge(defaults: defaults, secure: secure) { box.changes = $0 }
        let idStamp = WireStamp(t: 1, c: 0, d: "aaaaaaaaaaaaaaaa")
        let secretStamp = WireStamp(t: 2, c: 0, d: "aaaaaaaaaaaaaaaa")

        secure.refuseNext(.cfAccessClientSecret)
        let refused = await bridge.applyDurably(
            ["keys": ["cfAccessId": .string("new-id"), "cfAccessSecret": .string("new-secret")]],
            stamps: ["keys": ["cfAccessId": idStamp, "cfAccessSecret": secretStamp]]
        )
        #expect(!refused)
        #expect(secure.string(for: .cfAccessClientID) == "old-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "old-secret")
        #expect(box.changes == [SettingsLogBridge.credentialPersistenceFailure])

        #expect(await bridge.applyDurably(
            ["keys": ["cfAccessId": .string("new-id"), "cfAccessSecret": .string("new-secret")]], stamps: [:]
        ))
        #expect(secure.string(for: .cfAccessClientID) == "new-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "new-secret")

        #expect(await bridge.applyDurably(["keys": ["cfAccessId": .string("newer-id")]], stamps: [:]))
        #expect(secure.string(for: .cfAccessClientID) == "newer-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "new-secret")
    }

    @Test("incoming Access rollback refusal has a distinct privacy-safe recovery state")
    func incomingAccessRollbackRefusal() async {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        final class Box: @unchecked Sendable { var changes = Set<String>() }
        let box = Box()
        let defaults = UserDefaults(suiteName: "settings-access-rollback-\(UUID())")!
        let bridge = SettingsLogBridge(defaults: defaults, secure: secure) { box.changes = $0 }
        secure.refuse(.cfAccessClientID, onAttempt: 2)
        secure.refuse(.cfAccessClientSecret, onAttempt: 1)

        let saved = await bridge.applyDurably(
            ["keys": ["cfAccessId": .string("new-id"), "cfAccessSecret": .string("new-secret")]], stamps: [:]
        )

        #expect(!saved)
        #expect(secure.string(for: .cfAccessClientID) == "new-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "old-secret")
        #expect(box.changes == [SettingsLogBridge.credentialRollbackFailure])
        #expect(!SettingsLogBridge.credentialRollbackNotice.contains("new-id"))
        #expect(!SettingsLogBridge.credentialRollbackNotice.contains("old-secret"))
    }

    @Test("a malformed present Access member refuses the complete edit while a missing legacy member remains compatible")
    func malformedAccessMemberFailsClosed() async {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        let bridge = SettingsLogBridge(
            defaults: UserDefaults(suiteName: "settings-access-malformed-\(UUID())")!, secure: secure
        ) { _ in }

        #expect(!(await bridge.applyDurably(
            ["keys": ["cfAccessId": .int(1), "cfAccessSecret": .string("new-secret")]], stamps: [:]
        )))
        #expect(secure.string(for: .cfAccessClientID) == "old-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "old-secret")

        #expect(await bridge.applyDurably(["keys": ["cfAccessSecret": .string("legacy-secret")]], stamps: [:]))
        #expect(secure.string(for: .cfAccessClientID) == "old-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "legacy-secret")
    }

    @Test("concurrent Access writers serialize the complete rollback before the next pair mutation")
    func concurrentAccessWritersSerializeRollback() async {
        let secure = ControlledSecureStore([.cfAccessClientID: "old-id", .cfAccessClientSecret: "old-secret"])
        secure.refuseNext(.cfAccessClientSecret)
        secure.pauseNextAccessIDWrite()
        let incoming = Task.detached {
            AccessCredentialMutation.apply(
                to: secure, id: .set("remote-id"), secret: .set("remote-secret")
            )
        }
        await secure.waitForPausedAccessIDWrite()
        let contenderStarted = AsyncTestSignal()
        let editor = Task.detached {
            contenderStarted.signal()
            return AccessCredentialMutation.apply(
                to: secure, id: .set("editor-id"), secret: .set("editor-secret")
            )
        }
        await contenderStarted.wait()
        secure.resumePausedAccessIDWrite()

        #expect(await incoming.value == .writeFailed)
        #expect(await editor.value == .saved(changedID: true, changedSecret: true))
        #expect(secure.string(for: .cfAccessClientID) == "editor-id")
        #expect(secure.string(for: .cfAccessClientSecret) == "editor-secret")
    }
}
