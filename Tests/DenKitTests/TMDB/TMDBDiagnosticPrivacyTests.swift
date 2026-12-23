import Foundation
import Testing
@testable import DenKit

@Suite("TMDB diagnostic privacy")
struct TMDBDiagnosticPrivacyTests {
    private struct SentinelTransportError: Error, CustomStringConvertible {
        let description: String
    }

    @Test("every current route has a bounded identity-free diagnostic template")
    func routeTemplatesAreBounded() {
        let routes = [
            "/search/multi": "/search/multi",
            "/search/movie": "/search/movie",
            "/search/tv": "/search/tv",
            "/movie/popular": "/movie/popular",
            "/tv/airing_today": "/tv/airing_today",
            "/trending/movie/week": "/trending/movie/week",
            "/discover/tv": "/discover/tv",
            "/watch/providers/movie": "/watch/providers/movie",
            "/watch/providers/regions": "/watch/providers/regions",
            "/movie/87123645": "/movie/:id",
            "/tv/87123646": "/tv/:id",
            "/movie/87123645/keywords": "/movie/:id/keywords",
            "/tv/87123646/credits": "/tv/:id/credits",
            "/movie/87123645/external_ids": "/movie/:id/external_ids",
            "/tv/87123646/videos": "/tv/:id/videos",
            "/movie/87123645/recommendations": "/movie/:id/recommendations",
            "/tv/87123646/similar": "/tv/:id/similar",
            "/tv/87123646/season/987654": "/tv/:id/season/:number",
            "/movie/87123645/watch/providers": "/movie/:id/watch/providers",
            "/tv/87123646/watch/providers": "/tv/:id/watch/providers",
            "/collection/87123647": "/collection/:id",
            "/person/87123648": "/person/:id",
            "/person/87123648/combined_credits": "/person/:id/combined_credits",
        ]
        for (path, expected) in routes {
            #expect(TMDBDiagnosticRoute.label(path) == expected)
        }

        for unknown in [
            "/account/account-identity-sentinel", "/future/title-identity-sentinel/details",
            "/search/multi/query-identity-sentinel",
            "/movie/non-numeric-identity-sentinel",
            "/movie/movie-identity-sentinel/private/future-value-sentinel",
        ] {
            #expect(TMDBDiagnosticRoute.label(unknown) == "/:unknown")
        }
    }

    @Test("success, fallback, and failure diagnostics disclose no TMDB identity")
    func transportDiagnosticsAreContentFree() async throws {
        let osEquivalent = RingBufferSink(capacity: 20)
        let diagnosticsRing = RingBufferSink(capacity: 20)
        let remoteEquivalent = RingBufferSink(capacity: 20)
        let diagnostics = DenLog(sinks: [osEquivalent, diagnosticsRing, remoteEquivalent], minLevel: .debug)
        let edge = URL(string: "https://edge.test/tmdb/3")!

        let movieIdentity = "87123645"
        let detail = try Fixtures.data("tmdb/movie_550.json")
        let fallback = MockHTTPClient().onSequence("/movie/\(movieIdentity)", [.status(503), .ok(detail)])
        _ = try await TMDBClient(
            httpClient: fallback, apiKey: { "test-key" }, edge: edge, diagnostics: diagnostics
        ).detail(MediaIdentifier(87_123_645, .movie))

        let collectionIdentity = 987_654_321
        let failed = MockHTTPClient().setFallback(.status(503))
        await #expect(throws: TMDBError.server(status: 503)) {
            _ = try await TMDBClient(
                httpClient: failed, apiKey: "test-key", diagnostics: diagnostics
            ).collection(collectionIdentity)
        }
        diagnostics.flush()

        let forbidden = [movieIdentity, String(collectionIdentity), "movie_550", "Fight Club"]
        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] {
            let output = sink.snapshot().map(\.message).joined(separator: "\n")
            #expect(output.contains("GET /movie/:id 503"))
            #expect(output.contains("den-edge GET /movie/:id failed"))
            #expect(output.contains("GET /movie/:id 200"))
            #expect(output.contains("ms via den-edge"))
            #expect(output.contains("ms via TMDB"))
            #expect(output.contains("GET /collection/:id failed"))
            for value in forbidden { #expect(!output.contains(value)) }
        }
        let report = DiagnosticsBundle.build(
            appVersion: "1", denKitVersion: "1", engine: "test", events: diagnosticsRing.snapshot()
        )
        for value in forbidden { #expect(!report.contains(value)) }
    }

    @Test("transport error descriptions cannot reach diagnostics")
    func transportErrorsAreCategorized() async {
        let osEquivalent = RingBufferSink(capacity: 20)
        let diagnosticsRing = RingBufferSink(capacity: 20)
        let remoteEquivalent = RingBufferSink(capacity: 20)
        let diagnostics = DenLog(sinks: [osEquivalent, diagnosticsRing, remoteEquivalent], minLevel: .debug)
        let identity = "person-identity-112233"
        let query = "query-sentinel-private-interest"
        let description = "GET https://edge.test/tmdb/3/person/112233?query=\(query) title=\(identity)"
        let failed = MockHTTPClient().setFallback(.failure(SentinelTransportError(description: description)))

        do {
            _ = try await TMDBClient(
                httpClient: failed, apiKey: { "test-key" }, edge: URL(string: "https://edge.test/tmdb/3")!,
                diagnostics: diagnostics
            ).person(TMDBID(112_233))
            Issue.record("expected the injected transport failure")
        } catch let error as TMDBError {
            #expect(error == .transport(description))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        diagnostics.flush()

        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] {
            let output = sink.snapshot().map(\.message).joined(separator: "\n")
            #expect(output.contains("den-edge GET /person/:id failed (transport); asking TMDB"))
            #expect(output.contains("GET /person/:id failed: transport"))
            for value in ["112233", identity, query, description] { #expect(!output.contains(value)) }
        }
        let report = DiagnosticsBundle.build(
            appVersion: "1", denKitVersion: "1", engine: "test", events: diagnosticsRing.snapshot()
        )
        for value in ["112233", identity, query, description] { #expect(!report.contains(value)) }
    }
}
