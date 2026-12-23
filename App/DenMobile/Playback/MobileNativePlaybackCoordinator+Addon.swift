import DenKit
import DenLibraryClient
import Foundation

extension MobileNativePlaybackCoordinator {
    /// Opens neutral Hearth playback for a non-TMDB addon video on iOS without requiring a TMDB `MediaIdentifier`.
    @discardableResult
    // swiftlint:disable:next function_parameter_count
    func beginAddon(
        baseURL: URL,
        metadata: HearthReadMetadata,
        video: HearthReadVideo,
        answer: HearthReadSourceAnswer,
        subtitles: [HearthReadSubtitleTrack] = [],
        selectedOptionID: String? = nil,
        state: MobileAppState,
        library: LibraryModel,
        context: MobileContentContext,
        http: any HTTPClient,
        locale: String = Locale.current.identifier
    ) -> Bool {
        guard context.isCurrent(in: state, library: library) else { return false }
        let projection = state.addonRead.projectionContext(for: state, library: library, locale: locale)
        guard projection.policyGate.allows(identity: metadata.identity, minimumAge: metadata.minimumAge) else {
            return false
        }
        let store = state.addonRead.stateStore(for: state, library: library)
        let pairedSession = state.pairedLibrarySession.flatMap { $0.library === library ? $0 : nil }
        guard let plan = makeAddonPlan(
            baseURL: baseURL, metadata: metadata, video: video, answer: answer,
            subtitles: subtitles, selectedOptionID: selectedOptionID,
            store: store, session: pairedSession, library: library, http: http, locale: locale
        ) else { return false }
        let isLive = plan.addonIsLive
        let resume = isLive ? 0 : (store.progress(for: video.identity)?.seconds ?? 0)
        let displayItem = MediaItem(
            identifier: MediaIdentifier(0, .movie),
            title: video.title ?? metadata.name,
            overview: video.overview ?? metadata.facts.description ?? "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let session = MobileNativePlayerSession(
            plan: plan, item: displayItem, episode: nil, startAt: resume,
            state: state, library: library, context: context,
            session: pairedSession, metadataAuthorityRevision: pairedSession?.metadataAuthorityRevision,
            presentation: nil, preferences: pairedSession?.playbackPreferences ?? .init(),
            backend: makeAddonBackend(), sharePlay: sharePlayForAddon,
            persistFinalReceipt: { operation in await operation() },
            persistProgressReceipt: { operation in await operation() }
        )
        presentAddonPlayer(session)
        return true
    }

    // swiftlint:disable:next function_parameter_count
    private func makeAddonPlan(
        baseURL: URL, metadata: HearthReadMetadata, video: HearthReadVideo,
        answer: HearthReadSourceAnswer, subtitles: [HearthReadSubtitleTrack],
        selectedOptionID: String?, store: AddonContentStateStore,
        session: PairedLibrarySession?, library: LibraryModel,
        http: any HTTPClient, locale: String
    ) -> MobilePlaybackPlan? {
        var playable = answer.playableSources(baseURL: baseURL)
        if let selectedOptionID,
           let index = playable.firstIndex(where: { $0.option.sourceOptionID == selectedOptionID }),
           index > 0 {
            playable.insert(playable.remove(at: index), at: 0)
        }
        let candidates: [MobilePlaybackPlan.Candidate] = playable.enumerated().compactMap { offset, entry in
            guard let syntheticURL = URL(string: "https://addon.local/source/\(offset)") else { return nil }
            let stream = StreamCandidate(
                id: entry.option.sourceOptionID, origin: .addon, url: syntheticURL,
                title: entry.option.displayTitle, container: .unknown
            )
            return MobilePlaybackPlan.Candidate(
                stream: stream, isReady: entry.option.readiness == .ready,
                bingeGroup: entry.option.bingeGroup, hearthPlaybackSource: entry.source,
                sizeBytes: entry.option.sizeBytes
            )
        }
        guard let first = playable.first, !candidates.isEmpty else { return nil }
        let choice = MobilePlaybackSource(
            id: first.option.sourceOptionID, label: first.option.displayTitle,
            detail: first.option.description,
            facts: .init(sizeBytes: first.option.sizeBytes, readiness: first.option.readiness),
            primaryAction: .play, usesSourcePresentation: true
        )
        let addonSubtitles: [AddonSubtitle] = (subtitles + first.option.subtitles).compactMap { track in
            guard let url = track.deliveryURL else { return nil }
            return AddonSubtitle(id: track.id, url: url, language: track.language, release: track.label)
        }
        let externalSubtitles = addonSubtitles.enumerated().map {
            MobileExternalSubtitle(id: "external-subtitle-\($0.offset)", language: $0.element.language,
                                   detail: $0.element.release)
        }
        let delivery: HearthPlaybackClient.Delivery = OriginRoutes.shared.reachesHome ? .lan : .remote
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: locale, delivery: delivery,
            capabilityChecks: .shared
        )
        let callbacks = Self.addonStateCallbacks(store: store, session: session, library: library)
        return MobilePlaybackPlan(
            choice: choice, candidates: candidates,
            externalSubtitles: externalSubtitles,
            subtitleCapability: addonSubtitles.isEmpty
                ? nil : MobileSubtitleCapability(subtitles: addonSubtitles, http: http),
            hearthPlayback: controller, hearthContinuityID: first.option.bingeGroup,
            addonVideo: video.identity, addonIsLive: video.isLive || metadata.behavior.isLive,
            onAddonProgress: callbacks.onProgress,
            onAddonReceipt: callbacks.onReceipt
        )
    }

    private struct AddonStateCallbacks {
        let onProgress: @MainActor (AddonVideoIdentity, Double, Double) async -> Void
        let onReceipt: @MainActor (AddonPlaybackReceipt) async -> Void
    }

    private static func addonStateCallbacks(
        store: AddonContentStateStore, session: PairedLibrarySession?, library: LibraryModel
    ) -> AddonStateCallbacks {
        AddonStateCallbacks(
            onProgress: { [weak store, weak session, weak library] addonVideo, fraction, seconds in
                guard let store,
                      let entry = store.setProgress(addonVideo, fraction: fraction, seconds: seconds, notify: false),
                      let session, let library, session.activeProfile?.role != .visitor else { return }
                _ = await session.recordAddonStateEntry(key: entry.0, value: entry.1, from: library)
            },
            onReceipt: { [weak store, weak session, weak library] receipt in
                guard let store else { return }
                let entries = store.recordReceipt(receipt, notify: false)
                guard let session, let library, session.activeProfile?.role != .visitor else { return }
                for (key, value) in entries {
                    _ = await session.recordAddonStateEntry(key: key, value: value, from: library)
                }
            }
        )
    }
}
