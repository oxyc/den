import Foundation
import Testing
@testable import Den

/// The Kid age-limit wording is one string for Apple TV and iPhone, in every shipped language.
@Suite("Age limit label")
struct AgeLimitLabelTests {
    @Test("an age reads the same phrase in every language")
    func ageLimit() {
        #expect(AppLocalization.ageLimitLabel(maximumAge: 12, locale: Locale(identifier: "en")) == "Age 12 and under")
        #expect(AppLocalization.ageLimitLabel(maximumAge: 12, locale: Locale(identifier: "es")) == "12 años o menos")
        #expect(AppLocalization.ageLimitLabel(maximumAge: 12, locale: Locale(identifier: "sv")) == "12 år eller yngre")
    }

    @Test("no age falls to rated-only or no limit")
    func noAge() {
        let en = Locale(identifier: "en")
        #expect(AppLocalization.ageLimitLabel(maximumAge: nil, locale: en) == "No age limit")
        #expect(AppLocalization.ageLimitLabel(maximumAge: nil, blocksUnknownRatings: true, locale: en)
                == "Rated titles only")
        #expect(AppLocalization.ageLimitLabel(maximumAge: nil, locale: Locale(identifier: "sv")) == "Ingen åldersgräns")
    }
}
