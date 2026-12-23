import CryptoKit
import DenKit
import Foundation
import Observation

extension PairedLibrarySession {
    /// Change one profile-scoped preference only through the exact currently published library. The
    /// settings actor separately requires a reached-head pull, so retained UI and offline cursor state both fail
    /// closed before a value can be staged.
    @discardableResult
    public func setAutoSkipSegments(_ value: Bool, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.autoSkip(value), from: expectedLibrary)
    }

    @discardableResult
    public func setInterfaceLanguage(_ value: InterfaceLanguage, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.interfaceLanguage(value), from: expectedLibrary)
    }

    @discardableResult
    public func setAutoplayTrailers(_ value: Bool, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.autoplayTrailers(value), from: expectedLibrary)
    }

    @discardableResult
    public func setPreferredAudioLanguage(_ value: String?, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.audioLanguage(value), from: expectedLibrary)
    }

    @discardableResult
    public func setSubtitlePreference(_ value: SubtitlePreferenceChoice,
                                      from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.subtitle(value), from: expectedLibrary)
    }

    @discardableResult
    public func setShownSubtitleLanguages(_ values: [String], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.shownSubtitleLanguages(values), from: expectedLibrary)
    }

    @discardableResult
    public func setMaxSubtitlesPerLanguage(_ value: Int, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.maxSubtitlesPerLanguage(value), from: expectedLibrary)
    }

    @discardableResult
    public func setExcludedGenreIDs(_ values: [Int], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.excludedGenres(values), from: expectedLibrary)
    }

    @discardableResult
    public func setExcludedLanguages(_ values: [String], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.excludedLanguages(values), from: expectedLibrary)
    }

    @discardableResult
    public func setHideAnime(_ value: Bool, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.hideAnime(value), from: expectedLibrary)
    }

    @discardableResult
    public func setHideWatched(_ value: Bool, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.hideWatched(value), from: expectedLibrary)
    }

    @discardableResult
    public func setMinimumReleaseYear(_ value: Int?, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.minimumYear(value), from: expectedLibrary)
    }

    @discardableResult
    public func setEnabledRatingSources(_ values: [RatingSource], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.ratingSources(values), from: expectedLibrary)
    }

    @discardableResult
    public func setShownWarningCategories(_ values: [String], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.warnings(values), from: expectedLibrary)
    }

    @discardableResult
    public func setWatchRegion(_ value: String?, from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.watchRegion(value), from: expectedLibrary)
    }

    @discardableResult
    public func setServicePicks(_ values: [ServicePick], from expectedLibrary: LibraryModel) async -> Bool {
        await updatePlaybackPreference(.servicePicks(values), from: expectedLibrary)
    }

    /// Follow or unfollow a series, film or person (den-spec follows-v1) in the active profile's library.
    @discardableResult
    public func setFollow(_ key: String, _ follow: Bool, from expectedLibrary: LibraryModel) async -> Bool {
        await updateFollows(from: expectedLibrary) { await $0.editFollow(key, follow) }
    }

    /// Mark updates read or dismissed (den-spec follows-v1) in the active profile's library.
    @discardableResult
    public func markUpdates(_ ids: [String], _ mark: UpdateMark, from expectedLibrary: LibraryModel) async -> Bool {
        await updateFollows(from: expectedLibrary) { await $0.editMarks(ids, mark) }
    }

    /// Reads the active profile's synced `addon-state-v1` row (empty for Visitor or before ready).
    public func syncedAddonState() async -> AddonContentState {
        guard active, status == .ready, activeProfile?.role != .visitor,
              let settings = activePlaybackSettings else { return AddonContentState() }
        return await settings.addonStateSnapshot()
    }

    /// Stages a namespaced `addon-state-v1` entry (`c1:`, `v1:`, or `r1:`) for sync on the active profile.
    @discardableResult
    public func recordAddonStateEntry(
        key: String, value: ConfigValue?, from expectedLibrary: LibraryModel
    ) async -> Bool {
        guard activeProfile?.role != .visitor else { return false }
        return await updateFollows(from: expectedLibrary) { await $0.editAddonState(key: key, value: value) }
    }

    /// The same fences as a preference edit: the exact published library and profile, after a reached-head pull.
    private func updateFollows(from expectedLibrary: LibraryModel,
                               _ edit: (PairedPlaybackSettings) async -> Bool) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, library === expectedLibrary,
              playbackPreferences != nil, let settings = activePlaybackSettings else { return false }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        guard await edit(settings) else { return false }
        let snapshot = await settings.snapshot()
        guard current(expectedGeneration), status == .ready, library === expectedLibrary,
              activeProfileAuthority == expectedProfile, activePlaybackSettings === settings,
              let snapshot else { return false }
        playbackPreferences = snapshot
        schedule(immediate: true)
        return true
    }

    private enum PlaybackPreferenceEdit {
        case interfaceLanguage(InterfaceLanguage)
        case autoSkip(Bool)
        case autoplayTrailers(Bool)
        case audioLanguage(String?)
        case subtitle(SubtitlePreferenceChoice)
        case shownSubtitleLanguages([String])
        case maxSubtitlesPerLanguage(Int)
        case excludedGenres([Int])
        case excludedLanguages([String])
        case hideAnime(Bool)
        case hideWatched(Bool)
        case minimumYear(Int?)
        case ratingSources([RatingSource])
        case warnings([String])
        case watchRegion(String?)
        case servicePicks([ServicePick])
    }

    // A closed exhaustive dispatch keeps every public setter on the same authorization/rollback path.
    // swiftlint:disable:next cyclomatic_complexity
    private func updatePlaybackPreference(_ edit: PlaybackPreferenceEdit,
                                          from expectedLibrary: LibraryModel) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, library === expectedLibrary,
              playbackPreferences != nil, let settings = activePlaybackSettings else { return false }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        let receipt: PairedPlaybackSettings.EditReceipt?
        switch edit {
        case .interfaceLanguage(let value): receipt = await settings.editInterfaceLanguage(value)
        case .autoSkip(let value): receipt = await settings.editAutoSkipSegments(value)
        case .autoplayTrailers(let value): receipt = await settings.editAutoplayTrailers(value)
        case .audioLanguage(let value): receipt = await settings.editPreferredAudioLanguage(value)
        case .subtitle(let value): receipt = await settings.editSubtitlePreference(value)
        case .shownSubtitleLanguages(let values): receipt = await settings.editShownSubtitleLanguages(values)
        case .maxSubtitlesPerLanguage(let value): receipt = await settings.editMaxSubtitlesPerLanguage(value)
        case .excludedGenres(let values): receipt = await settings.editExcludedGenreIDs(values)
        case .excludedLanguages(let values): receipt = await settings.editExcludedLanguages(values)
        case .hideAnime(let value): receipt = await settings.editHideAnime(value)
        case .hideWatched(let value): receipt = await settings.editHideWatched(value)
        case .minimumYear(let value): receipt = await settings.editMinimumReleaseYear(value)
        case .ratingSources(let values): receipt = await settings.editEnabledRatingSources(values)
        case .warnings(let values): receipt = await settings.editShownWarningCategories(values)
        case .watchRegion(let value): receipt = await settings.editWatchRegion(value)
        case .servicePicks(let values): receipt = await settings.editServicePicks(values)
        }
        guard let receipt else { return false }
        let snapshot = await settings.snapshot()
        guard current(expectedGeneration), status == .ready, library === expectedLibrary,
              activeProfileAuthority == expectedProfile, activePlaybackSettings === settings,
              let snapshot else {
            await settings.rollback(receipt)
            return false
        }
        playbackPreferences = snapshot
        presentationInterfaceLanguage = snapshot.interfaceLanguage
        do {
            try profileAuthoritySnapshots.updateInterfaceLanguage(snapshot.interfaceLanguage)
        } catch {
            // Never retain a stale language for an offline optimistic launch.
            profileAuthoritySnapshots.clear()
        }
        schedule(immediate: true)
        return true
    }

    var activePlaybackSettings: PairedPlaybackSettings? {
        if let profileRuntime { return profileRuntime.playbackSettings }
        return library === activityModel ? legacyPlaybackSettings : nil
    }

    func refreshPlaybackPreferences(from settings: PairedPlaybackSettings, expected: UInt64,
                                    expectedLibrary: LibraryModel) async {
        let snapshot = await settings.snapshot()
        guard current(expected) else { return }
        if let runtime = profileRuntime {
            guard runtime.library === expectedLibrary, runtime.playbackSettings === settings else { return }
        } else {
            guard expectedLibrary === activityModel, settings === legacyPlaybackSettings else { return }
        }
        guard library == nil || library === expectedLibrary else { return }
        // A pass that couldn't authorize (offline, malformed) has no snapshot and keeps the ceiling already applied.
        if profileRuntime == nil, let snapshot {
            guard await applyLegacyCeiling(snapshot, expected: expected) else { return }
        }
        playbackPreferences = snapshot
        if let language = snapshot?.interfaceLanguage { presentationInterfaceLanguage = language }
        trackerConnections = settings.trackerSnapshot() ?? []
    }

    /// Applies a profile-less household's legacy `den.maturityCeiling` (the TV's `ParentalControls` rule) to the
    /// legacy resolver. A changed ceiling or region is a new policy scope: it revokes every admitted title and the
    /// rich metadata cached under the old one, then re-admits titles whose ratings clear it. False when the session
    /// moved on or the revocation couldn't be committed (the activity is then closed).
    private func applyLegacyCeiling(_ preferences: PairedPlaybackPreferences, expected: UInt64) async -> Bool {
        let prior = legacyMetadata.currentScope()
        let scope = legacyMetadata.activateLegacy(
            identity: "legacy:\(namespaceID)", ceiling: preferences.maturityCeiling,
            region: preferences.watchRegion ?? Locale.current.region?.identifier
        )
        guard prior != scope else { return true }
        advanceMetadataAuthority()
        guard authorizePresentation(legacyMetadata, library: activityModel) != nil else {
            closeActivity(as: .unavailable)
            return false
        }
        do { try await legacyEpisodes.authorizeMetadata(scope: scope) } catch {
            closeActivity(as: .unavailable)
            return false
        }
        await activityModel.refresh(waitForDisplay: true)
        return current(expected)
    }
}
