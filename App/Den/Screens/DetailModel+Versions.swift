import DenKit
import Foundation

extension DetailModel {
    nonisolated static let versionsRowID = "versions"
    nonisolated static let suggestionsRowID = "you-might-also-like"

    /// The rows above the person rows, top to bottom: the franchise (atlas's or TMDB's collection), Other
    /// versions, More Like This, You Might Also Like, then More from <studio>. Each loads on its own task, so each goes in by rank
    /// rather than by when it landed. nil for every other row, which sits below them.
    nonisolated static func leadingRank(_ rowID: String) -> Int? {
        if rowID.hasPrefix("franchise-") || rowID.hasPrefix("collection-") { return 0 }
        return [versionsRowID, "more-like-this", suggestionsRowID, studioRowID].firstIndex(of: rowID).map { $0 + 1 }
    }

    /// The line under a version's title: its year and the franchise it comes with ("Wallander (Sweden)"), else
    /// "Remake" for a remake; nil (the year alone) otherwise.
    nonisolated static func versionCaption(_ item: MediaItem, remake: Bool, label: String? = nil,
                                           locale: Locale) -> PosterCaption? {
        guard let note = label.map(VersionNote.franchise) ?? (remake ? .remake : nil) else { return nil }
        let caption = AppLocalization.versionCaption(year: item.year, note: note, locale: locale)
        return PosterCaption(text: caption.text, spoken: caption.spoken)
    }

    /// "Other versions": atlas's remakes and other adaptations of the same source, in its order, below the
    /// franchise. A transient failure leaves a prior authoritative row untouched and exposes only this lane's
    /// Retry; a successful empty answer or legacy 404 authoritatively clears it.
    func loadVersions(_ bundle: DetailBundle) async {
        guard !versionsLookupBusy, let atlas = index().atlas else { return }
        let generation = versionsGeneration
        versionsLookupBusy = true
        defer { if generation == versionsGeneration { versionsLookupBusy = false } }

        let versions: [AtlasVersion]
        do {
            versions = try await atlas.versionsThrowing(for: id)
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == versionsGeneration, index().atlas === atlas else { return }
            versionsRetryBundle = bundle
            versionsLookupFailed = true
            DenLog.shared.warning(.addon, "atlas versions for \(id) failed: \(error)")
            return
        }
        guard generation == versionsGeneration, index().atlas === atlas else { return }

        var members: Set<MediaIdentifier> = []
        if !versions.isEmpty { members = await franchiseMembers(of: bundle) }
        guard !Task.isCancelled, generation == versionsGeneration, index().atlas === atlas else { return }
        let kept = versions.filter {
            $0.item.identifier != id && !members.contains($0.item.identifier) && !$0.item.title.isEmpty
        }
        let row = MediaRow(id: Self.versionsRowID,
                           heading: .fixed("shelf.other_versions", "Other Versions"),
                           items: kept.map(\.item))
        relatedRows.removeAll { $0.id == Self.versionsRowID }
        remakes = Set(kept.filter { $0.kind == .remake }.map(\.item.identifier))
        versionLabels = Dictionary(kept.compactMap { version in
            version.label.map { (version.item.identifier, $0) }
        }) { first, _ in first }
        if !kept.isEmpty { insertLeading(row) }
        versionsLookupFailed = false
        versionsRetryBundle = nil
    }

    /// Retry only the failed versions lookup. Repeated remote presses coalesce while the owned request is active.
    func retryVersions() async {
        guard versionsLookupFailed, !versionsLookupBusy, let bundle = versionsRetryBundle else { return }
        await loadVersions(bundle)
    }

    func retireVersionsRecovery() {
        versionsGeneration &+= 1
        versionsLookupBusy = false
    }
}
