@testable import Den
@testable import DenKit
import Foundation
import Testing

@Suite("JustWatch credit wording")
@MainActor
struct JustWatchCreditTests {
    @Test("the per-surface credit is the same statement About lists")
    func perSurfaceCreditMatchesAbout() {
        #expect("\(JustWatchCredit.text)." == SourceCredits.justWatch.text)
        #expect(SourceCredits.list(addons: []).contains(SourceCredits.justWatch))
    }

    @Test("the Movie of the Night caption still names JustWatch")
    func movieOfTheNightCaptionNamesJustWatch() {
        #expect(JustWatchCredit.withMovieOfTheNightText.hasPrefix(JustWatchCredit.text))
        #expect(JustWatchCredit.withMovieOfTheNightText.hasSuffix("Movie of the Night"))
    }

    @Test("both captions follow the profile-selected language")
    func captionsAreLocalized() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")
        #expect(AppLocalization.justWatchCredit(locale: spanish) == "Disponibilidad de transmisión por JustWatch")
        #expect(AppLocalization.justWatchCredit(locale: swedish) == "Streamingtillgänglighet från JustWatch")
        #expect(
            AppLocalization.justWatchCredit(withMovieOfTheNight: true, locale: spanish)
                == "Disponibilidad de transmisión por JustWatch y Movie of the Night"
        )
        #expect(
            AppLocalization.justWatchCredit(withMovieOfTheNight: true, locale: swedish)
                == "Streamingtillgänglighet från JustWatch och Movie of the Night"
        )
    }
}
