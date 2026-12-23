import DenKit
import Foundation
import Testing
@testable import Den

/// M5-09 — proves the in-app TMDB key entry validates + stores (empty-states told users to add
/// the key in Settings, but there was no field).
@MainActor
@Suite("TMDBKeyModel (M5-09)")
struct TMDBKeyTests {
    private struct StubHTTP: HTTPClient {
        let status: Int
        let body: String
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x")!,
                                           statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }
    private let validPage = #"{"page":1,"results":[],"total_pages":1,"total_results":0}"#

    @Test("a valid key validates + is stored (AC1)")
    func test_settings_tmdbKeyEnablesDiscovery() async {
        let secure = InMemorySecureStore()
        let model = TMDBKeyModel(http: StubHTTP(status: 200, body: validPage), secure: secure, current: "")
        model.key = "goodkey"
        await save(model)
        #expect(model.phase == .valid)
        #expect(secure.string(for: .tmdbAPIKey) == "goodkey")
    }

    @Test("saving a valid key fires onSaved so discovery reloads in place — no relaunch (UX-03)")
    func test_tmdbKey_savingReloadsDiscovery() async {
        var reloaded = false
        let model = TMDBKeyModel(http: StubHTTP(status: 200, body: validPage),
                                 secure: InMemorySecureStore(), current: "")
        model.onSaved = { reloaded = true }
        model.key = "goodkey"
        await save(model)
        #expect(model.phase == .valid)
        #expect(reloaded, "onSaved fires on a valid save so the app reloads discovery itself")
    }

    @Test("a rejected key does not fire the reload")
    func test_tmdbKey_invalidDoesNotReload() async {
        var reloaded = false
        let model = TMDBKeyModel(http: StubHTTP(status: 401, body: "{}"), secure: InMemorySecureStore(), current: "")
        model.onSaved = { reloaded = true }
        model.key = "badkey"
        await save(model)
        #expect(!reloaded)
    }

    @Test("a rejected key shows an error, nothing stored (AC2)")
    func test_settings_tmdbKeyInvalidShowsError() async {
        let secure = InMemorySecureStore()
        let model = TMDBKeyModel(http: StubHTTP(status: 401, body: "{}"), secure: secure, current: "")
        model.key = "badkey"
        await save(model)
        guard case .invalid = model.phase else { Issue.record("expected .invalid, got \(model.phase)"); return }
        #expect(secure.string(for: .tmdbAPIKey) == nil)
    }

    @Test("an empty key is rejected without a request")
    func test_tmdbKey_emptyRejected() async {
        let model = TMDBKeyModel(http: StubHTTP(status: 200, body: validPage), secure: InMemorySecureStore(), current: "")
        await save(model)
        guard case .invalid = model.phase else { Issue.record("expected .invalid"); return }
    }

    private func save(_ model: TMDBKeyModel) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let owner = ValidatedKeySaveOwner()
        owner.present()
        let task = owner.start(app: app, credential: .tmdb, fieldValue: model.key) { lease in
            await model.save(lease: lease)
        }
        await task?.value
    }
}
