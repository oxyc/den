import DenKit
import Foundation
import Testing
@testable import Den

/// The error copy lives in App/Shared and is read by both Apple clients, so each cause has to render in every
/// language the catalog supports and never carry an address or a raw transport error.
@Suite("Shared error copy", .serialized)
@MainActor
struct SharedErrorCopyTests {
    private static let english = Locale(identifier: "en")
    private static let spanish = Locale(identifier: "es")
    private static let swedish = Locale(identifier: "sv")

    /// One cause of every kind, each reached from a real error value.
    private static let samples: [(label: String, error: any Error)] = [
        ("offline", URLError(.notConnectedToInternet)),
        ("timeout", URLError(.timedOut)),
        ("dropped", URLError(.networkConnectionLost)),
        ("unreachable", URLError(.cannotFindHost)),
        ("network", URLError(.badServerResponse)),
        ("decoding", DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))),
        ("atlas presentation", AtlasPresentationError.unavailable),
        ("catalog", AtlasFilterFeedError.atlasUnavailable),
        ("studio filter", AtlasFilterFeedError.selectionUnsupported([])),
        ("catalog page", AtlasFilterFeedError.atlas(.retiredDenAddon)),
        ("tmdb missing key", TMDBError.missingAPIKey),
        ("tmdb rejected", TMDBError.unauthorized),
        ("tmdb rate limit", TMDBError.rateLimited(retryAfter: 30)),
        ("tmdb busy", TMDBError.temporarilyUnavailable),
        ("tmdb not found", TMDBError.notFound),
        ("tmdb server", TMDBError.server(status: 502)),
        ("tmdb transport", TMDBError.transport("offline")),
        ("simkl not configured", SimklError.notConfigured),
        ("simkl rejected", SimklError.unauthorized),
        ("simkl rate limit", SimklError.rateLimited(retryAfter: nil)),
        ("simkl http", SimklError.http(502)),
        ("simkl transport", SimklError.transport("offline")),
        ("simkl decoding", SimklError.decoding("bad")),
        ("simkl unmatched", SimklError.unresolved(["movies", "shows"])),
        ("jellyfin login", JellyfinError.unauthorized),
        ("jellyfin transport", JellyfinError.transport("offline")),
        ("jellyfin http", JellyfinError.http(500)),
        ("jellyfin decoding", JellyfinError.decoding("bad")),
        ("plex token", PlexError.unauthorized),
        ("plex transport", PlexError.transport("offline")),
        ("plex http", PlexError.http(500)),
        ("plex decoding", PlexError.decoding("bad")),
        ("plex link denied", PlexAuth.PlexAuthError.denied),
        ("plex link http", PlexAuth.PlexAuthError.http(500)),
        ("plex link response", PlexAuth.PlexAuthError.badResponse),
        ("addon insecure", AddonError.insecureScheme),
        ("addon manifest", AddonError.invalidManifest),
        ("addon too large", AddonError.responseTooLarge),
        ("addon transport", AddonError.transport("offline")),
        ("addon timeout", AddonError.timedOut),
        ("addon http", AddonError.http(503)),
        ("addon decoding", AddonError.decoding("bad")),
    ]

    @Test("every cause renders in Spanish and Swedish, never as its English key")
    func test_everyCauseIsTranslated() {
        for (label, error) in Self.samples {
            let english = DenErrorCopy.message(for: error, locale: Self.english)
            let spanish = DenErrorCopy.message(for: error, locale: Self.spanish)
            let swedish = DenErrorCopy.message(for: error, locale: Self.swedish)
            #expect(spanish != english, "\(label): Spanish fell back to English: \(spanish)")
            #expect(swedish != english, "\(label): Swedish fell back to English: \(swedish)")
            #expect(spanish != swedish, "\(label): Spanish and Swedish are the same string")
            #expect(!english.contains("%"), "\(label): an unformatted argument leaked: \(english)")
            #expect(!spanish.contains("%") && !swedish.contains("%"), "\(label): an unformatted argument leaked")
        }
    }

    @Test("the offline and server-error copy reads right in each language")
    func test_namedStrings() {
        let offline = URLError(.notConnectedToInternet)
        #expect(DenErrorCopy.message(for: offline, locale: Self.english) == "You’re offline. Check your connection.")
        #expect(DenErrorCopy.message(for: offline, locale: Self.spanish) == "Estás sin conexión. Comprueba tu conexión.")
        #expect(DenErrorCopy.message(for: offline, locale: Self.swedish) == "Du är offline. Kontrollera anslutningen.")

        #expect(DenErrorCopy.message(for: SimklError.unresolved(["movies", "shows"]), locale: Self.swedish)
                == "SIMKL kunde inte matcha vissa titlar (movies, shows). Resten sparades.")
    }

    @Test("an unmapped error is the generic cause in every language")
    func test_genericFallback() {
        let unknown = NSError(domain: "x", code: 1)
        #expect(DenErrorCopy.cause(of: unknown) == .generic)
        #expect(DenErrorCopy.message(for: unknown, locale: Self.english) == "Something went wrong loading this.")
        #expect(DenErrorCopy.message(for: unknown, locale: Self.spanish) == "Algo salió mal al cargar esto.")
        #expect(DenErrorCopy.message(for: unknown, locale: Self.swedish) == "Något gick fel när det här lästes in.")
    }

    @Test("a 404 on a list page never reads as a missing title; other causes are unchanged")
    func test_listPageNotFoundIsNotATitle() {
        #expect(DenErrorCopy.cause(of: TMDBError.notFound) == .tmdbNotFound)
        #expect(DenErrorCopy.listPageCause(of: TMDBError.notFound) == .discoveryUnavailable)
        #expect(DenErrorCopy.listPageCause(of: TMDBError.rateLimited(retryAfter: 30)) == .tmdbRateLimited)
        #expect(DenErrorCopy.listPageCause(of: URLError(.timedOut)) == .timedOut)
    }

    /// The text a viewer reads (and VoiceOver speaks, and a screenshot carries) must not name the server that
    /// failed: the payloads below are what the clients really throw, and none of it may come through.
    @Test("no copy carries a URL, a host or the transport error's own text")
    func test_noAddressOrRawErrorLeaks() {
        let secret = "https://hearth.internal.example:8094/abc123token/manifest.json?key=hunter2"
        let errors: [any Error] = [
            TMDBError.transport(secret), TMDBError.decoding(secret),
            SimklError.transport(secret), SimklError.decoding(secret),
            JellyfinError.transport(secret), JellyfinError.decoding(secret),
            PlexError.transport(secret), PlexError.decoding(secret),
            AddonError.transport(secret), AddonError.decoding(secret),
            AtlasFilterFeedError.atlas(AddonError.transport(secret)),
            URLError(.cannotFindHost, userInfo: [NSLocalizedDescriptionKey: secret,
                                                   NSURLErrorFailingURLStringErrorKey: secret]),
        ]
        for error in errors {
            for locale in [Self.english, Self.spanish, Self.swedish] {
                let copy = DenErrorCopy.message(for: error, locale: locale).lowercased()
                for fragment in ["hearth", "internal", "example", "abc123", "hunter2", "http", "://", ".json"] {
                    #expect(!copy.contains(fragment), "\(error) leaked \(fragment) in \(locale.identifier): \(copy)")
                }
            }
        }
        for (label, error) in Self.samples {
            for locale in [Self.english, Self.spanish, Self.swedish] {
                let copy = DenErrorCopy.message(for: error, locale: locale).lowercased()
                #expect(!copy.contains("://"), "\(label): carries a URL in \(locale.identifier)")
            }
        }
    }

    /// tvOS models publish a message with no SwiftUI environment, so they read the active profile's language.
    @Test("tvOS call sites without a locale speak the active profile's language")
    func test_activeProfileLanguage() throws {
        let suite = "shared-error-copy-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(InterfaceLanguage.swedish.rawValue, forKey: InterfaceLanguageContract.key)
        UserPreferences.activate(UserPreferences(defaults: defaults))
        defer { UserPreferences.activate(UserPreferences(defaults: .standard)) }

        #expect(DenErrorCopy.message(for: URLError(.timedOut)) == "Tidsgränsen för begäran överskreds. Försök igen.")
    }
}
