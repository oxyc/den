import Foundation

/// A skippable stretch of a stream — an intro, recap, outro (end credits), or next-episode preview.
/// Times are in **seconds** (SkipDB reports milliseconds; the client converts on the way in) so they
/// line up directly with the player's `progress.time`.
public struct SkipSegment: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case intro, recap, outro, preview
    }

    public let kind: Kind
    public let start: TimeInterval
    public let end: TimeInterval
    /// SkipDB's 0…1 confidence for the segment; 1 when unspecified.
    public let confidence: Double
    /// How den-edge matched the times to this encode (`exact`, `agnostic`, `detected`, …); nil when unnamed.
    /// Upstream metadata only: diagnostics must not emit this unbounded string.
    public let match: String?
    public var id: Kind { kind }

    public init(kind: Kind, start: TimeInterval, end: TimeInterval, confidence: Double = 1,
                match: String? = nil) {
        self.kind = kind
        self.start = start
        self.end = end
        self.confidence = confidence
        self.match = match
    }

    /// True while the playhead sits inside this segment (`start ≤ time < end`).
    public func contains(_ time: TimeInterval) -> Bool { time >= start && time < end }

    /// The confidence an automatic skip needs.
    ///
    /// SkipDB scores a segment by how well its community times fit THIS encode: 0.9 where the runtime
    /// matched exactly, 0.82 where it was within about ten seconds and the times were shifted to fit, and
    /// 0.75 where no runtime was sent and the times are the reference encode's, unadjusted. A button that
    /// offers a skip a few seconds off costs a press; jumping there unasked costs the viewer the end of
    /// the episode. So only times SkipDB actually aligned to this encode may fire on their own.
    public static let autoSkipConfidence = 0.8

    /// Whether this segment may be skipped without the viewer asking. One below the bar still shows its
    /// Skip button: being unsure is a reason not to act, not a reason to withhold the offer.
    public var canAutoSkip: Bool { confidence >= SkipSegment.autoSkipConfidence }
}

/// All skip segments known for one title/episode, keyed by kind (SkipDB returns at most one of each).
public struct SkipSegments: Hashable, Sendable {
    public let byKind: [SkipSegment.Kind: SkipSegment]

    public init(_ byKind: [SkipSegment.Kind: SkipSegment]) { self.byKind = byKind }

    public static let none = SkipSegments([:])
    public var isEmpty: Bool { byKind.isEmpty }

    /// Both a Skip Intro and a Skip Credits are known, so asking again can add nothing.
    public var hasIntroAndOutro: Bool { byKind[.intro] != nil && byKind[.outro] != nil }

    /// These segments plus any kind `newer` adds. Prefer the higher-confidence answer for a known kind, so
    /// an immediate agnostic result can be upgraded once the player reports its exact duration. A later
    /// detection miss or lower-confidence reference still cannot replace better times already on screen.
    public func adding(_ newer: SkipSegments) -> SkipSegments {
        SkipSegments(byKind.merging(newer.byKind) { known, candidate in
            candidate.confidence > known.confidence ? candidate : known
        })
    }

    /// The segment currently under the playhead, if any — what a Skip button should offer.
    ///
    /// An outro cannot be credits in the front half of a title (the same rule `WatchCompletion` uses before
    /// marking a title complete), so a provider outro there is ignored for both the button and auto-skip; until
    /// the duration is known an outro is withheld. Segments don't overlap, so at most one matches; intros/recaps
    /// win ties over previews by kind order.
    public func active(at time: TimeInterval, duration: TimeInterval) -> SkipSegment? {
        SkipSegment.Kind.allCases.compactMap { byKind[$0] }.first {
            $0.contains(time) && ($0.kind != .outro || (duration > 0 && $0.start >= duration / 2))
        }
    }
}
