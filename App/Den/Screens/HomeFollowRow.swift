import DenKit
import SwiftUI

/// What the profile's follows brought (den-spec follows-v1), derived here from public facts: Home's "From Titles You
/// Follow" row. Only read marks are written: opening or playing a title marks its current events read, which takes it
/// off the row on every device. "Aired" and "Released" never say a source was found, so nothing here claims a title
/// can be played.
@MainActor
@Observable
final class FollowUpdatesModel {
    private(set) var facts = UpdateFacts()
    private(set) var cards: [MediaIdentifier: MediaItem] = [:]
    /// The titles the active profile's policy lets it see (follows-v1 §4); worked out afresh on every reconcile.
    private(set) var allowed: Set<MediaIdentifier> = []
    /// The profile `facts` and `allowed` belong to; nothing is shown or marked for any other.
    private var profile: String?

    /// Ask for every followed title's facts through the shared caches, then name and police each event's title.
    func reconcile(_ app: AppModel) async {
        let profile = app.activeProfile.identity.rawValue
        if profile != self.profile {
            facts = UpdateFacts()
            allowed = []
            self.profile = profile
        }
        let follows = app.preferences.follows
        guard !follows.isEmpty else {
            facts = UpdateFacts()
            allowed = []
            return
        }
        let discovery = app.discovery
        let airing = app.airing
        let fetched = await UpdatesReconcile.facts(
            follows: follows,
            airing: { await airing.airing(for: $0) },
            release: { await discovery.mediaItem(for: MediaIdentifier($0, .movie))?.releaseDate },
            credits: { person in
                guard let answer = try? await discovery.person(TMDBID(person)) else { return nil }
                return answer.filmography.map {
                    (WireTitle(type: $0.item.mediaType, id: $0.item.tmdbID.rawValue), $0.item.releaseDate)
                }
            })
        guard !Task.isCancelled else { return }
        let homeEvents = Follows.derive(today: Follows.localDay(), follows: follows, facts: fetched).homeRow
        let (cards, allowed) = await resolveEventCards(homeEvents, existing: self.cards, app: app)
        guard !Task.isCancelled, app.activeProfile.identity.rawValue == profile else { return }
        facts = fetched
        self.cards = cards
        self.allowed = allowed
    }

    private struct ResolvedFollowCard: Sendable {
        let id: MediaIdentifier
        let item: MediaItem?
        let allows: Bool
    }

    private func resolveEventCards(
        _ events: [UpdateEvent], existing: [MediaIdentifier: MediaItem], app: AppModel
    ) async -> ([MediaIdentifier: MediaItem], Set<MediaIdentifier>) {
        let discovery = app.discovery
        let eventIDs = Array(Set(events.map { MediaIdentifier($0.title.id, $0.title.type) }))
        let resolved: [ResolvedFollowCard] = await withTaskGroup(of: ResolvedFollowCard.self) { group in
            for id in eventIDs {
                let cached = existing[id]
                group.addTask {
                    async let item: MediaItem? = {
                        if let cached { return cached }
                        return await discovery.mediaItem(for: id)
                    }()
                    async let decision = app.contentPolicyDecision(id).allows
                    return await ResolvedFollowCard(id: id, item: item, allows: decision)
                }
            }
            var out: [ResolvedFollowCard] = []
            for await entry in group { out.append(entry) }
            return out
        }
        var cards = existing
        var allowed = Set<MediaIdentifier>()
        for entry in resolved {
            if let item = entry.item { cards[entry.id] = item }
            if entry.allows { allowed.insert(entry.id) }
        }
        return (cards, allowed)
    }

    /// The row as shown: one card per followed title with an unread event, newest first, policed and named.
    func row(_ app: AppModel) -> [(event: UpdateEvent, item: MediaItem)] {
        guard let list = list(app) else { return [] }
        return list.homeRow.compactMap { event in
            let id = MediaIdentifier(event.title.id, event.title.type)
            guard allowed.contains(id), let item = cards[id] else { return nil }
            return (event, item)
        }
    }

    /// The title was opened or played: its current events are read, so it leaves the row.
    func opened(_ id: MediaIdentifier, _ app: AppModel) {
        guard let ids = list(app)?.unread(of: WireTitle(type: id.mediaType, id: id.id.rawValue)),
              !ids.isEmpty else { return }
        app.preferences.markUpdates(ids, .read)
    }

    private func list(_ app: AppModel) -> UpdatesList? {
        guard profile == app.activeProfile.identity.rawValue else { return nil }
        return Follows.derive(today: Follows.localDay(), follows: app.preferences.follows, facts: facts,
                              marks: app.preferences.updateMarks)
    }

    static func caption(_ event: UpdateEvent, locale: Locale) -> PosterCaption {
        let day = TMDBDate.parse(event.date).map {
            $0.formatted(Date.FormatStyle(timeZone: TimeZone(identifier: "UTC") ?? .current)
                .weekday(.abbreviated).day().month(.abbreviated).locale(locale))
        } ?? event.date
        let text: String
        switch event.type {
        case .episode:
            text = AppLocalization.format("S%lldE%lld · aired %@", locale: locale,
                                          arguments: [Int64(event.season ?? 0), Int64(event.episode ?? 0), day])
        case .returns where event.season == 1:
            text = AppLocalization.format("Premieres %@", locale: locale, arguments: [day])
        case .returns:
            text = AppLocalization.format("Season %lld returns %@", locale: locale,
                                          arguments: [Int64(event.season ?? 0), day])
        case .release:
            text = AppLocalization.format("Released %@", locale: locale, arguments: [day])
        }
        return PosterCaption(text: text, spoken: text)
    }
}

/// Home's "From Titles You Follow" row, in a view of its own so a reconcile redraws this row and not the whole page.
/// Absent while nothing the profile follows has news. Home reconciles it (`HomeView`).
struct HomeFollowRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.locale) private var locale

    var body: some View {
        let shown = app.followUpdates.row(app)
        if !shown.isEmpty {
            let events = Dictionary(shown.map { ($0.item.identifier, $0.event) }) { first, _ in first }
            PosterRow(title: "From Titles You Follow",
                      heading: .fixed("shelf.from_follows", "From Titles You Follow"),
                      items: shown.map(\.item), images: app.images, owned: true,
                      caption: { events[$0.identifier].map { FollowUpdatesModel.caption($0, locale: locale) } })
        }
    }
}
