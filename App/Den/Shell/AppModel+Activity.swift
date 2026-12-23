import DenKit
import DenLibraryClient
import Foundation

extension AppModel {
    struct ManageableActivityProfile: Identifiable, Hashable {
        let id: String
        let name: String
        let isKid: Bool
    }

    func configureAddonActivity() {
        addonActivity.configure(
            baseURL: { [weak self] in self?.addonReadBases().first },
            addons: { [weak self] in self?.addonReadCatalogs.addons.map(\.addon) ?? [] },
            isOnline: { [weak self] in self?.isNetworkOnline ?? true }
        )
        household.observeProfileActivation { [weak self] profile in
            self?.bindAddonActivity(to: profile)
        }
        household.observeProfilePurge { [weak self] identity in
            self?.addonActivity.purgeProfile(identity.rawValue)
        }
    }

    func setNetworkOnline(_ online: Bool) {
        let wasOnline = isNetworkOnline
        isNetworkOnline = online
        if online, !wasOnline {
            addonActivity.connectivityRestored()
        }
    }

    func bindAddonActivity(to profile: ProfileSession) {
        if profile.mode == .visitor {
            profile.library.onLocalLibraryActivity = nil
            profile.episodeProgress.onEpisodeActivity = nil
            profile.addonState.onLocalSavedChange = nil
            return
        }
        let profileID = profile.identity.rawValue
        profile.library.onLocalLibraryActivity = { [weak self, weak profile] pushes in
            self?.captureLocalLibraryActivity(pushes, profile: profile, profileID: profileID)
        }
        profile.episodeProgress.onEpisodeActivity = { [weak self, weak profile] events in
            self?.captureLocalEpisodeActivity(events, profile: profile, profileID: profileID)
        }
        profile.addonState.onLocalSavedChange = { [weak self, weak profile] identity, saved in
            self?.captureLocalAddonSavedChange(identity, saved: saved, profile: profile, profileID: profileID)
        }
        guard addonReadBases().first != nil else { return }
        profile.runtime.replaceTask(named: "addon-activity.settings") { [weak self] fence in
            guard let self, fence.isCurrent else { return }
            _ = await self.addonActivity.refreshSettings(profileID: profileID)
        }
    }

    private func captureLocalLibraryActivity(_ pushes: [PendingPush], profile: ProfileSession?, profileID: String) {
        guard let profile, profile.mode != .visitor else { return }
        addonActivity.capturePendingPushes(
            pushes,
            profileID: profileID,
            policyAllowedForTitle: { [weak profile] id in profile?.library.permitsPresentation(id) == true },
            resolveIMDb: { [weak self] id in await self?.resolveIMDbID(for: id) }
        )
    }

    private func captureLocalEpisodeActivity(_ events: [TrackerEvent], profile: ProfileSession?, profileID: String) {
        guard let profile, profile.mode != .visitor else { return }
        addonActivity.captureTrackerEvents(
            events,
            profileID: profileID,
            policyAllowedForTitle: { [weak profile] id in profile?.library.permitsPresentation(id) == true },
            resolveIMDb: { [weak self] id in await self?.resolveIMDbID(for: id) }
        )
    }

    private func captureLocalAddonSavedChange(
        _ identity: AddonContentIdentity,
        saved: Bool,
        profile: ProfileSession?,
        profileID: String
    ) {
        guard let profile, profile.mode != .visitor else { return }
        let kind: AddonActivityKind = saved ? .save : .remove
        let now = AddonActivityEvent.nowMillis()
        addonActivity.capture(
            profileID: profileID,
            policyAllowed: true,
            kind: kind,
            content: identity,
            locator: .addonContent(identity),
            eventID: "addon-save:\(identity.storageKey):\(kind.rawValue):\(now)",
            occurredAt: now
        )
    }

    func resolveIMDbID(for id: MediaIdentifier) async -> String? {
        guard let bundle = try? await discovery.detail(id) else { return nil }
        return bundle.imdb?.rawValue
    }

    func manageableActivityProfiles() -> [ManageableActivityProfile] {
        let entries = profileLibrarySessions?.directory?.entries.values
            .filter { !$0.isDeleted }
            .sorted { $0.id.rawValue < $1.id.rawValue } ?? []
        switch activeProfile.mode {
        case .visitor:
            return []
        case .kid:
            let id = activeProfile.identity.rawValue
            let name = entries.first { $0.id.rawValue == id }?.display.name
                ?? String(localized: "Kid")
            return [ManageableActivityProfile(id: id, name: name, isKid: true)]
        case .owner:
            var list: [ManageableActivityProfile] = []
            let ownerID = activeProfile.identity.rawValue
            let ownerName = entries.first { $0.id.rawValue == ownerID }?.display.name
                ?? String(localized: "Owner")
            list.append(ManageableActivityProfile(id: ownerID, name: ownerName, isKid: false))
            for entry in entries where entry.role == .kid && entry.id.rawValue != ownerID {
                list.append(ManageableActivityProfile(id: entry.id.rawValue, name: entry.display.name, isKid: true))
            }
            return list
        }
    }
}
