import DenKit
import DenLibraryClient
import SwiftUI

/// What the profile's follows brought (den-spec follows-v1) on iPhone and iPad, derived here from public facts:
/// Home's "From Titles You Follow" row. Only read marks are written: opening or playing a title marks its current
/// events read, which takes it off the row on every device. "Aired" and "Released" never say a source was found, so
/// nothing here claims a title can be played.
@MainActor
@Observable
final class MobileFollowUpdatesModel {
    private(set) var facts = UpdateFacts()
    /// The titles the active profile's policy shows, each as it is displayed (follows-v1 §4).
    private(set) var shown: [MediaIdentifier: MediaItem] = [:]
    /// The library `facts` and `shown` belong to; nothing is shown or marked for any other.
    private var owner: ObjectIdentifier?

    private func session(_ state: MobileAppState, _ library: LibraryModel) -> PairedLibrarySession? {
        guard let session = state.pairedLibrarySession, session.library === library else { return nil }
        return session
    }

    /// Ask for every followed title's facts through the shared caches, then police and name each row title.
    func reconcile(_ state: MobileAppState, library: LibraryModel) async {
        if owner != ObjectIdentifier(library) {
            facts = UpdateFacts()
            shown = [:]
            owner = ObjectIdentifier(library)
        }
        guard let session = session(state, library) else { return }
        let follows = session.playbackPreferences?.follows ?? [:]
        guard !follows.isEmpty else {
            facts = UpdateFacts()
            shown = [:]
            return
        }
        let tmdb = state.discoveryClient
        let fetched = await UpdatesReconcile.facts(
            follows: follows,
            airing: { await state.airing(for: $0) },
            release: { (try? await tmdb.detail(MediaIdentifier($0, .movie)))?.releaseDate },
            credits: { person in
                (try? await tmdb.filmography(TMDBID(person)))?.map {
                    (WireTitle(type: $0.item.mediaType, id: $0.item.tmdbID.rawValue), $0.item.releaseDate)
                }
            })
        guard !Task.isCancelled else { return }
        var allowed: [MediaIdentifier: MediaItem] = [:]
        for event in Follows.derive(today: Follows.localDay(), follows: follows, facts: fetched).homeRow {
            let id = MediaIdentifier(event.title.id, event.title.type)
            if case .authorized(let item) = await session.resolvePresentationItem(id, from: library) {
                allowed[id] = item
            }
        }
        guard !Task.isCancelled, state.pairedLibrarySession === session, owner == ObjectIdentifier(library) else {
            return
        }
        facts = fetched
        shown = allowed
    }

    /// The row as shown: one card per followed title with an unread event, newest first.
    func row(_ state: MobileAppState, library: LibraryModel) -> [(event: UpdateEvent, item: MediaItem)] {
        guard let list = list(state, library) else { return [] }
        return list.homeRow.compactMap { event in
            shown[MediaIdentifier(event.title.id, event.title.type)].map { (event, $0) }
        }
    }

    /// Every unread, policy-authorized event for this profile. The notification adapter batches these and keeps its
    /// own per-device delivery ledger; deriving them here keeps foreground and background event semantics identical.
    func notificationCandidates(_ state: MobileAppState, library: LibraryModel)
        -> [MobileFollowNotificationCandidate] {
        guard let list = list(state, library) else { return [] }
        return list.events.compactMap { event in
            guard !event.read else { return nil }
            let id = MediaIdentifier(event.title.id, event.title.type)
            guard let item = shown[id] else { return nil }
            return MobileFollowNotificationCandidate(
                eventID: event.id, kind: event.type, identifier: id, title: item.title,
                season: event.season, episode: event.episode
            )
        }
    }

    /// The title was opened or played: its current events are read, so it leaves the row.
    func opened(_ id: MediaIdentifier, state: MobileAppState, library: LibraryModel) {
        guard let session = session(state, library),
              let ids = list(state, library)?.unread(of: WireTitle(type: id.mediaType, id: id.id.rawValue)),
              !ids.isEmpty else { return }
        Task { await session.markUpdates(ids, .read, from: library) }
    }

    private func list(_ state: MobileAppState, _ library: LibraryModel) -> UpdatesList? {
        guard owner == ObjectIdentifier(library), let preferences = session(state, library)?.playbackPreferences else {
            return nil
        }
        return Follows.derive(today: Follows.localDay(), follows: preferences.follows, facts: facts,
                              marks: preferences.updateMarks)
    }

    static func caption(_ event: UpdateEvent, locale: Locale) -> String {
        let day = TMDBDate.parse(event.date).map {
            $0.formatted(Date.FormatStyle(timeZone: TimeZone(identifier: "UTC") ?? .current)
                .weekday(.abbreviated).day().month(.abbreviated).locale(locale))
        } ?? event.date
        switch event.type {
        case .episode:
            return MobileLocalization.format("S%lldE%lld · aired %@", locale: locale,
                                             Int64(event.season ?? 0), Int64(event.episode ?? 0), day)
        case .returns where event.season == 1:
            return MobileLocalization.format("Premieres %@", locale: locale, day)
        case .returns:
            return MobileLocalization.format("Season %lld returns %@", locale: locale, Int64(event.season ?? 0), day)
        case .release:
            return MobileLocalization.format("Released %@", locale: locale, day)
        }
    }
}
