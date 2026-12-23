@testable import Den
import DenLibraryClient
import Foundation
import SwiftUI
import Testing

private actor MobileProfileNoticeCompletionGate {
    private var continuation: CheckedContinuation<MobileProfileNotice, Never>?

    var isWaiting: Bool { continuation != nil }

    func wait() async -> MobileProfileNotice {
        await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ notice: MobileProfileNotice) {
        continuation?.resume(returning: notice)
        continuation = nil
    }
}

@Suite("Mobile profile localization")
struct MobileProfileLocalizationTests {
    private let locales = [Locale(identifier: "en"), Locale(identifier: "es"), Locale(identifier: "sv")]

    @Test("every selection outcome maps to the right chooser and PIN semantics in every locale")
    func selectionOutcomes() {
        let results: [PairedLibrarySession.ProfileSelectionResult] = [
            .activated, .alreadyActive, .pinRequired, .incorrectPIN, .unavailable, .invalidProfile,
            .cleanupFailed, .busy,
        ]
        for result in results {
            for pinEntry in [false, true] {
                let notice = MobileProfileNotice.selection(result, pinEntry: pinEntry)
                let expectsMessage = switch result {
                case .activated, .alreadyActive: false
                case .pinRequired: pinEntry
                case .incorrectPIN, .unavailable, .invalidProfile, .cleanupFailed, .busy: true
                }
                #expect(notice.isFailure == expectsMessage)
                for locale in locales {
                    #expect((notice.message(locale: locale) != nil) == expectsMessage)
                }
                #expect(notice.message(locale: Locale(identifier: "en"))
                        == expectedSelectionMessage(result, pinEntry: pinEntry))
                assertLiveTranslations(notice, expectsMessage: expectsMessage)
            }
        }
        let alreadyBusy = MobileProfileNotice.selectionAlreadyBusy
        #expect(alreadyBusy.isFailure)
        assertLiveTranslations(alreadyBusy, expectsMessage: true)
    }

    @Test("every administration outcome maps to create, discard and policy semantics in every locale")
    func administrationOutcomes() {
        let results: [PairedLibrarySession.ProfileAdministrationResult] = [
            .changed, .unchanged, .incorrectPIN, .unavailable, .invalidInput,
            .pendingCreation(name: "Kid", maximumAge: 9), .operationBusy,
            .secureStorageUnavailable, .recoveryBlocked, .differentHousehold,
        ]
        let actions: [MobileProfileCopy.AdministrationAction] = [
            .createKid, .discardKidAttempt, .saveKidPolicy, .approveTitle,
        ]
        for action in actions {
            for result in results {
                let notice = MobileProfileNotice.administration(result, action)
                let isPolicySuccess = action == .saveKidPolicy
                    && (result == .changed || result == .unchanged)
                let expectsMessage = result != .changed || isPolicySuccess
                #expect(notice.isSuccess == isPolicySuccess)
                #expect(notice.isFailure == (expectsMessage && !isPolicySuccess))
                for locale in locales {
                    #expect((notice.message(locale: locale) != nil) == expectsMessage)
                }
                #expect(notice.message(locale: Locale(identifier: "en"))
                        == expectedAdministrationMessage(result, action: action))
                assertLiveTranslations(notice, expectsMessage: expectsMessage)
            }
        }
    }

    @Test("held chooser, PIN, create, discard and policy answers use a replacement live locale")
    func heldCompletionsUseReplacementLocale() async {
        let notices: [MobileProfileNotice] = [
            .selection(.unavailable, pinEntry: false),
            .selection(.incorrectPIN, pinEntry: true),
            .administration(.invalidInput, .createKid),
            .administration(.unavailable, .discardKidAttempt),
            .administration(.changed, .saveKidPolicy),
        ]
        for expected in notices {
            let gate = MobileProfileNoticeCompletionGate()
            let completion = Task { await gate.wait() }
            while !(await gate.isWaiting) { await Task.yield() }
            let replacementLocale = Locale(identifier: "sv")
            await gate.finish(expected)
            let published = await completion.value
            #expect(published == expected)
            #expect(published.message(locale: replacementLocale)
                    != published.message(locale: Locale(identifier: "en")))
        }
    }

    @Test("profile formatters preserve names and locale-aware numeric labels")
    func formattedCopy() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")
        #expect(MobileProfileCopy.pinRequirement(profileName: "Ada", locale: spanish).contains("Ada"))
        #expect(MobileProfileCopy.pinDigitsEntered(3, locale: swedish).contains("3"))
        #expect(MobileProfileCopy.ageLimit(12, locale: spanish).contains("12"))
        #expect(MobileProfileCopy.ageLimit(12, locale: spanish) != "Age limit: 12")
        #expect(MobileProfileCopy.policyLabel(
            maximumAge: 8, blocksUnknownRatings: true, locale: spanish
        ).contains("8"))
        #expect(MobileProfileCopy.policyLabel(
            maximumAge: nil, blocksUnknownRatings: true, locale: swedish
        ) != "Rated titles only")
        #expect(MobileProfileCopy.policyLabel(
            maximumAge: nil, blocksUnknownRatings: false, locale: spanish
        ) != "No age limit")
        #expect(MobileLocalization.string(
            MobileEpisodePresentation.metadataFailureMessageKey, locale: spanish
        ) != MobileEpisodePresentation.metadataFailureMessageKey)
    }

    @Test("the untouched Kid name follows the live locale while edited and recovered names remain verbatim")
    func kidNameDraft() {
        var draft = MobileKidNameDraft()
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

    @Test("the production chooser selects compact and regular iPad layouts explicitly")
    func productionLayouts() throws {
        #expect(MobileProfileSelectionLayout.layout(for: .compact) == .compactStack)
        #expect(MobileProfileSelectionLayout.layout(for: .regular) == .regularGrid)

        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = try String(
            contentsOf: app.appending(path: "DenMobile/MobileRootView.swift"), encoding: .utf8
        )
        let presenter = try String(
            contentsOf: app.appending(path: "DenMobile/Profiles/MobileProfilePresenter.swift"), encoding: .utf8
        )
        #expect(root.contains("MobileProfileSelectionView(session: session, presentation: .initial)"))
        #expect(presenter.contains("MobileProfileSelectionView(session: session, presentation: .switcher)"))
        #expect(presenter.contains(".presentationCompactAdaptation(.sheet)"))
    }

    @Test("production profile failures focus and announce while policy success has success semantics")
    func productionFeedbackSemantics() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let chooser = try String(contentsOf: app.appending(
            path: "DenMobile/Profiles/MobileProfileSelectionView.swift"
        ), encoding: .utf8)
        let pin = try String(contentsOf: app.appending(
            path: "DenMobile/Profiles/MobileProfilePINView.swift"
        ), encoding: .utf8)
        let administration = try String(contentsOf: app.appending(
            path: "DenMobile/Profiles/MobileProfilesView.swift"
        ), encoding: .utf8)
        for source in [chooser, pin, administration] {
            #expect(source.contains("AccessibilityNotification.Announcement"))
            #expect(source.contains(".accessibilityFocused("))
            #expect(source.contains("@State private var notice: MobileProfileNotice?"))
            #expect(!source.contains("@State private var message: String?"))
        }
        #expect(pin.contains("isFocused = true"), "an incorrect PIN must return keyboard focus")
        #expect(administration.contains("checkmark.circle.fill"))
        #expect(administration.contains("mobile_kid_policy_success"))
        #expect(administration.contains("notice.isSuccess ? .green"))
    }

    @Test("every finite runtime profile and episode failure key is translated in the catalog")
    func finiteCatalogKeys() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: app.appending(path: "Shared/Localizable.xcstrings"))
        let catalog = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        let keys = MobileProfileCopy.catalogKeys.union([MobileEpisodePresentation.metadataFailureMessageKey])

        for key in keys {
            let entry = try #require(strings[key] as? [String: Any], "missing catalog key: \(key)")
            let translations = try #require(entry["localizations"] as? [String: Any])
            for language in ["es", "sv"] {
                let translation = try #require(translations[language] as? [String: Any])
                let unit = try #require(translation["stringUnit"] as? [String: Any])
                #expect(unit["state"] as? String == "translated", "\(language): \(key)")
                #expect(!(unit["value"] as? String ?? "").isEmpty, "\(language): \(key)")
            }
        }
    }

    private func assertLiveTranslations(_ notice: MobileProfileNotice, expectsMessage: Bool) {
        let english = notice.message(locale: Locale(identifier: "en"))
        let spanish = notice.message(locale: Locale(identifier: "es"))
        let swedish = notice.message(locale: Locale(identifier: "sv"))
        if expectsMessage {
            #expect(spanish != english)
            #expect(swedish != english)
        } else {
            #expect(english == nil)
            #expect(spanish == nil)
            #expect(swedish == nil)
        }
    }

    private func expectedSelectionMessage(
        _ result: PairedLibrarySession.ProfileSelectionResult, pinEntry: Bool
    ) -> String? {
        switch result {
        case .activated, .alreadyActive: nil
        case .pinRequired: pinEntry ? MobileProfileCopy.Key.pinRetry.rawValue : nil
        case .incorrectPIN:
            pinEntry ? MobileProfileCopy.Key.pinRetry.rawValue : MobileProfileCopy.Key.selectionPIN.rawValue
        case .busy: MobileProfileCopy.Key.selectionBusyRetry.rawValue
        case .unavailable: MobileProfileCopy.Key.householdUnavailable.rawValue
        case .invalidProfile: MobileProfileCopy.Key.profileUnavailable.rawValue
        case .cleanupFailed: MobileProfileCopy.Key.cleanupFailed.rawValue
        }
    }

    private func expectedAdministrationMessage(
        _ result: PairedLibrarySession.ProfileAdministrationResult,
        action: MobileProfileCopy.AdministrationAction
    ) -> String? {
        switch result {
        case .changed: action == .saveKidPolicy ? MobileProfileCopy.Key.policySaved.rawValue : nil
        case .unchanged:
            action == .saveKidPolicy
                ? MobileProfileCopy.Key.policySaved.rawValue : genericAdministrationFailure(action)
        case .incorrectPIN: MobileProfileCopy.Key.ownerPINIncorrect.rawValue
        case .unavailable: genericAdministrationFailure(action)
        case .invalidInput:
            switch action {
            case .createKid: MobileProfileCopy.Key.invalidKidInput.rawValue
            case .discardKidAttempt: MobileProfileCopy.Key.discardFailed.rawValue
            case .saveKidPolicy: MobileProfileCopy.Key.invalidPolicy.rawValue
            case .approveTitle: MobileProfileCopy.Key.titleApprovalFailed.rawValue
            }
        case .pendingCreation:
            action == .createKid
                ? MobileProfileCopy.Key.restoredKid.rawValue : genericAdministrationFailure(action)
        case .operationBusy:
            action == .saveKidPolicy
                ? genericAdministrationFailure(action) : MobileProfileCopy.Key.kidBusy.rawValue
        case .secureStorageUnavailable:
            action == .saveKidPolicy
                ? genericAdministrationFailure(action) : MobileProfileCopy.Key.secureStorageUnavailable.rawValue
        case .recoveryBlocked:
            action == .createKid
                ? MobileProfileCopy.Key.kidRecovery.rawValue : genericAdministrationFailure(action)
        case .differentHousehold:
            action == .createKid
                ? MobileProfileCopy.Key.differentHousehold.rawValue : genericAdministrationFailure(action)
        }
    }

    private func genericAdministrationFailure(_ action: MobileProfileCopy.AdministrationAction) -> String {
        switch action {
        case .createKid: MobileProfileCopy.Key.kidCreateFailed.rawValue
        case .discardKidAttempt: MobileProfileCopy.Key.discardFailed.rawValue
        case .saveKidPolicy: MobileProfileCopy.Key.policySaveFailed.rawValue
        case .approveTitle: MobileProfileCopy.Key.titleApprovalFailed.rawValue
        }
    }
}
