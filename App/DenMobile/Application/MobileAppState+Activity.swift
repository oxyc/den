import DenKit
import DenLibraryClient
import Foundation

struct MobileManageableActivityProfile: Identifiable, Hashable {
    let id: String
    let name: String
    let isKid: Bool
}

private final class WeakMobileStateBox: @unchecked Sendable {
    weak var state: MobileAppState?
    weak var library: LibraryModel?

    init(state: MobileAppState, library: LibraryModel) {
        self.state = state
        self.library = library
    }
}

extension MobileAppState {
    func configureAddonActivity() {
        addonActivity.configure(
            baseURL: { [weak self] in
                self?.addonRead.addons.first?.baseURL ?? self?.lastKnownActivityBaseURL
            },
            addons: { [weak self] in
                self?.addonRead.addons.map(\.addon) ?? []
            },
            isOnline: { [weak self] in
                self?.isActivityNetworkOnline ?? true
            },
            onUpdateRequired: { [weak self] in
                guard let self, let paired = self.pairedLibrarySession else { return }
                let namespaceID = paired.namespaceID
                Task { await paired.rememberUpdateRequired(nil, for: namespaceID) }
            }
        )
    }

    func noteAddonActivityBaseURL(_ baseURL: URL?) {
        lastKnownActivityBaseURL = baseURL
    }

    func activeActivityProfileID() -> String? {
        if let paired = pairedLibrarySession, paired.status == .ready {
            if paired.activeProfile?.role == .visitor { return nil }
            return paired.activeProfile?.id.rawValue ?? "owner"
        }
        if localLibrary != nil {
            return "owner"
        }
        return nil
    }

    func bindAddonActivityForActiveLibrary() {
        if let paired = pairedLibrarySession, paired.status == .ready, let lib = paired.library {
            let liveProfileIDs = Set(
                paired.profileChoices.filter { $0.role != .visitor }.map(\.id.rawValue)
            )
            if !liveProfileIDs.isEmpty {
                addonActivity.purgeProfiles(keeping: liveProfileIDs)
            }
            let isVisitor = paired.activeProfile?.role == .visitor
            let profileID = isVisitor ? nil : (paired.activeProfile?.id.rawValue ?? "owner")
            bindAddonActivity(
                library: lib,
                episodes: paired.episodes,
                profileID: profileID
            )
            if let profileID {
                Task { [weak self, weak paired] in
                    guard let self, let paired, self.pairedLibrarySession === paired else { return }
                    let bases = await paired.addonReadBases()
                    self.noteAddonActivityBaseURL(bases.first)
                    if let base = bases.first {
                        _ = await self.addonActivity.refreshSettings(profileID: profileID, baseURL: base)
                    }
                }
            }
            return
        }
        if let lib = localLibrary {
            bindAddonActivity(library: lib, episodes: localEpisodes, profileID: "owner")
            Task { [weak self] in
                guard let self else { return }
                let bases = await self.localAddonReadBases()
                self.noteAddonActivityBaseURL(bases.first)
                if let base = bases.first {
                    _ = await self.addonActivity.refreshSettings(profileID: "owner", baseURL: base)
                }
            }
        }
    }

    private func bindAddonActivity(
        library: LibraryModel,
        episodes: EpisodeLibraryModel?,
        profileID: String?
    ) {
        let addonStore = addonRead.stateStore(for: self, library: library)
        guard let profileID, !AddonActivityEvent.isVisitorProfile(profileID) else {
            library.onLocalLibraryActivity = nil
            addonStore.onLocalSavedChange = nil
            if let episodes { Task { await episodes.setOnLocalEpisodeActivity(nil) } }
            return
        }
        library.onLocalLibraryActivity = { [weak self, weak library] pushes in
            self?.captureMobileLibraryActivity(pushes, library: library, profileID: profileID)
        }
        if let episodes {
            bindMobileEpisodeActivity(episodes, library: library, profileID: profileID)
        }
        addonStore.onLocalSavedChange = { [weak self] identity, saved in
            self?.captureMobileAddonSavedChange(identity, saved: saved, profileID: profileID)
        }
    }

    private func captureMobileLibraryActivity(_ pushes: [PendingPush], library: LibraryModel?, profileID: String) {
        guard let library else { return }
        addonActivity.capturePendingPushes(
            pushes,
            profileID: profileID,
            policyAllowedForTitle: { [weak library] id in library?.permitsPresentation(id) == true },
            resolveIMDb: { [weak self] id in await self?.resolveIMDbIDForActivity(id) }
        )
    }

    private func bindMobileEpisodeActivity(
        _ episodes: EpisodeLibraryModel,
        library: LibraryModel,
        profileID: String
    ) {
        let service = addonActivity
        let weakState = WeakMobileStateBox(state: self, library: library)
        Task {
            await episodes.setOnLocalEpisodeActivity { events in
                Task { @MainActor in
                    guard let state = weakState.state, let lib = weakState.library else { return }
                    service.captureTrackerEvents(
                        events,
                        profileID: profileID,
                        policyAllowedForTitle: { [weak lib] id in lib?.permitsPresentation(id) == true },
                        resolveIMDb: { [weak state] id in await state?.resolveIMDbIDForActivity(id) }
                    )
                }
            }
        }
    }

    private func captureMobileAddonSavedChange(
        _ identity: AddonContentIdentity,
        saved: Bool,
        profileID: String
    ) {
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

    func resolveIMDbIDForActivity(_ id: MediaIdentifier) async -> String? {
        guard let ids = try? await discoveryClient.externalIDs(id) else { return nil }
        return ids.imdb?.rawValue
    }

    func manageableActivityProfiles() -> [MobileManageableActivityProfile] {
        if let paired = pairedLibrarySession, paired.status == .ready {
            guard paired.activeProfile?.role != .visitor else { return [] }
            guard paired.canManageDevices else { return [] }
            let ownerID = paired.activeProfile?.id.rawValue ?? "owner"
            let ownerName = paired.activeProfile?.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var result = [
                MobileManageableActivityProfile(
                    id: ownerID,
                    name: (ownerName?.isEmpty == false ? ownerName! : String(localized: "Owner")),
                    isKid: false
                )
            ]
            for choice in paired.profileChoices where choice.role == .kid && choice.id.rawValue != ownerID {
                let name = choice.name.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(
                    MobileManageableActivityProfile(
                        id: choice.id.rawValue,
                        name: name.isEmpty ? String(localized: "Kid") : name,
                        isKid: true
                    )
                )
            }
            return result
        }
        return [MobileManageableActivityProfile(id: "owner", name: String(localized: "Owner"), isKid: false)]
    }
}
