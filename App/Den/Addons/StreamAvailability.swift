import DenKit
import Foundation

/// The poster availability fade's verdicts (DenKit `TitleAvailability`), checked through this TV's sources.
typealias StreamAvailability = TitleAvailability

extension TitleAvailability {
    /// Checks a film, or a series at its episode, through `sources`. A film's verdict also keeps the hide-list in
    /// sync: a fresh check (re)anchors the 24h window; a cache/memo hit only records if missing, so it doesn't
    /// refresh the window (or hide forever) but still captures titles cached before the hide-list existed. A
    /// series is only ever dimmed, never hidden.
    convenience init(sources: any SourcesProviding, cache: DiskCacheStore,
                     unavailable: UnavailableTitlesStore? = nil,
                     time: any TimeSource = SystemTimeSource(),
                     authority: @escaping TitleAvailability.Authority = { "legacy" },
                     observeInFlightJoin: TitleAvailability.InFlightJoinObserver? = nil) {
        var record: TitleAvailability.Record?
        if let unavailable {
            record = { id, available, fresh in
                if available {
                    unavailable.clear(id)
                } else if fresh {
                    unavailable.markUnavailable(id)
                } else {
                    unavailable.markIfMissing(id)
                }
            }
        }
        let check: TitleAvailability.Check = { id, episode in
            guard let episode else { return await sources.availability(for: id) }
            return await sources.availability(for: id, season: episode.season, episode: episode.episode)
        }
        self.init(cache: cache, record: record, time: time, authority: authority,
                  observeInFlightJoin: observeInFlightJoin, check: check)
    }
}
