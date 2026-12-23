import DenKit
import SwiftUI

/// A Continue Watching entry: a series episode to resume, or an in-progress movie (AUD-03).
enum ContinueItem: Identifiable, Equatable {
    case episode(EpisodeProgressStore.Entry)
    case movie(MediaItem, fraction: Double, timeSeconds: Double?)

    var id: MediaIdentifier {
        switch self {
        case .episode(let entry): return entry.id
        case .movie(let item, _, _): return item.identifier
        }
    }

    /// What VoiceOver speaks for this card. Lives here because the hosting `FocusMemoryRow` cell is the
    /// accessibility element — a label inside the card never reaches it.
    @MainActor
    func voiceOverLabel(_ app: AppModel) -> String {
        switch self {
        case .episode(let entry):
            let label = "\(entry.series.title), season \(entry.coord.season) episode \(entry.coord.episode)"
            return entry.upcoming.map { "\(label), \($0.text())" } ?? label
        case .movie(let item, _, _):
            return PosterCard.voiceOverLabel(item, score: app.cardScore(item))
        }
    }

    /// The Continue Watching list — started series (episode entries) + in-progress movies, in one newest-first
    /// order (den-spec assistant-v1 §15 `continue`). `mediaType` filters to one facet (Movies/Series pages);
    /// nil = both (Home). The main actor only copies the store's and the library's state (copy-on-write); the row is
    /// worked out off it, and the store keeps den-core's new `continue_entry` answers for the next build.
    @MainActor
    static func list(episodeProgress: EpisodeProgressStore, library: LibraryModel,
                     mediaType: MediaType? = nil) async -> [ContinueItem] {
        let ledger = episodeProgress.saved
        let (items, decisions) = await list(
            marks: mediaType == .movie ? [:] : ledger.marks, watchedKeys: ledger.watchedKeys, shapes: ledger.shapes,
            dismissed: ledger.dismissed, records: library.recordsByID,
            movies: mediaType == .tv ? [] : library.continueWatching, decisions: episodeProgress.continueDecisions)
        episodeProgress.continueDecisions = decisions
        return items
    }

    // swiftlint:disable:next function_parameter_count
    nonisolated private static func list(
        marks: [String: EpisodeProgressStore.Mark], watchedKeys: Set<String>,
        shapes: [String: EpisodeProgressStore.SeriesShape], dismissed: [String: Date],
        records: [MediaIdentifier: LibraryRecord], movies: [LibraryRecord],
        decisions: EpisodeProgressStore.ContinueAnswers
    ) async -> ([ContinueItem], EpisodeProgressStore.ContinueAnswers) {
        var decisions = decisions
        let states = marks.isEmpty ? [:] : EpisodeProgressStore.continueStates(marks: marks, watchedKeys: watchedKeys)
        let series = states.compactMap { key, state -> EpisodeProgressStore.ContinueCandidate? in
            guard let id = EpisodeProgressStore.episodeSeriesID(key) else { return nil }
            let record = records[id]
            // The title-level "watched" flag goes in as one of the decision's inputs rather than being applied
            // as a filter out here: whether it should hide a series is part of the rule, and the rule is the
            // policy's. It cannot expire, so where a season layout is known the episodes decide.
            return EpisodeProgressStore.outcome(
                id: id, state: state, shape: shapes[key], dismissedAt: dismissed[key], schedule: nil,
                titleWatched: record?.status.value == .watched, named: { record?.displayItem }, record: record,
                decide: { EpisodeProgressStore.continueDecision(for: key, $0, known: &decisions,
                                                                decide: ContinueWatching.decide) }
            ).candidate.flatMap { $0.row.mayBeOnRow ? $0 : nil }
        }
        let items = assemble(series: series, movies: movies, dismissedAt: { dismissed[EpisodeMirror.titleKey($0)] })
        return (items, decisions)
    }

    /// The row from its parts — the started series and the library's in-progress records — as
    /// `ContinueWatching.row` places and orders it, the rule the iPhone's row comes from too. Shared by `list` and the
    /// off-main projection (`WatchedProjector`).
    nonisolated static func assemble(series: [EpisodeProgressStore.ContinueCandidate], movies: [LibraryRecord],
                                     dismissedAt: (MediaIdentifier) -> Date?) -> [ContinueItem] {
        let candidates = Dictionary(series.lazy.filter(\.row.mayBeOnRow).map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
        var films: [MediaIdentifier: LibraryRecord] = [:]
        var filmOrder: [ContinueWatching.RowFilm] = []
        for record in movies where record.id.mediaType == .movie && films[record.id] == nil {
            films[record.id] = record
            filmOrder.append(.init(id: record.id, progressAt: record.progress.at, dismissedAt: dismissedAt(record.id)))
        }
        return ContinueWatching.row(series: candidates.values.map(\.row), films: filmOrder).compactMap { entry in
            if let place = entry.place { return candidates[entry.id].map { .episode($0.entry(at: place)) } }
            return films[entry.id].map {
                .movie($0.displayItem, fraction: $0.progress.value, timeSeconds: $0.timeSeconds)
            }
        }
    }

    /// The row with every series that has a new episode out (`AppModel.newEpisodes`) first, in the order the rest
    /// keeps.
    nonisolated static func leadingNew(_ items: [ContinueItem], new: Set<MediaIdentifier>) -> [ContinueItem] {
        guard !new.isEmpty else { return items }
        return items.filter { new.contains($0.id) } + items.filter { !new.contains($0.id) }
    }
}

/// The Continue Watching row on Home (AUD-03): episode cards (still + SxEy + progress), and
/// in-progress movies, that open the title's detail page with its Continue hero focused.
///
/// Selecting used to resolve sources and go straight into the player. Two presses to watch — Home,
/// then Continue — is barely more, and the detail page in between is where you find out WHAT you are
/// resuming (which episode, how far in) and can choose something else instead. Going straight to
/// playback also meant a card press blocked on a source lookup with only a spinner to show for it.
struct ContinueWatchingRow: View {
    let items: [ContinueItem]
    /// Called after a title is removed from the row, so the host rebuilds its items.
    var onDismiss: (MediaIdentifier) -> Void = { _ in }
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        let new = Set(app.newEpisodes.map(\.identifier))
        let items = ContinueItem.leadingNew(self.items, new: new)
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue Watching").font(.title3.bold()).padding(.leading, 8)
                .accessibilityAddTraits(.isHeader)
            FocusMemoryRow(
                items: items.map(\.id), itemWidth: 360, itemHeight: 250,
                prefetchURL: { id in
                    items.first { $0.id == id }.flatMap { ContinueWatchingCard.artworkURL(for: $0, images: app.images) }
                },
                accessibilityID: { "cw_\($0.mediaType.rawValue)_\($0.id.rawValue)" },
                accessibilityLabel: { id in items.first { $0.id == id }?.voiceOverLabel(app) ?? "" },
                onSelect: { id in
                    guard app.library.permitsPresentation(id) else { return }
                    router.push(id)
                },
                content: { id, focused in
                    if let item = items.first(where: { $0.id == id }) {
                        ContinueWatchingCard(item: item, images: app.images, focused: focused,
                                             isNew: new.contains(id))
                    }
                })
            // Long-press to take a title out of the row. Hiding only — nothing is marked watched and nothing
            // reaches the trackers; playing it again brings it back.
            .itemMenu { id in
                UIMenu(children: [
                    UIAction(title: "Remove from Continue Watching", image: UIImage(systemName: "eye.slash")) { _ in
                        app.episodeProgress.dismiss(id)
                        onDismiss(id)
                    },
                ])
            }
            // Progress can reorder this live row. It is still the same shelf, so keep the focused card and scroll
            // memory instead of treating a new first item as a deliberate content switch.
            .resettingFocus(when: "continue-watching")
            .frame(height: 250 + 56)
        }
        .accessibilityIdentifier("continue_watching_row")
    }
}

/// A landscape Continue Watching card — still/backdrop + "Sx · Ey" (episodes) + a progress bar.
private struct ContinueWatchingCard: View {
    let item: ContinueItem
    let images: TMDBImage
    let focused: Bool
    /// The series has a new episode out: badged "New" in the corner the episode badge's row leaves free.
    var isNew = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PosterImage(url: artworkURL, title: title, aspect: 16.0 / 9.0, targetWidth: 360)
                .frame(width: 360, height: 202)
                .overlay(alignment: .topLeading) {
                    if isNew {
                        Text("New")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                            .accessibilityIdentifier("cw_new_badge")
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let coord {
                        Text("S\(coord.season) · E\(coord.episode)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let upcoming {
                        // A caught-up series waiting for its next episode: when that is out.
                        Text(upcoming.text(locale: locale))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                            .accessibilityIdentifier("cw_upcoming")
                    } else if let left = minutesLeft {
                        Text("\(left) min left")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                    }
                }
                .overlay(alignment: .bottom) {
                    if fraction > 0 {   // in-progress by definition — always show the bar, however early
                        ProgressBar(value: fraction).frame(height: 5).padding(ArtworkFocus.contentInset)
                    }
                }
                .stillFocusLift(focused, scale: 1.06)
            Text(title).font(.callout).lineLimit(1).frame(width: 360, alignment: .leading)
        }
    }

    private var title: String {
        switch item {
        case .episode(let entry): return entry.series.title
        case .movie(let movie, _, _): return movie.title
        }
    }
    private var coord: EpisodeCoord? {
        if case .episode(let entry) = item { return entry.coord }
        return nil
    }
    private var upcoming: ReleaseNotice? {
        if case .episode(let entry) = item { return entry.upcoming }
        return nil
    }
    private var fraction: Double {
        switch item {
        case .episode(let entry): return entry.fraction
        case .movie(_, let fraction, _): return fraction
        }
    }
    /// Absolute resume position in seconds (episodes + movies now store it identically).
    private var secondsPosition: Double? {
        switch item {
        case .episode(let entry): return entry.resumeSeconds
        case .movie(_, _, let seconds): return seconds
        }
    }
    /// Whole minutes left, from position + fraction (total = position / fraction). nil when it can't be
    /// computed (no stored position, barely started, or essentially finished).
    private var minutesLeft: Int? {
        // A small floor keeps the total estimate (position / fraction) sane at the very start.
        guard let pos = secondsPosition, pos > 0, fraction > 0.004, fraction < 0.95 else { return nil }
        let minutes = Int(((pos / fraction - pos) / 60).rounded())
        return minutes > 0 ? minutes : nil
    }
    private var artworkURL: URL? {
        Self.artworkURL(for: item, images: images)
    }

    static func artworkURL(for item: ContinueItem, images: TMDBImage) -> URL? {
        switch item {
        case .episode(let entry):
            // A next-up episode has no still of its own yet; the series backdrop keeps the card landscape.
            return images.still(entry.stillPath, .w300) ?? images.backdrop(entry.series.backdropPath, .w780)
                ?? images.poster(entry.series.posterPath, .w342)
        case .movie(let movie, _, _):
            return images.backdrop(movie.backdropPath, .w780) ?? images.poster(movie.posterPath, .w342)
        }
    }
}
