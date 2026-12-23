@testable import Den
import DenKit
import Foundation
import Testing

/// What an iPhone discovery failure tells the viewer: the same cause tvOS names, in the profile's language.
/// Before the shared error copy, every failure that was not offline or a timeout read as "the discovery service
/// didn't answer".
@Suite("Mobile discovery failure copy")
struct MobileDiscoveryFailureCopyTests {
    private static let english = Locale(identifier: "en")
    private static let spanish = Locale(identifier: "es")
    private static let swedish = Locale(identifier: "sv")

    @Test("an unreachable host, a rejected TMDB key and a rate limit are three different messages")
    func test_causesStayDistinct() {
        let unreachable = MobileDiscoveryFailure.describing(URLError(.cannotFindHost)).localized(locale: Self.english)
        let rejected = MobileDiscoveryFailure.describing(TMDBError.unauthorized).localized(locale: Self.english)
        let limited = MobileDiscoveryFailure.describing(TMDBError.rateLimited(retryAfter: 5))
            .localized(locale: Self.english)
        #expect(unreachable == "Couldn’t reach the server. Check the address.")
        #expect(rejected == "Your TMDB key was rejected. Check it in Settings.")
        #expect(limited == "TMDB is rate-limiting requests. Try again in a moment.")
    }

    @Test("a cause renders in the profile's language")
    func test_localizedCauses() {
        let offline = MobileDiscoveryFailure.describing(URLError(.notConnectedToInternet))
        #expect(offline.localized(locale: Self.spanish) == "Estás sin conexión. Comprueba tu conexión.")
        #expect(offline.localized(locale: Self.swedish) == "Du är offline. Kontrollera anslutningen.")

        let addon = MobileDiscoveryFailure.describing(AddonError.http(503))
        #expect(addon.localized(locale: Self.spanish) == "El complemento devolvió un error (503).")
        #expect(addon.localized(locale: Self.swedish) == "Tillägget returnerade ett fel (503).")

        let unknown = MobileDiscoveryFailure.describing(NSError(domain: "x", code: 1))
        #expect(unknown.localized(locale: Self.swedish) == "Något gick fel när det här lästes in.")
    }

    @Test("the discovery-unavailable fallback keeps its wording")
    func test_unavailable() {
        #expect(MobileDiscoveryFailure.unavailable.localized(locale: Self.english)
                == "The discovery service didn’t answer. Check your connection and try again.")
        #expect(MobileDiscoveryFailure.describing(AtlasPresentationError.unavailable)
                == MobileDiscoveryFailure.unavailable)
    }

    @Test("a failure never carries the address that failed")
    func test_noAddress() {
        let secret = "https://hearth.internal.example:8094/abc123token/manifest.json"
        for locale in [Self.english, Self.spanish, Self.swedish] {
            let copy = MobileDiscoveryFailure.describing(AddonError.transport(secret)).localized(locale: locale)
            #expect(!copy.contains("hearth") && !copy.contains("abc123") && !copy.contains("://"), "\(copy)")
        }
    }
}
