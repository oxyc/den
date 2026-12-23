import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("iOS addon activity integration")
struct MobileAddonActivityTests {
    private static let addonA = "addon:11111111111111111111111111111111"
    private static let hearthBase = URL(string: "https://hearth.test/den/cfg")!

    @Test("local library actions emit nothing when activity sharing is off by default and emit when opted in")
    func localLibraryOptInAndDefaultOff() async throws {
        let http = StubMobileActivityHTTP(status: 202, body: #"{"v":1,"status":"queued"}"#)
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            http: http,
            testingLibrarySeed: []
        )
        let library = try #require(state.library)
        let addonStore = state.addonRead.stateStore(for: state, library: library)
        let identity = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "local:1")

        // Default off: saving produces zero queued activity.
        _ = addonStore.setSaved(identity, saved: true)
        #expect(state.addonActivity.queuedEntries(profileID: "owner", addon: Self.addonA).isEmpty)

        // Opt in for library scope: saving now enqueues neutral remove/save event.
        state.addonActivity.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1)
        ))
        _ = addonStore.setSaved(identity, saved: false)
        let queued = state.addonActivity.queuedEntries(profileID: "owner", addon: Self.addonA)
        #expect(queued.count == 1)
        #expect(queued[0].event.kind == .remove)
        #expect(queued[0].event.content == identity)
    }

    @Test("HTTP 426 latches updateRequired on mobile AddonActivityService")
    func http426LatchesUpdateRequired() async {
        let http = StubMobileActivityHTTP(
            status: 426,
            body: #"{"v":1,"addonActivity":1,"minimumClientVersion":1535,"minimumLibraryWire":6,"error":"update_required"}"#
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            http: http,
            testingLibrarySeed: []
        )
        state.noteAddonActivityBaseURL(Self.hearthBase)
        let ok = await state.addonActivity.refreshSettings(profileID: "owner", baseURL: Self.hearthBase)
        #expect(!ok)
        #expect(state.addonActivity.updateRequired)
    }
}

private actor StubMobileActivityHTTP: HTTPClient {
    let status: Int
    let body: String

    init(status: Int, body: String) {
        self.status = status
        self.body = body
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: 4 * 1_024 * 1_024)
    }

    func boundedData(for request: URLRequest, maxBytes _: Int) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }

    func download(_: URLRequest, to _: URL, maxBytes _: Int) async throws -> Int {
        throw URLError(.unsupportedURL)
    }
}
