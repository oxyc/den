import Foundation

extension DenErrorCopy {
    /// The copy for `error` in the active profile's interface language. tvOS models that publish an error
    /// message have no SwiftUI environment to read a locale from, so they take the one the profile chose.
    static func message(for error: any Error) -> String {
        let language = UserPreferences.effectiveInterfaceLanguage()
        return message(for: error, locale: Locale(identifier: language.localeIdentifier))
    }

    /// `message(for:)` for a failed list page: see `listPageCause(of:)`.
    static func listPageMessage(for error: any Error) -> String {
        let language = UserPreferences.effectiveInterfaceLanguage()
        return listPageCause(of: error).message(locale: Locale(identifier: language.localeIdentifier))
    }
}
