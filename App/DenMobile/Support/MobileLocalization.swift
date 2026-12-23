import DenKit
import DenLibraryClient
import Foundation

typealias MobileShelfTitle = ShelfHeading

/// Localizes runtime-computed UI copy with the profile-selected locale.
///
/// SwiftUI localizes string literals automatically, but values assembled as `String` (navigation titles,
/// profile summaries, facets and counts) otherwise bypass the locale injected by `MobileRootView`.
enum MobileLocalization {
    static func string(_ key: String, locale: Locale) -> String {
        AppLocalization.string(key, locale: locale)
    }

    static func format(_ key: String, locale: Locale, _ arguments: CVarArg...) -> String {
        AppLocalization.format(key, locale: locale, arguments: arguments)
    }

    static func maturityLine(_ ratings: [AtlasMaturityRating], locale: Locale) -> String {
        AppLocalization.maturityLine(ratings, locale: locale)
    }

    static func shelfTitle(_ title: MobileShelfTitle, locale: Locale) -> String {
        title.localized(locale: locale)
    }

    /// A series poster's size: "2 seasons", "1 episode", or "Series" when its layout is not known. The counts are
    /// worded by `AppLocalization`; `PosterSeriesSize` lives in DenLibraryClient, which the tvOS target does not link.
    static func seriesSize(_ size: PosterSeriesSize?, locale: Locale) -> String {
        switch size {
        case .seasons(let count): AppLocalization.seasons(count, locale: locale)
        case .episodes(let count): AppLocalization.episodes(count, locale: locale)
        case nil: string("Series", locale: locale)
        }
    }
}

/// Keeps the product-owned default distinct from a name the Owner actually typed or recovered. The default can
/// therefore follow a live profile-language replacement without ever rewriting user or journal data.
struct MobileKidNameDraft: Equatable {
    private(set) var customName: String?

    init(recoveredName: String? = nil) {
        customName = recoveredName
    }

    func displayed(locale: Locale) -> String {
        customName ?? MobileLocalization.string("Kid", locale: locale)
    }

    /// The directory has no durable default-name provenance, so creation stores exactly what the Owner sees.
    func submitted(locale: Locale) -> String {
        displayed(locale: locale)
    }

    mutating func replaceFromEditor(_ name: String) {
        customName = name
    }

    mutating func replaceFromRecovery(_ name: String) {
        customName = name
    }
}

/// Runtime profile outcomes cannot rely on SwiftUI's literal-string localization. Keep the finite set here so
/// every asynchronous answer is resolved against the profile-selected locale at the moment it is presented.
enum MobileProfileCopy {
    enum AdministrationAction: Equatable, Sendable { case createKid, discardKidAttempt, saveKidPolicy, approveTitle }

    enum Key: String, CaseIterable {
        case selectionBusy = "Another profile change is still finishing."
        case selectionBusyRetry = "Another profile change is still finishing. Try again in a moment."
        case selectionPIN = "The household PIN wasn’t accepted."
        case pinRetry = "That PIN wasn’t accepted. Try again."
        case householdUnavailable = "Den couldn’t verify the household right now. Your current profile is unchanged."
        case profileUnavailable = "This profile is no longer available."
        case cleanupFailed =
            "Den couldn’t erase this visit. Visitor is still active; unlock this device and try again."
        case pinRequirement = "The household requires its four-digit PIN to use %@."
        case pinDigits = "%lld of 4 digits entered"
        case ageLimit = "Age limit: %lld"
        case ownerPINIncorrect = "The Owner PIN was incorrect."
        case invalidKidInput = "Check the name and age limit."
        case restoredKid = "Den restored the saved Kid attempt. Retry to finish it before changing the name or age."
        case kidBusy = "Another Kid creation is finishing. Retry in a moment."
        case secureStorageUnavailable = "Secure storage is unavailable. Retry after the device unlocks it."
        case kidRecovery = "The saved Kid attempt needs recovery. Den kept it instead of deleting its library key."
        case differentHousehold =
            "A saved Kid attempt belongs to another household. Reconnect that household to finish it."
        case kidCreateFailed = "The Kid couldn’t be created. Refresh and try again."
        case discardFailed = "The saved attempt could not be discarded. Refresh and try again."
        case policySaved = "Saved."
        case invalidPolicy = "That policy isn’t valid."
        case policySaveFailed = "The policy couldn’t be saved. Refresh and try again."
        case titleApprovalRequirement = "The Owner PIN allows this title for %@ on every device."
        case titleApprovalFailed = "Couldn’t allow this title. Check your connection and try again."
    }

    static var catalogKeys: Set<String> { Set(Key.allCases.map(\.rawValue)) }

    static func selectionFailure(
        _ result: PairedLibrarySession.ProfileSelectionResult, pinEntry: Bool, locale: Locale
    ) -> String? {
        let key: Key?
        switch result {
        case .activated, .alreadyActive: key = nil
        case .pinRequired: key = pinEntry ? .pinRetry : nil
        case .incorrectPIN: key = pinEntry ? .pinRetry : .selectionPIN
        case .busy: key = .selectionBusyRetry
        case .unavailable: key = .householdUnavailable
        case .invalidProfile: key = .profileUnavailable
        case .cleanupFailed: key = .cleanupFailed
        }
        return key.map { MobileLocalization.string($0.rawValue, locale: locale) }
    }

    static func selectionAlreadyBusy(locale: Locale) -> String {
        MobileLocalization.string(Key.selectionBusy.rawValue, locale: locale)
    }

    static func pinRequirement(profileName: String, locale: Locale) -> String {
        MobileLocalization.format(Key.pinRequirement.rawValue, locale: locale, profileName)
    }

    static func titleApprovalRequirement(profileName: String, locale: Locale) -> String {
        MobileLocalization.format(Key.titleApprovalRequirement.rawValue, locale: locale, profileName)
    }

    static func pinDigitsEntered(_ count: Int, locale: Locale) -> String {
        MobileLocalization.format(Key.pinDigits.rawValue, locale: locale, Int64(count))
    }

    static func policyLabel(_ policy: PairedProfileChoice.Policy, locale: Locale) -> String {
        policyLabel(
            maximumAge: policy.maximumAge, blocksUnknownRatings: policy.unknownRatings == .block,
            locale: locale
        )
    }

    static func policyLabel(maximumAge: Int?, blocksUnknownRatings: Bool, locale: Locale) -> String {
        AppLocalization.ageLimitLabel(
            maximumAge: maximumAge, blocksUnknownRatings: blocksUnknownRatings, locale: locale
        )
    }

    static func ageLimit(_ age: Int, locale: Locale) -> String {
        MobileLocalization.format(Key.ageLimit.rawValue, locale: locale, Int64(age))
    }

    static func administrationMessage(
        _ result: PairedLibrarySession.ProfileAdministrationResult,
        action: AdministrationAction,
        locale: Locale
    ) -> String? {
        let key: Key?
        switch result {
        case .changed: key = action == .saveKidPolicy ? .policySaved : nil
        case .unchanged: key = action == .saveKidPolicy ? .policySaved : genericFailure(for: action)
        case .incorrectPIN: key = .ownerPINIncorrect
        case .invalidInput:
            switch action {
            case .createKid: key = .invalidKidInput
            case .discardKidAttempt: key = .discardFailed
            case .saveKidPolicy: key = .invalidPolicy
            case .approveTitle: key = .titleApprovalFailed
            }
        case .pendingCreation: key = action == .createKid ? .restoredKid : genericFailure(for: action)
        case .operationBusy: key = action == .saveKidPolicy ? genericFailure(for: action) : .kidBusy
        case .secureStorageUnavailable:
            key = action == .saveKidPolicy ? genericFailure(for: action) : .secureStorageUnavailable
        case .recoveryBlocked: key = action == .createKid ? .kidRecovery : genericFailure(for: action)
        case .differentHousehold: key = action == .createKid ? .differentHousehold : genericFailure(for: action)
        case .unavailable: key = genericFailure(for: action)
        }
        return key.map { MobileLocalization.string($0.rawValue, locale: locale) }
    }

    private static func genericFailure(for action: AdministrationAction) -> Key {
        switch action {
        case .createKid: .kidCreateFailed
        case .discardKidAttempt: .discardFailed
        case .saveKidPolicy: .policySaveFailed
        case .approveTitle: .titleApprovalFailed
        }
    }
}

/// A suspended profile operation stores authority-owned data, never text resolved against the locale that happened
/// to be installed when its answer arrived. Views derive text from their live environment locale on every render.
enum MobileProfileNotice: Equatable, Sendable {
    case selectionAlreadyBusy
    case selection(PairedLibrarySession.ProfileSelectionResult, pinEntry: Bool)
    case administration(PairedLibrarySession.ProfileAdministrationResult, MobileProfileCopy.AdministrationAction)

    func message(locale: Locale) -> String? {
        switch self {
        case .selectionAlreadyBusy:
            MobileProfileCopy.selectionAlreadyBusy(locale: locale)
        case .selection(let result, let pinEntry):
            MobileProfileCopy.selectionFailure(result, pinEntry: pinEntry, locale: locale)
        case .administration(let result, let action):
            MobileProfileCopy.administrationMessage(result, action: action, locale: locale)
        }
    }

    var isSuccess: Bool {
        guard case .administration(let result, .saveKidPolicy) = self else { return false }
        return result == .changed || result == .unchanged
    }

    var isFailure: Bool {
        switch self {
        case .selectionAlreadyBusy:
            return true
        case .selection(let result, let pinEntry):
            switch result {
            case .activated, .alreadyActive:
                return false
            case .pinRequired:
                return pinEntry
            case .incorrectPIN, .unavailable, .invalidProfile, .cleanupFailed, .busy:
                return true
            }
        case .administration(let result, let action):
            if action == .saveKidPolicy, result == .changed || result == .unchanged { return false }
            return result != .changed
        }
    }
}

/// A remote-play warning carries user-authored device names separately from Den's localized sentence.
/// Keeping that value structured avoids trying to use the fully interpolated English sentence as a catalog key.
enum MobilePlaybackElsewhereNotice: Equatable {
    case anotherDevice
    case named(String)

    func text(locale: Locale) -> String {
        switch self {
        case .anotherDevice:
            MobileLocalization.string("Playback started on another device.", locale: locale)
        case .named(let name):
            MobileLocalization.format("Playback started on %@.", locale: locale, name)
        }
    }
}
