import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Validated Settings key save authority", .serialized)
struct ValidatedKeySaveAuthorityTests {
    @Test("departure fences a cancellation-ignoring validation", arguments: KeyProvider.allCases)
    func departure(provider: KeyProvider) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let http = HeldKeyHTTP()
        let secure = InMemorySecureStore()
        let driver = provider.driver(http: http, secure: secure)
        let owner = ValidatedKeySaveOwner()
        owner.present()

        driver.key = "departed"
        let task = driver.start(owner, app)
        await http.waitUntilRequested("departed")
        owner.invalidate()
        driver.retire()
        await http.complete("departed", body: provider.successBody)
        await task?.value

        #expect(secure.string(for: provider.secretKey) == nil)
        #expect(driver.reloads == 0)
        #expect(driver.phase == .idle)
    }

    @Test("Owner to Kid replacement fences a cancellation-ignoring validation", arguments: KeyProvider.allCases)
    func profileReplacement(provider: KeyProvider) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let http = HeldKeyHTTP()
        let secure = InMemorySecureStore()
        let driver = provider.driver(http: http, secure: secure)
        let owner = ValidatedKeySaveOwner()
        owner.present()

        driver.key = "old-owner"
        let task = driver.start(owner, app)
        await http.waitUntilRequested("old-owner")
        app.household.activate(Self.profile("replacement-kid", mode: .kid))
        await http.complete("old-owner", body: provider.successBody)
        await task?.value

        #expect(secure.string(for: provider.secretKey) == nil)
        #expect(driver.reloads == 0)
        #expect(driver.phase != .valid)
    }

    @Test("background Owner replacement fences old work and the mounted route saves again",
          arguments: KeyProvider.allCases)
    func ownerSessionReplacement(provider: KeyProvider) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let http = HeldKeyHTTP()
        let secure = InMemorySecureStore()
        let driver = provider.driver(http: http, secure: secure)
        let owner = ValidatedKeySaveOwner()
        owner.present()

        driver.key = "retired-owner"
        let task = driver.start(owner, app)
        await http.waitUntilRequested("retired-owner")
        app.household.activate(Self.profile("replacement-owner", mode: .owner))
        owner.runtimeChanged()
        driver.retire()
        await http.complete("retired-owner", body: provider.successBody)
        await task?.value

        #expect(secure.string(for: provider.secretKey) == nil)
        #expect(driver.reloads == 0)
        #expect(driver.phase == .idle)

        driver.key = "replacement-owner"
        let replacement = driver.start(owner, app)
        await http.waitUntilRequested("replacement-owner")
        await http.complete("replacement-owner", body: provider.successBody)
        await replacement?.value

        #expect(secure.string(for: provider.secretKey) == "replacement-owner")
        #expect(driver.reloads == 1)
        #expect(driver.phase == .valid)
    }

    @Test("a refused save retries after route reopen and reads back durably", arguments: KeyProvider.allCases)
    func refusalRetryAndReopen(provider: KeyProvider) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let http = HeldKeyHTTP()
        let secure = ControlledSecureStore([provider.secretKey: "previous"])
        secure.refuseNext(provider.secretKey)
        let driver = provider.driver(http: http, secure: secure, current: "previous")
        let owner = ValidatedKeySaveOwner()
        owner.present()

        driver.key = "replacement"
        let refused = driver.start(owner, app)
        await http.waitUntilRequested("replacement")
        await http.complete("replacement", body: provider.successBody)
        await refused?.value

        #expect(secure.string(for: provider.secretKey) == "previous")
        #expect(driver.reloads == 0)
        #expect(driver.phase == .invalid)

        owner.invalidate()
        driver.retire()
        owner.present()
        let retry = driver.start(owner, app)
        await http.waitUntilRequested("replacement")
        await http.complete("replacement", body: provider.successBody)
        await retry?.value

        #expect(secure.string(for: provider.secretKey) == "replacement")
        #expect(driver.reloads == 1)
        #expect(driver.phase == .valid)
        let reopened = provider.driver(http: http, secure: secure, current: "replacement")
        #expect(reopened.key == "replacement")
    }

    @Test("backwards A to B completion commits and reloads only B", arguments: KeyProvider.allCases)
    func overlappingAttempts(provider: KeyProvider) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let http = HeldKeyHTTP()
        let secure = InMemorySecureStore()
        let driver = provider.driver(http: http, secure: secure)
        let owner = ValidatedKeySaveOwner()
        owner.present()

        driver.key = "A"
        let first = driver.start(owner, app)
        await http.waitUntilRequested("A")

        owner.inputChanged()
        driver.retire()
        driver.key = "B"
        let second = driver.start(owner, app)
        await http.waitUntilRequested("B")

        await http.complete("B", body: provider.successBody)
        await second?.value
        await http.complete("A", body: provider.successBody)
        await first?.value

        #expect(secure.string(for: provider.secretKey) == "B")
        #expect(driver.reloads == 1)
        #expect(driver.phase == .valid)
    }

    private static func profile(_ identity: String, mode: ProfileMode) -> ProfileSession {
        let trackers = WatchSync([])
        return ProfileSession(
            identity: ProfileIdentity(rawValue: identity), mode: mode,
            store: ExistingProfileStore(
                library: LibraryModel(store: InMemoryLibraryStore()),
                episodeProgress: EpisodeProgressStore(
                    defaults: UserDefaults(suiteName: "validated-key-\(UUID().uuidString)")!),
                watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
            ),
            preferences: UserPreferences(
                defaults: UserDefaults(suiteName: "validated-key-prefs-\(UUID().uuidString)")!)
        )
    }
}

@MainActor
final class KeyDriver {
    enum Phase: Equatable { case idle, validating, valid, invalid }

    private let getKey: () -> String
    private let setKey: (String) -> Void
    private let getPhase: () -> Phase
    private let getReloads: () -> Int
    let start: (ValidatedKeySaveOwner, AppModel) -> Task<Void, Never>?
    let retire: () -> Void

    init(getKey: @escaping () -> String, setKey: @escaping (String) -> Void,
         getPhase: @escaping () -> Phase, getReloads: @escaping () -> Int,
         start: @escaping (ValidatedKeySaveOwner, AppModel) -> Task<Void, Never>?,
         retire: @escaping () -> Void) {
        self.getKey = getKey
        self.setKey = setKey
        self.getPhase = getPhase
        self.getReloads = getReloads
        self.start = start
        self.retire = retire
    }

    var key: String {
        get { getKey() }
        set { setKey(newValue) }
    }
    var phase: Phase { getPhase() }
    var reloads: Int { getReloads() }
}

enum KeyProvider: CaseIterable, CustomTestStringConvertible {
    case tmdb
    case omdb
    case contentWarnings

    var testDescription: String {
        switch self {
        case .tmdb: "TMDB"
        case .omdb: "OMDb"
        case .contentWarnings: "Content Warnings"
        }
    }

    var secretKey: SecretKey {
        switch self {
        case .tmdb: .tmdbAPIKey
        case .omdb: .omdbAPIKey
        case .contentWarnings: .doesTheDogDieKey
        }
    }

    var successBody: String {
        switch self {
        case .tmdb: #"{"page":1,"results":[],"total_pages":1,"total_results":0}"#
        case .omdb, .contentWarnings: "{}"
        }
    }

    @MainActor
    func driver(http: any HTTPClient, secure: any SecureStore, current: String = "") -> KeyDriver {
        switch self {
        case .tmdb: tmdbDriver(http: http, secure: secure, current: current)
        case .omdb: omdbDriver(http: http, secure: secure, current: current)
        case .contentWarnings: contentWarningsDriver(http: http, secure: secure, current: current)
        }
    }

    @MainActor
    private func tmdbDriver(http: any HTTPClient, secure: any SecureStore, current: String) -> KeyDriver {
        let model = TMDBKeyModel(http: http, secure: secure, current: current)
        let reloads = ReloadCounter()
        model.onSaved = { reloads.value += 1 }
        return KeyDriver(getKey: { model.key }, setKey: { model.key = $0 }, getPhase: {
            switch model.phase {
            case .idle: .idle
            case .validating: .validating
            case .valid: .valid
            case .invalid: .invalid
            }
        }, getReloads: { reloads.value }, start: { owner, app in
            owner.start(app: app, credential: .tmdb, fieldValue: model.key) { lease in
                await model.save(lease: lease)
            }
        }, retire: { model.retireAttempt() })
    }

    @MainActor
    private func omdbDriver(http: any HTTPClient, secure: any SecureStore, current: String) -> KeyDriver {
        let model = OMDbKeyModel(http: http, secure: secure, current: current)
        let reloads = ReloadCounter()
        model.onSaved = { reloads.value += 1 }
        return KeyDriver(getKey: { model.key }, setKey: { model.key = $0 }, getPhase: {
            switch model.phase {
            case .idle: .idle
            case .validating: .validating
            case .valid: .valid
            case .invalid: .invalid
            }
        }, getReloads: { reloads.value }, start: { owner, app in
            owner.start(app: app, credential: .omdb, fieldValue: model.key) { lease in
                await model.save(lease: lease)
            }
        }, retire: { model.retireAttempt() })
    }

    @MainActor
    private func contentWarningsDriver(
        http: any HTTPClient, secure: any SecureStore, current: String
    ) -> KeyDriver {
        let model = ContentWarningsKeyModel(http: http, secure: secure, current: current)
        let reloads = ReloadCounter()
        model.onSaved = { reloads.value += 1 }
        return KeyDriver(getKey: { model.key }, setKey: { model.key = $0 }, getPhase: {
            switch model.phase {
            case .idle: .idle
            case .validating: .validating
            case .valid: .valid
            case .invalid: .invalid
            }
        }, getReloads: { reloads.value }, start: { owner, app in
            owner.start(app: app, credential: .contentWarnings, fieldValue: model.key) { lease in
                await model.save(lease: lease)
            }
        }, retire: { model.retireAttempt() })
    }
}

@MainActor
final class ReloadCounter { var value = 0 }

private actor HeldKeyHTTP: HTTPClient {
    private struct Pending {
        let url: URL
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    }

    private var pending: [String: Pending] = [:]
    private var arrivals: [String: [CheckedContinuation<Void, Never>]] = [:]

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let key = Self.key(in: request)
        return try await withCheckedThrowingContinuation { continuation in
            pending[key] = Pending(url: request.url!, continuation: continuation)
            arrivals.removeValue(forKey: key)?.forEach { $0.resume() }
        }
    }

    func waitUntilRequested(_ key: String) async {
        if pending[key] != nil { return }
        await withCheckedContinuation { arrivals[key, default: []].append($0) }
    }

    func complete(_ key: String, body: String) {
        guard let held = pending.removeValue(forKey: key) else { return }
        let response = HTTPURLResponse(url: held.url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        held.continuation.resume(returning: (Data(body.utf8), response))
    }

    private static func key(in request: URLRequest) -> String {
        if let header = request.value(forHTTPHeaderField: "X-API-KEY") { return header }
        return URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "api_key" })?.value ?? ""
    }
}
