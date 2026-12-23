import DenKit
import Foundation

extension AppModel {
    var addonState: AddonContentStateStore { activeProfile.addonState }

    func addonReadBases() -> [URL] {
        HearthReadClient.readBases(addonStore.manifestURLs)
    }

    func addonProjectionContext(locale: String? = nil) -> HearthReadProjectionContext {
        let profile = activeProfile
        let resolvedLocale = locale ?? preferences.interfaceLanguage.localeIdentifier
        let policy = HearthReadProjectionContext.ContentPolicy(
            maximumAge: profile.contentPolicy?.maximumAge,
            unknownRatings: profile.contentPolicy?.unknownRatings == .block ? .block : .allow,
            revision: profile.runtimeAuthorityID
        )
        return HearthReadProjectionContext(
            interfaceLocale: resolvedLocale,
            profileID: profile.identity.rawValue,
            contentPolicy: policy,
            kidApprovals: []
        )
    }

    func refreshAddonReadCatalogs(locale: String? = nil) async {
        let bases = addonReadBases()
        await addonReadCatalogs.refresh(
            bases: bases,
            context: addonProjectionContext(locale: locale),
            http: http
        )
        if activeProfile.mode != .visitor, !bases.isEmpty {
            _ = await addonActivity.refreshSettings(profileID: activeProfile.identity.rawValue, baseURL: bases.first)
        }
    }
}
