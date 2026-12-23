import DenKit
import Foundation

extension DetailModel {
    /// The title's iconic studios, then "More from <studio>" for the first of them.
    func loadStudios() async {
        guard !studioLookupBusy, let atlas = index().atlas else { return }
        let generation = studioGeneration
        studioLookupBusy = true
        defer { if generation == studioGeneration { studioLookupBusy = false } }
        let loaded: [AtlasStudio]
        do {
            switch try await atlas.studioLookup(for: id) {
            case .unsupported: loaded = []
            case .available(let studios): loaded = studios
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == studioGeneration, index().atlas === atlas else { return }
            studioRecovery = .lookup
            studioLookupFailed = true
            DenLog.shared.warning(.addon, "atlas studios for \(id) failed: \(error)")
            return
        }
        guard generation == studioGeneration, index().atlas === atlas else { return }
        relatedRows.removeAll { $0.id == Self.studioRowID }
        studios = loaded
        studioLookupFailed = false
        studioRecovery = nil
        studioFeed = nil
        studioFeedPage = 0
        guard let studio = studios.first else { return }
        studioFeed = AtlasFilterFeed(allTypes: [AtlasFilterItem("studio", studio.id)], atlas: atlas)
        await loadFirstStudioPage(atlas: atlas, studio: studio, generation: generation)
    }

    private func loadFirstStudioPage(atlas: AtlasIndex, studio: AtlasStudio, generation: UInt64) async {
        let items: [MediaItem]
        do {
            items = try await nextStudioPage(admit: { $0 })
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == studioGeneration, index().atlas === atlas else { return }
            studioRecovery = .firstPage
            studioLookupFailed = true
            return
        }
        guard generation == studioGeneration, index().atlas === atlas else { return }
        studioRecovery = nil
        studioLookupFailed = false
        guard !items.isEmpty else { return }
        let row = MediaRow(id: Self.studioRowID, heading: .person("more_from", name: studio.name), items: items)
        guard !relatedRows.contains(where: { $0.id == row.id }) else { return }
        insertLeading(row)
    }

    /// Retry only the failed substep. Duplicate activations coalesce through `studioLookupBusy`.
    func retryStudios() async {
        guard studioLookupFailed, !studioLookupBusy else { return }
        switch studioRecovery {
        case .lookup:
            await loadStudios()
        case .firstPage:
            guard let atlas = index().atlas, let studio = studios.first else { return }
            let generation = studioGeneration
            studioLookupBusy = true
            defer { if generation == studioGeneration { studioLookupBusy = false } }
            await loadFirstStudioPage(atlas: atlas, studio: studio, generation: generation)
        case nil:
            return
        }
    }

    func retireStudioRecovery() {
        studioGeneration &+= 1
        studioLookupBusy = false
    }

    /// Retire every optional detail-lane recovery under the same title/profile lifetime.
    func retireDetailRecovery() {
        retireStudioRecovery()
        retireVersionsRecovery()
        retireMaturityRecovery()
    }

    nonisolated static let studioRowID = "studio"

    /// The next page from the retained studio feed. Its cursor advances only after a successful response, so the
    /// initial recovery and PosterRow continuation Retry both ask the exact failed page without duplicating cards.
    func nextStudioPage(admit: ([MediaItem]) -> [MediaItem]) async throws -> [MediaItem] {
        guard let studioFeed, case .loaded(let bundle) = state else { return [] }
        let members = await franchiseMembers(of: bundle)
        while true {
            let requestedPage = studioFeedPage + 1
            let raw: [MediaItem]
            do {
                raw = try await studioFeed.page(requestedPage)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                DenLog.shared.warning(.addon, "more from studio: page \(requestedPage) failed: \(error)")
                throw error
            }
            studioFeedPage = requestedPage
            guard !raw.isEmpty else { return [] }
            let kept = raw.filter { $0.identifier != id && !members.contains($0.identifier) }
            let shown = admit(kept)
            if !shown.isEmpty { return shown }
        }
    }
}
