import Foundation
import Synchronization
import Testing
@testable import DenKit

private final class AiringProviderBox: Sendable {
    private let value: Mutex<AiringProvider?>
    init(_ provider: AiringProvider?) { value = Mutex(provider) }
    var current: AiringProvider? { value.withLock { $0 } }
    func set(_ provider: AiringProvider?) { value.withLock { $0 = provider } }
}

/// Host-routed answers let provider replacement use the same transport, as the app's persistent HTTP cache does.
/// The optional A hold deliberately ignores cancellation so the client's post-suspension authority fence is tested,
/// not merely URLSession's willingness to cancel.
private actor ProviderAtlas: HTTPClient {
    private let answers: [String: Data]
    private let maxAge: Int
    private let heldHost: String?
    private var requests: [URLRequest] = []
    private var entered = false
    private var release: CheckedContinuation<Void, Never>?

    init(answers: [String: Data], maxAge: Int = 9 * 86400, heldHost: String? = nil) {
        self.answers = answers
        self.maxAge = maxAge
        self.heldHost = heldHost
    }

    var requestCount: Int { requests.count }
    func count(host: String) -> Int { requests.count { $0.url?.host == host } }
    func waitUntilHeld() async { while !entered { await Task.yield() } }
    func releaseHeld() { release?.resume(); release = nil }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        if url.host == heldHost, !entered {
            entered = true
            await withCheckedContinuation { release = $0 }
        }
        let body = answers[url.host ?? ""]
        let status = body == nil ? 404 : 200
        return (body ?? Data(#"{"error":"not_found"}"#.utf8),
                HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "application/json",
                                               "Cache-Control": "public, max-age=\(maxAge)"])!)
    }
}

@Suite("Airing provider authority")
struct AiringAuthorityTests {
    private let dexter = TMDBID(259909)

    private func day(_ string: String) -> Date { TMDBDate.parse(string)! }

    private func airing(service: String, date: String) -> Data {
        Data(#"{"source":"tvmaze","status":"running","service":"\#(service)","previous":{"season":2,"episode":1,"date":"\#(date)"},"upcoming":[]}"#.utf8)
    }

    private var tmdbSeason: [Episode] {
        [Episode(id: TMDBID(1), episodeNumber: 1, seasonNumber: 2, name: "Risky Business", overview: "",
                 stillPath: nil, airDate: day("2026-11-01"), runtime: nil, voteAverage: 0)]
    }

    @Test("a 9-day settled answer is retired when canonical provider or add-on revision changes")
    func providerReplacementRetiresSettledAnswer() async {
        let a = URL(string: "https://atlas-a.example/cfg")!
        let b = URL(string: "https://atlas-b.example/cfg")!
        let http = ProviderAtlas(answers: ["atlas-a.example": airing(service: "A", date: "2026-10-30"),
                                           "atlas-b.example": airing(service: "B", date: "2026-11-01")])
        let provider = AiringProviderBox(AiringProvider(baseURL: a, revision: 7))
        let client = AiringClient(http: http, provider: { provider.current })

        #expect(await client.airing(for: dexter)?.service == "A")
        #expect(await client.airing(for: dexter)?.service == "A")
        #expect(await http.count(host: "atlas-a.example") == 1, "the settled A answer is a memory hit")

        provider.set(AiringProvider(baseURL: b, revision: 8))
        await client.providerDidChange()
        #expect(await client.airing(for: dexter)?.service == "B")
        #expect(await http.count(host: "atlas-b.example") == 1, "B is asked despite A's nine-day TTL")

        provider.set(AiringProvider(baseURL: b, revision: 9))
        await client.providerDidChange()
        #expect(await client.airing(for: dexter)?.service == "B")
        #expect(await http.count(host: "atlas-b.example") == 2, "same URL with a new add-on revision is new authority")
    }

    @Test("nil transitions are retryable and never relabel an old provider's answer current")
    func nilProviderTransitions() async {
        let base = URL(string: "https://atlas-a.example/cfg")!
        let http = ProviderAtlas(answers: ["atlas-a.example": airing(service: "A", date: "2026-10-30")])
        let provider = AiringProviderBox(nil)
        let client = AiringClient(http: http, provider: { provider.current })

        #expect(await client.lookups(for: [AiringRef(tmdb: dexter)])[dexter] == .retryableUnknown)
        #expect(await http.requestCount == 0)
        provider.set(AiringProvider(baseURL: base, revision: 1))
        await client.providerDidChange()
        #expect(await client.lookups(for: [AiringRef(tmdb: dexter)])[dexter]
                == .known(try? JSONDecoder().decode(SeriesAiring.self,
                    from: airing(service: "A", date: "2026-10-30"))))

        provider.set(nil)
        await client.providerDidChange()
        #expect(await client.lookups(for: [AiringRef(tmdb: dexter)])[dexter] == .retryableUnknown)
        #expect(await client.applying(to: tmdbSeason, series: dexter) == tmdbSeason)
        #expect(await http.requestCount == 1)
    }

    @Test("a held old-provider answer cannot overwrite the replacement")
    func heldOldAnswerIsIgnored() async {
        let a = URL(string: "https://atlas-a.example/cfg")!
        let b = URL(string: "https://atlas-b.example/cfg")!
        let http = ProviderAtlas(answers: ["atlas-a.example": airing(service: "A", date: "2026-10-30"),
                                           "atlas-b.example": airing(service: "B", date: "2026-11-01")],
                                 heldHost: "atlas-a.example")
        let provider = AiringProviderBox(AiringProvider(baseURL: a, revision: 1))
        let client = AiringClient(http: http, provider: { provider.current })
        let old = Task { await client.lookups(for: [AiringRef(tmdb: dexter)]) }
        await http.waitUntilHeld()

        provider.set(AiringProvider(baseURL: b, revision: 2))
        await client.providerDidChange()
        #expect(await client.airing(for: dexter)?.service == "B")
        await http.releaseHeld()
        #expect(await old.value[dexter] == .retryableUnknown)
        #expect(await client.airing(for: dexter)?.service == "B")
        #expect(await http.requestCount == 2)
    }

    @Test("a held answer cannot cross a nil-to-same-provider ABA transition")
    func heldAnswerCannotCrossNilABA() async {
        let a = URL(string: "https://atlas-a.example/cfg")!
        let http = ProviderAtlas(answers: ["atlas-a.example": airing(service: "A", date: "2026-10-30")],
                                 heldHost: "atlas-a.example")
        let original = AiringProvider(baseURL: a, revision: 1)
        let provider = AiringProviderBox(original)
        let client = AiringClient(http: http, provider: { provider.current })
        let old = Task { await client.lookups(for: [AiringRef(tmdb: dexter)]) }
        await http.waitUntilHeld()

        provider.set(nil)
        await client.providerDidChange()
        provider.set(original)
        await client.providerDidChange()
        #expect(await client.airing(for: dexter)?.service == "A")
        await http.releaseHeld()
        #expect(await old.value[dexter] == .retryableUnknown)
        #expect(await client.airing(for: dexter)?.service == "A")
        #expect(await http.requestCount == 2)
    }

    @Test("simultaneous same-id reads coalesce, including canonical spelling of one base")
    func sameIDCoalesces() async {
        let base = URL(string: "https://atlas.example:443/cfg/")!
        let canonical = URL(string: "https://ATLAS.EXAMPLE/cfg")!
        let http = ProviderAtlas(answers: ["atlas.example": airing(service: "one", date: "2026-10-30")])
        let provider = AiringProviderBox(AiringProvider(baseURL: base, revision: 4))
        let client = AiringClient(http: http, provider: { provider.current })

        await withTaskGroup(of: SeriesAiring?.self) { group in
            for _ in 0..<20 { group.addTask { await client.airing(for: dexter) } }
            for await answer in group { #expect(answer?.service == "one") }
        }
        #expect(await http.requestCount == 1)
        provider.set(AiringProvider(baseURL: canonical, revision: 4))
        await client.providerDidChange()
        #expect(await client.airing(for: dexter)?.service == "one")
        #expect(await http.requestCount == 1, "canonical same-base spelling keeps the cache")
    }
}
