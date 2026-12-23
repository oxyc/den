import DenKit
import Foundation

/// Why a load failed, as far as the viewer needs to know. One value per distinct thing to do next:
/// turn a key in Settings, check the address, wait and retry, or nothing helps.
///
/// A cause carries only a status code or a short label, never a URL, a host or the error's own text, so what a
/// screen prints can't leak the address of a server or add-on. It lives in the Shared group, so tvOS and iPhone
/// name the same cause in the same words, in the profile's language.
enum DenErrorCause: Hashable, Sendable {
    case offline, timedOut, connectionLost, serverUnreachable, network
    case unreadableResponse, generic

    case discoveryUnavailable, catalogUnavailable, studioFilterUnsupported, catalogPageFailed

    case tmdbMissingKey, tmdbKeyRejected, tmdbRateLimited, tmdbBusy, tmdbNotFound, tmdbTrouble, tmdbUnreachable

    case simklNotConfigured, simklRejected, simklRateLimited, simklError(Int)
    case simklUnreachable, simklUnreadable, simklUnmatched([String])

    case jellyfinBadLogin, jellyfinUnreachable, jellyfinError(Int), jellyfinUnreadable

    case plexTokenRejected, plexUnreachable, plexError(Int), plexUnreadable
    case plexLinkDenied, plexLinkError(Int), plexLinkUnreadable

    case addonInsecure, addonInvalidManifest, addonTooLarge, addonUnreachable, addonTimedOut
    case addonError(Int), addonUnreadable
}

enum DenErrorCopy {
    /// True when the error means "no usable TMDB key" — none is set (`missingAPIKey`) or TMDB rejected
    /// the one we have (`unauthorized`). Both are fixed by pasting a key in Settings, never by a Retry,
    /// so discovery screens route these to the onboarding empty state instead of the "Couldn't load"
    /// error state.
    static func indicatesMissingKey(_ error: any Error) -> Bool {
        switch error {
        case TMDBError.missingAPIKey, TMDBError.unauthorized: return true
        default: return false
        }
    }

    static func message(for error: any Error, locale: Locale) -> String {
        cause(of: error).message(locale: locale)
    }

    static func cause(of error: any Error) -> DenErrorCause {
        if let cause = atlasCause(error) ?? discoveryCause(error) ?? ownServerCause(error) ?? addonCause(error) {
            return cause
        }
        switch error {
        case let urlError as URLError: return networkCause(urlError)
        case is DecodingError: return .unreadableResponse
        default: return .generic
        }
    }

    /// The cause for a failed list page (a row, a category or a search page). A 404 there means the list's
    /// endpoint didn't answer, not that a title is missing, so it reads as the discovery service failing
    /// rather than `tmdbNotFound`, whose copy is about a single title.
    static func listPageCause(of error: any Error) -> DenErrorCause {
        let cause = cause(of: error)
        return cause == .tmdbNotFound ? .discoveryUnavailable : cause
    }

    private static func atlasCause(_ error: any Error) -> DenErrorCause? {
        if error is AtlasPresentationError { return .discoveryUnavailable }
        guard let atlas = error as? AtlasFilterFeedError else { return nil }
        switch atlas {
        case .atlasUnavailable: return .catalogUnavailable
        case .selectionUnsupported: return .studioFilterUnsupported
        case .atlas(let cause): return addonCause(cause) ?? .catalogPageFailed
        }
    }

    /// Discovery-backed sources: TMDB (the metadata provider) and SIMKL (the optional connection).
    private static func discoveryCause(_ error: any Error) -> DenErrorCause? {
        if let simkl = simklCause(error) { return simkl }
        switch error {
        case TMDBError.missingAPIKey: return .tmdbMissingKey
        case TMDBError.unauthorized: return .tmdbKeyRejected
        case TMDBError.rateLimited: return .tmdbRateLimited
        case TMDBError.temporarilyUnavailable: return .tmdbBusy
        case TMDBError.notFound: return .tmdbNotFound
        case TMDBError.server, TMDBError.unexpectedStatus: return .tmdbTrouble
        case TMDBError.transport: return .tmdbUnreachable
        default: return nil
        }
    }

    /// SIMKL. A rejected token, a rate limit and an outage are three different things to do (#33).
    private static func simklCause(_ error: any Error) -> DenErrorCause? {
        switch error {
        case SimklError.notConfigured: return .simklNotConfigured
        case SimklError.unauthorized: return .simklRejected
        case SimklError.rateLimited: return .simklRateLimited
        case SimklError.http(let code): return .simklError(code)
        case SimklError.transport: return .simklUnreachable
        case SimklError.decoding: return .simklUnreadable
        // Not a failure: the write landed, and SIMKL simply could not match part of what it was sent.
        case SimklError.unresolved(let buckets): return .simklUnmatched(buckets)
        default: return nil
        }
    }

    /// Own-library servers (M2-05/06). Auth vs reachability vs version-drift are different fixes,
    /// so the AddServer screen can tell the user which knob to turn.
    private static func ownServerCause(_ error: any Error) -> DenErrorCause? {
        if let cause = plexLinkCause(error) { return cause }
        switch error {
        case JellyfinError.unauthorized: return .jellyfinBadLogin
        case JellyfinError.transport: return .jellyfinUnreachable
        case JellyfinError.http(let code): return .jellyfinError(code)
        case JellyfinError.decoding: return .jellyfinUnreadable
        case PlexError.unauthorized: return .plexTokenRejected
        case PlexError.transport: return .plexUnreachable
        case PlexError.http(let code): return .plexError(code)
        case PlexError.decoding: return .plexUnreadable
        default: return nil
        }
    }

    private static func plexLinkCause(_ error: any Error) -> DenErrorCause? {
        switch error {
        case PlexAuth.PlexAuthError.denied: return .plexLinkDenied
        case PlexAuth.PlexAuthError.http(let code): return .plexLinkError(code)
        case PlexAuth.PlexAuthError.badResponse: return .plexLinkUnreadable
        default: return nil
        }
    }

    /// Add-ons (M3). A bad URL / non-manifest / insecure scheme is a user-fixable input, distinct
    /// from the add-on being down.
    private static func addonCause(_ error: any Error) -> DenErrorCause? {
        switch error {
        case AddonError.insecureScheme: return .addonInsecure
        case AddonError.invalidManifest: return .addonInvalidManifest
        case AddonError.responseTooLarge: return .addonTooLarge
        case AddonError.transport: return .addonUnreachable
        case AddonError.timedOut: return .addonTimedOut
        case AddonError.http(let code): return .addonError(code)
        case AddonError.decoding: return .addonUnreadable
        default: return nil
        }
    }

    private static func networkCause(_ error: URLError) -> DenErrorCause {
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed: return .offline
        case .timedOut: return .timedOut
        case .networkConnectionLost: return .connectionLost
        case .cannotFindHost, .cannotConnectToHost: return .serverUnreachable
        default: return .network
        }
    }
}

extension DenErrorCause {
    /// The copy for this cause in the given locale. Every literal is a catalog key, and each is passed straight
    /// to `AppLocalization` so `scripts/check-localizations.mjs` finds it.
    func message(locale: Locale) -> String {
        networkMessage(locale: locale)
            ?? catalogMessage(locale: locale)
            ?? tmdbMessage(locale: locale)
            ?? simklMessage(locale: locale)
            ?? jellyfinMessage(locale: locale)
            ?? plexMessage(locale: locale)
            ?? addonMessage(locale: locale)
            ?? AppLocalization.string("Something went wrong loading this.", locale: locale)
    }

    private func networkMessage(locale: Locale) -> String? {
        switch self {
        case .offline: AppLocalization.string("You’re offline. Check your connection.", locale: locale)
        case .timedOut: AppLocalization.string("The request timed out. Try again.", locale: locale)
        case .connectionLost: AppLocalization.string("The connection dropped. Try again.", locale: locale)
        case .serverUnreachable:
            AppLocalization.string("Couldn’t reach the server. Check the address.", locale: locale)
        case .network: AppLocalization.string("A network error occurred. Try again.", locale: locale)
        case .unreadableResponse:
            AppLocalization.string("Couldn’t read the response — the service may be having issues.", locale: locale)
        default: nil
        }
    }

    private func catalogMessage(locale: Locale) -> String? {
        switch self {
        case .discoveryUnavailable:
            AppLocalization.string(
                "The discovery service didn’t answer. Check your connection and try again.", locale: locale)
        case .catalogUnavailable:
            AppLocalization.string("The catalog service isn’t available right now. Try again shortly.", locale: locale)
        case .studioFilterUnsupported:
            AppLocalization.string(
                "This catalog service can’t apply the studio filter. Update it and try again.", locale: locale)
        case .catalogPageFailed:
            AppLocalization.string(
                "The catalog service couldn’t load this page. Try again shortly.", locale: locale)
        default: nil
        }
    }

    private func tmdbMessage(locale: Locale) -> String? {
        switch self {
        case .tmdbMissingKey:
            AppLocalization.string("Add your TMDB API key in Settings to enable discovery.", locale: locale)
        case .tmdbKeyRejected:
            AppLocalization.string("Your TMDB key was rejected. Check it in Settings.", locale: locale)
        case .tmdbRateLimited:
            AppLocalization.string("TMDB is rate-limiting requests. Try again in a moment.", locale: locale)
        case .tmdbBusy: AppLocalization.string("TMDB is busy right now. Try again in a moment.", locale: locale)
        case .tmdbNotFound: AppLocalization.string("That title couldn’t be found on TMDB.", locale: locale)
        case .tmdbTrouble:
            AppLocalization.string("TMDB is having trouble right now. Try again shortly.", locale: locale)
        case .tmdbUnreachable: AppLocalization.string("Couldn’t reach TMDB. Check your connection.", locale: locale)
        default: nil
        }
    }

    private func simklMessage(locale: Locale) -> String? {
        switch self {
        case .simklNotConfigured:
            AppLocalization.string(
                "SIMKL isn’t set up in this build — a SIMKL client ID is needed to connect.", locale: locale)
        case .simklRejected:
            AppLocalization.string(
                "SIMKL rejected this connection. Disconnect it and connect again to sign in.", locale: locale)
        case .simklRateLimited:
            AppLocalization.string("SIMKL is rate-limiting requests. Try again in a moment.", locale: locale)
        case .simklError(let code):
            AppLocalization.format(
                "SIMKL returned an error (%lld). Try again shortly.", locale: locale, arguments: [Int64(code)])
        case .simklUnreachable: AppLocalization.string("Couldn’t reach SIMKL. Check your connection.", locale: locale)
        case .simklUnreadable:
            AppLocalization.string("Couldn’t read SIMKL’s response — the service may be having issues.", locale: locale)
        case .simklUnmatched(let buckets):
            AppLocalization.format(
                "SIMKL couldn’t match some titles (%@). The rest was saved.",
                locale: locale, arguments: [buckets.joined(separator: ", ")])
        default: nil
        }
    }

    private func jellyfinMessage(locale: Locale) -> String? {
        switch self {
        case .jellyfinBadLogin:
            AppLocalization.string("Wrong username or password for that Jellyfin server.", locale: locale)
        case .jellyfinUnreachable:
            AppLocalization.string(
                "Couldn’t reach the Jellyfin server. Check the address and that it’s online.", locale: locale)
        case .jellyfinError(let code):
            AppLocalization.format(
                "The Jellyfin server returned an error (%lld). Check the address and try again.",
                locale: locale, arguments: [Int64(code)])
        case .jellyfinUnreadable:
            AppLocalization.string(
                "Couldn’t read the Jellyfin server’s response — it may be an unsupported version.", locale: locale)
        default: nil
        }
    }

    private func plexMessage(locale: Locale) -> String? {
        switch self {
        case .plexTokenRejected:
            AppLocalization.string("That Plex token was rejected. Check it and try again.", locale: locale)
        case .plexUnreachable:
            AppLocalization.string(
                "Couldn’t reach the Plex server. Check the address and that it’s online.", locale: locale)
        case .plexError(let code):
            AppLocalization.format(
                "The Plex server returned an error (%lld). Check the address and try again.",
                locale: locale, arguments: [Int64(code)])
        case .plexUnreadable:
            AppLocalization.string(
                "Couldn’t read the Plex server’s response — it may be an unsupported version.", locale: locale)
        case .plexLinkDenied: AppLocalization.string("Plex denied this link request. Try a new code.", locale: locale)
        case .plexLinkError(let code):
            AppLocalization.format(
                "Plex returned an error (%lld) while linking. Try again shortly.",
                locale: locale, arguments: [Int64(code)])
        case .plexLinkUnreadable:
            AppLocalization.string("Couldn’t read Plex’s link response. Try again shortly.", locale: locale)
        default: nil
        }
    }

    private func addonMessage(locale: Locale) -> String? {
        switch self {
        case .addonInsecure: AppLocalization.string("Add-ons must use a secure https address.", locale: locale)
        case .addonInvalidManifest:
            AppLocalization.string(
                "That URL didn’t return a valid add-on. Check you copied the whole manifest link.", locale: locale)
        case .addonTooLarge:
            AppLocalization.string(
                "The add-on sent an unexpectedly large response and was ignored.", locale: locale)
        case .addonUnreachable:
            AppLocalization.string("Couldn’t reach the add-on. Check the URL and that it’s online.", locale: locale)
        case .addonTimedOut: AppLocalization.string("The add-on timed out. Try again.", locale: locale)
        case .addonError(let code):
            AppLocalization.format(
                "The add-on returned an error (%lld).", locale: locale, arguments: [Int64(code)])
        case .addonUnreadable:
            AppLocalization.string(
                "Couldn’t read the add-on’s response — it may be an unsupported version.", locale: locale)
        default: nil
        }
    }
}
