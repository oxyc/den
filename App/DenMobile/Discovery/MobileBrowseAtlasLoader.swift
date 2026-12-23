import DenKit
import DenLibraryClient

enum MobileBrowseAtlasLoader {
    private struct PreparedRequest: Sendable {
        let records: [LibraryRecord]
        let personal: [HomePersonalRows.Seed]
    }

    @MainActor
    static func load(
        state: MobileAppState, library: LibraryModel, kind: MobileBrowseView.Kind,
        context: MobileContentContext, activity: @MainActor () -> MobilePresentationActivity
    ) async -> MobileAtlasContent? {
        guard !Task.isCancelled, activity().allowsWork,
              context.isCurrent(in: state, library: library) else { return nil }
        let records = library.allActiveRecords
        let mediaType = kind.mediaType
        let preparation = Task.detached(priority: .userInitiated) { prepareRequest(records, mediaType: mediaType) }
        let prepared = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        await MobilePresentationWorkAudit.waitBeforeNetwork(surface: "browse-atlas")
        guard let prepared, !Task.isCancelled, activity().allowsWork,
              context.isCurrent(in: state, library: library) else { return nil }
        let preferences = state.pairedLibrarySession?.playbackPreferences
        let request = MobileAtlasHomeRequest(
            surface: kind == .movies ? .movies : .series,
            hydrationScope: "browse:\(context.authority):\(kind.rawValue)",
            records: prepared.records,
            services: preferences?.servicePicks ?? [],
            hide: RecommendRequest.Hide(
                minYear: preferences?.minimumReleaseYear,
                genres: preferences?.excludedGenreIDs.sorted() ?? [],
                languages: preferences?.excludedLanguages.sorted() ?? [],
                anime: preferences?.hideAnime ?? false
            ),
            personal: prepared.personal
        )
        guard !Task.isCancelled, activity().allowsWork,
              context.isCurrent(in: state, library: library) else { return nil }
        MobilePresentationWorkAudit.record(.resolve, surface: "browse-atlas")
        guard let loaded = await state.atlasHome(request), !Task.isCancelled, activity().allowsWork,
              context.isCurrent(in: state, library: library) else { return nil }
        return loaded
    }

    /// Home's seed rule (`HomePersonalRows.seeds`) over this tab's own type: the two most recent watched or liked
    /// titles and the two most recently watchlisted, so a watchlisted or disliked title never heads "Because you
    /// watched".
    nonisolated private static func prepareRequest(_ records: [LibraryRecord], mediaType: MediaType) -> PreparedRequest? {
        guard !Task.isCancelled else { return nil }
        let sorted = HomePersonalRows.byRecency(records.filter { $0.id.mediaType == mediaType })
        guard !Task.isCancelled else { return nil }
        return PreparedRequest(records: records, personal: HomePersonalRows.seeds(sorted))
    }
}
