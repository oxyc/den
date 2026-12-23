import Foundation

/// What Den can truthfully say about playing a title, before and while it plays, read from the neutral readiness
/// each source carries (`denSource`, den-spec source-presentation v1). Both native apps show these answers; neither
/// derives them on its own.
///
/// Pure: the source list it reads is the one the page already fetched. Nothing here asks the network, so the Play
/// button never prefetches a link.
public enum SourceAvailability {
    /// One source's playability.
    public enum Readiness: Sendable, Equatable {
        /// Deliverable now: `ready` offering `play`.
        case ready
        /// Nothing reported: a stock Stremio stream (no `denSource`), or `unknown`. Never counted ready, but a
        /// stock stream stays directly playable, so automatic moves still try one after every ready source.
        case unknown
        /// Not deliverable now, but work can make it so: `preparing`, or `unavailable` offering `prepare`.
        case preparable
        /// `unavailable` with no action: nothing can ever deliver it, so it is never tried.
        case undeliverable

        /// The readiness of a listed source from its controls. `control` is nil for a stock Stremio stream.
        public init(_ control: SourceControl?) {
            guard let control else { self = .unknown; return }
            self.init(readiness: control.readiness, actions: control.actions)
        }

        /// The readiness of a listed source from its reported readiness and the actions this client may take on it.
        public init(readiness: SourceListReadiness, actions: Set<SourceAction>) {
            switch readiness {
            case .ready: self = actions.contains(.play) ? .ready : .unknown
            case .preparing: self = .preparable
            // The contract lets `unavailable` offer only `prepare`; with no action nothing can ever deliver it.
            case .unavailable: self = actions.isEmpty ? .undeliverable : .preparable
            case .unknown: self = .unknown
            }
        }

        /// The readiness recorded for a source handed to the player (`hearthPlaybackReadinessMap`). Only sources
        /// with an action reach a player, so an `unavailable` one there is one that can be prepared.
        public init(listed: SourceListReadiness?) {
            switch listed {
            case .ready: self = .ready
            case .preparing, .unavailable: self = .preparable
            case .unknown, nil: self = .unknown
            }
        }

        /// Whether an automatic move may land on this source: ready, or a source that reported nothing. One that
        /// needs preparing would start a download nobody asked for.
        public var movesAutomatically: Bool { self == .ready || self == .unknown }
    }

    /// What the title's Play button says before anything plays.
    public enum PlayButton: Sendable, Equatable {
        /// A source plays now (or a stock source that plays directly): plain Play.
        case play
        /// Nothing is ready, but a source can be prepared: Play, with "Needs preparing — may take a while".
        case needsPreparing
        /// Nothing can be delivered: "Not available to play right now" instead of Play.
        case notAvailable
    }

    /// The Play button for a resolved source list.
    public static func playButton(_ sources: [Readiness]) -> PlayButton {
        if sources.contains(where: \.movesAutomatically) { return .play }
        if sources.contains(.preparable) { return .needsPreparing }
        return .notAvailable
    }

    /// The Play button for a resolved source list, from each source's controls.
    public static func playButton(controls: [SourceControl?]) -> PlayButton {
        playButton(controls.map(Readiness.init))
    }

    /// The best availability tier among the sources that need preparing: what the "Needs preparing" note names.
    /// nil when none of them reports a tier.
    public static func bestPreparationTier(_ sources: [(readiness: Readiness, tier: SourceAvailabilityTier?)])
        -> SourceAvailabilityTier? {
        sources.compactMap { $0.readiness == .preparable ? $0.tier : nil }.min { $0.preference < $1.preference }
    }

    /// The same, from each listed source's controls.
    public static func bestPreparationTier(controls: [SourceControl?]) -> SourceAvailabilityTier? {
        bestPreparationTier(controls.map { (Readiness($0), $0?.availabilityTier) })
    }

    /// The source an automatic pick prepares when nothing is ready: the best tier, the ranking breaking ties
    /// (`tiers` in rank order). nil, keeping the ranking, when the top source reports no tier, since nothing then
    /// says another one would prepare sooner.
    static func preparationPick(tiers: [SourceAvailabilityTier?]) -> Int? {
        guard case .some(.some) = tiers.first else { return nil }
        let tiered = tiers.enumerated().compactMap { index, tier in tier.map { (index, $0.preference) } }
        return tiered.min { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }?.0
    }

    /// A source being prepared, as the player shows it.
    public struct Preparing: Sendable, Equatable {
        /// How far along it is, 0 < progress ≤ 1; nil while the service reports no progress. A reported 0 is no
        /// progress too: "0%" for minutes reads as a broken counter, not as a wait.
        public let progress: Double?
        /// Seconds since the first "still preparing" answer.
        public let waited: TimeInterval

        /// How long a preparation may show no progress before the viewer is offered another source or a way out.
        public static let actionsAfter: TimeInterval = 10

        public init(progress: Double?, waited: TimeInterval) {
            self.progress = progress.flatMap { $0.isFinite && $0 > 0 ? min(1, $0) : nil }
            self.waited = waited
        }

        /// Whole percent for display, or nil for "no progress yet".
        public var percent: Int? { progress.map { Int(($0 * 100).rounded()) } }

        /// Whether "Try another source" and "Cancel" are offered.
        public var offersActions: Bool { progress == nil && waited >= Self.actionsAfter }
    }
}
