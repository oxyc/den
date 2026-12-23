import DenKit
import Foundation

extension PairedPlaybackSettings {
    func addonStateSnapshot() -> AddonContentState {
        AddonContentState.decode(from: groupValues(AddonContentState.rowName))
    }

    func editAddonState(key: String, value: ConfigValue?) -> Bool {
        editGroup(AddonContentState.rowName) { _ in [key: value] }
    }
}

extension PairedLibrarySession {
    /// Active Hearth `/den/<config>` read bases derived from the household's approved manifests.
    public func addonReadBases() async -> [URL] {
        guard status == .ready else { return [] }
        let authority = settingsAuthorityIdentity
        let fenced = { [self] in
            self.status == .ready && self.settingsAuthorityIdentity == authority
        }
        return await performAcrossInFlightSync(while: fenced) { manifests in
            HearthReadClient.readBases(manifests)
        } ?? []
    }

    /// Active profile's `read-resources-v1` projection context for Hearth requests.
    public func addonProjectionContext(interfaceLocale: String) -> HearthReadProjectionContext {
        let profile = activeProfile
        let profileID = profile?.id.rawValue ?? "owner"
        let policy = HearthReadProjectionContext.ContentPolicy(
            maximumAge: profile?.policy.maximumAge,
            unknownRatings: profile?.policy.unknownRatings == .block ? .block : .allow,
            revision: "profile-\(metadataAuthorityRevision)"
        )
        return HearthReadProjectionContext(
            interfaceLocale: interfaceLocale,
            profileID: profileID,
            contentPolicy: policy,
            kidApprovals: []
        )
    }
}
