import DenKit
import Foundation

/// Resolves ranked sources for a title. Real path uses `AddonResolver` over the
/// user's configured addons (empty until one is added); the mock path drives
/// XCUITests/screenshots deterministically (built with the real stream parser).
/// Availability for the discovery fade/hide is DenKit's `StreamAvailabilityState`.

/// A stream resolution with the *reason* there are no rows, so the Sources screen can give a precise
/// message instead of one catch-all "No streams found". (Streaming addons key on IMDb id, so a title
/// TMDB hasn't linked to IMDb can't be looked up at all — a distinct case from "addon found nothing".)
enum SourcesResolution: Sendable {
    /// Streams, with what the list can't vouch for (stale, or a source behind an addon didn't answer).
    case streams([RankedStream], caveat: StreamListCaveat = .none)
    case noStreamAddons   // the user hasn't added a stream plugin
    case notOnIMDb        // TMDB has no imdb_id → no `tt`-keyed addon can be queried
    case noSources        // an addon answered, zero streams for this title
    case onlyCinemaRecordings
    case updateRequired  // source-presentation contract is newer than this client; do not interpret its rows
    case unreachable      // couldn't reach the addons / the id lookup faulted (transient → retryable)
    /// The owning waiter or authority retired. This is control flow, never a source verdict or visible failure.
    case cancelled
    /// The addons answered, but one says not every source behind it did — so nothing, and no verdict.
    case sourcesUnanswered
    /// Core's provider-neutral scope for a degraded lookup.
    case degraded(scope: SourceFailureScope)
    /// The requested rebuild was refused. Callers retain the prior list and offer Retry; the held body is not a
    /// fresh empty/nonempty verdict.
    case refreshLimited

    /// Whether rows already on screen stay after this answer (`ResolveOutcome.keepsPriorList`, den-core's
    /// `list: "retained"`): new releases replace them, a confirmed empty or a removed plugin set clears them, and
    /// anything else speaks for nothing.
    var keepsPriorList: Bool {
        switch self {
        case .streams, .noSources, .onlyCinemaRecordings, .noStreamAddons, .updateRequired: false
        case .notOnIMDb, .unreachable, .cancelled, .sourcesUnanswered, .degraded, .refreshLimited: true
        }
    }

    /// The streams to play, or nil — in which case `playNotice` says why.
    var playable: [RankedStream]? {
        if case .streams(let streams, _) = self, !streams.isEmpty { return streams }
        return nil
    }

    /// What a Play press says when there is nothing to play. Every Play path uses this, so a title reads
    /// the same wherever it was pressed. `noSource` is the path's own wording for a real "none".
    func playNotice(noSource: String) -> String {
        switch self {
        // Nothing could be asked. "No source found" would send you looking for a better release.
        case .unreachable: return SourcesNotice.unknown
        case .cancelled: return ""
        // The plugins are up; the sources behind them didn't all answer, so "none" would be a guess.
        case .sourcesUnanswered: return SourcesNotice.unanswered
        // The addon answered and named what is broken behind it — not the plugin, not the user's setup.
        case .degraded(let scope): return SourcesNotice.degraded(scope)
        case .noStreamAddons: return "No stream plugins added yet — add one in Settings."
        case .refreshLimited: return SourcesNotice.limited
        case .updateRequired: return SourcesNotice.updateRequired
        case .onlyCinemaRecordings:
            return "Only cinema recordings so far — poor picture and sound."
        case .streams, .noSources, .notOnIMDb: return noSource
        }
    }

    /// An episode's Play notice. One that hasn't reached its air date yet but was asked anyway (it may be
    /// out early on a streaming service) says when it airs when the addons confirm nothing, rather than
    /// "No source found" — the release most likely just doesn't exist yet.
    func playNotice(noSource: String, airWindow: AirWindow) -> String {
        if case .noSources = self, let airs = SourcesNotice.confirmedEmpty(airWindow: airWindow) { return airs }
        return playNotice(noSource: noSource)
    }
}
