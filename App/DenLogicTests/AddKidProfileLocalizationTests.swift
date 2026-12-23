import Foundation
import Testing
@testable import Den

@Suite("Add Kid profile localization")
struct AddKidProfileLocalizationTests {
    @Test("an untouched default submits in the replacement locale while custom and recovered names stay verbatim")
    func defaultName() {
        var draft = AddKidNameDraft()
        #expect(draft.displayed(locale: Locale(identifier: "en")) == "Kid")
        #expect(draft.displayed(locale: Locale(identifier: "es")) == "Niño")
        #expect(draft.displayed(locale: Locale(identifier: "sv")) == "Barn")
        #expect(draft.submitted(locale: Locale(identifier: "es")) == "Niño")
        #expect(draft.submitted(locale: Locale(identifier: "sv")) == "Barn")

        draft.replaceFromEditor("Ada")
        #expect(draft.displayed(locale: Locale(identifier: "es")) == "Ada")
        #expect(draft.displayed(locale: Locale(identifier: "sv")) == "Ada")
        #expect(draft.submitted(locale: Locale(identifier: "sv")) == "Ada")

        draft.replaceFromEditor("Kid")
        #expect(draft.submitted(locale: Locale(identifier: "es")) == "Kid",
                "an explicit name is ordinary directory data even when it matches the English default")

        draft.replaceFromRecovery("Recovered Kid")
        #expect(draft.displayed(locale: Locale(identifier: "es")) == "Recovered Kid")
        #expect(draft.displayed(locale: Locale(identifier: "sv")) == "Recovered Kid")
        #expect(draft.submitted(locale: Locale(identifier: "sv")) == "Recovered Kid")

        draft.replaceFromRecovery("Kid")
        #expect(draft.displayed(locale: Locale(identifier: "es")) == "Kid")
        #expect(draft.submitted(locale: Locale(identifier: "sv")) == "Kid")
    }

    @Test("every finite notice has localized copy and stable action semantics")
    func finiteNoticeCopy() {
        let cases: [(AddKidProfileNotice, (id: String, offersDiscard: Bool))] = [
            (.wrongPIN, ("kid_pin_error", false)),
            (.createFailed, ("kid_create_error", false)),
            (.busy, ("kid_create_busy", false)),
            (.pending, ("kid_create_pending", false)),
            (.secureStorage, ("kid_create_storage_error", false)),
            (.recovery, ("kid_create_recovery_error", true)),
            (.differentHousehold, ("kid_create_household_error", true)),
        ]
        for (notice, (id, offersDiscard)) in cases {
            let english = notice.message(locale: Locale(identifier: "en"))
            let spanish = notice.message(locale: Locale(identifier: "es"))
            let swedish = notice.message(locale: Locale(identifier: "sv"))
            #expect(!english.isEmpty && !spanish.isEmpty && !swedish.isEmpty)
            #expect(spanish != english)
            #expect(swedish != english)
            #expect(spanish != swedish)
            #expect(notice.accessibilityIdentifier == id)
            #expect(notice.offersDiscard == offersDiscard)
        }
    }
}
