import Foundation

/// A den addon's account of its own stream list, sent in the body beside `streams` as `den`.
///
/// An empty `streams` array means both "every source was asked and none has this" and "not every source
/// could be asked"; den-scout says which. Only `empty` asserts a negative. An addon that sends no `den`, a
/// `den` Den can't read, or a kind it doesn't know yields no answer at all, which is today's behaviour.
public struct AddonAnswer: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// Every source answered, and the list has releases.
        case live
        /// Releases, but a source didn't answer, so the list may be short.
        case partial
        /// Every source answered and there is nothing. The only kind that says a title has no releases.
        case empty
        /// Nothing to show, and not every source could be asked. Never "no releases".
        case unknown
        /// A list served past its freshness; `generatedAt` is when it was built.
        case stale
    }

    public let kind: Kind
    /// When the list was built — for a stale list, how old it is.
    public let generatedAt: Date?
    /// Sources the list is still short of: every coverage outcome except `answered`, `late` and the two that can
    /// never be asked (`skipped_misconfigured`, `quarantined`). An outcome a newer addon adds counts, as on Den Web.
    public let unansweredSources: Int
    /// A held list served because no source answered (`degraded: "stale_list"`), as opposed to one a few
    /// minutes past its freshness while it is rebuilt. Only this one is worth telling the viewer its age.
    public let heldInOutage: Bool
    /// Sources still answering when an early list went out without them (`late`, only on a list asked for with
    /// `AddonClient.streamsResult(earlyAnswer:)`). Not a failure, so the viewer isn't told of them; not an
    /// answer either, so a list carrying one is not complete.
    public let lateSources: Int

    public init(kind: Kind, generatedAt: Date?, unansweredSources: Int, heldInOutage: Bool = false,
                lateSources: Int = 0) {
        self.kind = kind
        self.generatedAt = generatedAt
        self.unansweredSources = unansweredSources
        self.heldInOutage = heldInOutage
        self.lateSources = lateSources
    }

    /// When a list held through an outage was built; nil for any other list.
    public var outageBuiltAt: Date? { heldInOutage ? generatedAt : nil }
}

/// What a combined list can't vouch for. `none` when every addon that sent a list said it was live, or sent
/// no account of itself.
public struct StreamListCaveat: Sendable, Equatable {
    /// When the oldest stale list in the result was built; nil when none was stale.
    public let staleSince: Date?
    /// Sources that didn't answer, summed over every addon that answered (den-core `source_outcome`): sources
    /// behind an addon that returned nothing make the combined list short too.
    public let unansweredSources: Int
    /// Sources still answering when the list went out (`AddonAnswer.lateSources`), summed the same way.
    public let lateSources: Int
    /// Addons that errored or ran out of time, so whatever they had is missing from the list.
    public let failedAddons: Int

    public static let none = StreamListCaveat(staleSince: nil, unansweredSources: 0)

    public init(staleSince: Date?, unansweredSources: Int, lateSources: Int = 0, failedAddons: Int = 0) {
        self.staleSince = staleSince
        self.unansweredSources = unansweredSources
        self.lateSources = lateSources
        self.failedAddons = failedAddons
    }

    /// Every source behind the list answered: the only list a "this release is gone" or "nothing better
    /// exists" decision may rest on. A late source is still answering, so it keeps a list from being complete
    /// even though it is no failure worth telling the viewer about; a failed addon may have had the release.
    public var isComplete: Bool { unansweredSources == 0 && lateSources == 0 && failedAddons == 0 }
}

extension AddonClient.Wire {
    /// The `den` object on a stream list. Every field optional, and the whole object decoded apart from
    /// `streams`, so an odd one costs the account and never the list.
    struct AnswerDTO: Decodable {
        let v: Int?
        let answerKind: String?
        let degraded: String?
        let generatedAt: String?
        let coverage: CoverageDTO?
        let unavailabilityReason: String?

        struct CoverageDTO: Decodable { let sources: [SourceDTO]? }
        struct SourceDTO: Decodable { let outcome: String? }

        /// Outcomes that leave nothing missing: the source answered, or can never be asked. Den Web's rule
        /// (`sourceAnswer.ts`), so an outcome a newer addon adds counts as missing on both.
        private static let notMissing: Set<String> = ["answered", "skipped_misconfigured", "quarantined"]
        /// The source was still answering when an early list went out without it.
        private static let late = "late"

        func toAnswer() -> AddonAnswer? {
            // A later version may mean something else by the same words; read only the one Den knows.
            guard v == 1, let kind = answerKind.flatMap(AddonAnswer.Kind.init(rawValue:)) else { return nil }
            let outcomes = coverage?.sources?.map(\.outcome) ?? []
            return AddonAnswer(kind: kind, generatedAt: generatedAt.flatMap(TrackerDate.parse),
                               unansweredSources: outcomes.filter {
                                   $0 != Self.late && !Self.notMissing.contains($0 ?? "")
                               }.count,
                               heldInOutage: degraded == "stale_list",
                               lateSources: outcomes.filter { $0 == Self.late }.count)
        }
    }
}

public enum StreamUnavailabilityReason: String, Sendable, Equatable {
    case onlyCinemaRecordings = "only_cinema_recordings"
}
