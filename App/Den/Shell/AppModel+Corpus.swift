import DenKit
import Foundation

/// Asking den-atlas about the corpus: which addon answers, what vocabulary it uses, what it calls a title,
/// and the labels attached to its titles.
///
/// Lives beside `AppModel` rather than inside it because these four are one conversation with one service —
/// and because the state they publish is read SYNCHRONOUSLY by views composing rows, which is what keeps it
/// on the model rather than in a store of its own.
extension AppModel {
    /// `AtlasIndex`'s artwork step: bare cards hydrated through whichever discovery is current (a new TMDB key
    /// rebuilds it), so its per-session hydration cache answers a row that is rebuilt.
    var artworkHydrator: AtlasIndex.Artwork {
        { [weak self] cards in
            guard let discovery = await MainActor.run(body: { self?.discovery }) else { return cards }
            return await discovery.withArtwork(cards)
        }
    }

    /// Point the corpus questions at a dataset addon, and pull the taxonomy the catalogue needs to compose.
    func useAtlas(_ atlas: AtlasIndex?) {
        atlasRevision &+= 1
        activeProfile.replacePresentationProvider(revision: atlasRevision)
        self.atlas = atlas
        guard let atlas else {
            indexTaxonomy = ([], [])
            return
        }
        let profile = activeProfile
        profile.runtime.replaceTask(named: "discovery.atlas") { [weak self, weak profile] fence in
            let taxonomy = await atlas.taxonomy()
            guard let self, let profile, fence.commit({ self.indexTaxonomy = taxonomy }) else { return }
            // The library's own labels, up front. `topGenres` decides which "Because you watch" rows a
            // screen even BUILDS, so it is read while the catalogue composes and cannot await — and a
            // library with no labels falls back to the IDF heuristic over TMDB's genres, which is the
            // Drama-pollution this label exists to fix.
            await self.ensureLabels(for: profile.discoveryRecords.map(\.id), profile: profile, fence: fence)
        }
    }

    /// Fetch the labels for a set of titles and publish the snapshot, so the synchronous readers see them.
    ///
    /// Awaited rather than fired-and-forgotten wherever the answer decides what a row SHOWS: a genre shelf
    /// filters on the primary genre, so publishing the labels a beat after the page renders would draw the
    /// row and then visibly shrink it. Cheap to call repeatedly — `AtlasIndex` asks only about ids it has no
    /// answer for, so a second page of the same row costs one POST for its own titles and nothing for the
    /// rest.
    func ensureLabels(for identifiers: [MediaIdentifier]) async {
        let profile = activeProfile
        await ensureLabels(for: identifiers, profile: profile, fence: profile.runtime.fence)
    }

    private func ensureLabels(for identifiers: [MediaIdentifier], profile: ProfileSession,
                              fence: ProfileRuntimeFence) async {
        guard fence.isCurrent, let atlas, !identifiers.isEmpty else { return }
        _ = await atlas.labels(for: identifiers)
        let snapshot = await atlas.snapshot()
        fence.commit {
            // Assigned only when atlas learned something: every reader of `indexLabels` redraws on an assignment,
            // and most calls (a Detail page, a row's next page) ask about titles already answered. An unchanged
            // snapshot is the same storage as the one held, so the comparison is a pointer check.
            guard activeProfile === profile, indexLabels != snapshot else { return }
            indexLabels = snapshot
        }
    }

    /// The same, for a caller that cannot await — the snapshot lands when it lands.
    func loadLabels(for identifiers: [MediaIdentifier]) {
        let profile = activeProfile
        profile.runtime.launch { [weak self, weak profile] fence in
            guard let self, let profile else { return }
            await self.ensureLabels(for: identifiers, profile: profile, fence: fence)
        }
    }
}
