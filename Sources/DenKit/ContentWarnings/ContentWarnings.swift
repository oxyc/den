import Foundation

/// One crowdsourced content warning for a title (doesthedogdie.com), normalized from a DTDD "topic".
/// `yes`/`no` are community vote sums; the verdict is derived from their consensus with a min-vote floor
/// so a lone vote never reads as "confirmed". Never fabricate — an unrated topic is simply absent.
public struct ContentWarning: Hashable, Sendable, Identifiable {
    public enum Verdict: String, Sendable { case yes, no, unclear }

    /// DTDD topic id — a stable key (survives the "Does the…?" phrasing changing).
    public let id: Int
    /// Question form, e.g. "Does the dog die?" (as DTDD phrases it).
    public let topic: String
    /// A short statement, e.g. "A dog dies" (DTDD's concise description), when present.
    public let summary: String?
    /// DTDD category tag, e.g. "animals" — used to group + to drive the sensitivity profile.
    public let category: String?
    public let yes: Int
    public let no: Int
    /// DTDD flags spoilery topics ("does the protagonist die"); hidden by default so we don't spoil.
    public let isSpoiler: Bool

    public init(id: Int, topic: String, summary: String?, category: String?, yes: Int, no: Int, isSpoiler: Bool) {
        self.id = id
        self.topic = topic
        self.summary = summary
        self.category = category
        self.yes = yes
        self.no = no
        self.isSpoiler = isSpoiler
    }

    /// Total community votes — a confidence signal for the verdict.
    public var votes: Int { yes + no }

    /// The community verdict — matches doesthedogdie's own display: it leans `yes` when `yes > no`
    /// (and vice-versa). `minVotes` requires at least that many total votes so a `0/0` topic is
    /// `.unclear`, not a false yes; the default (1) trusts a lone confirmation, which is right for a
    /// warning (a missed warning is worse than a weakly-supported one — and DTDD's long tail is sparse).
    public func verdict(minVotes: Int = 1) -> Verdict {
        guard votes >= minVotes else { return .unclear }
        if yes > no { return .yes }
        if no > yes { return .no }
        return .unclear
    }

    /// The community leans "yes" — worth surfacing as a warning.
    public func isConfirmed(minVotes: Int = 1) -> Bool { verdict(minVotes: minVotes) == .yes }

    /// The label to show, preferring the concise summary over the raw question.
    public var displayName: String { summary ?? topic }
}

/// A title's content warnings (doesthedogdie.com). `.empty` = no data (no key / no match / no topics).
public struct ContentWarnings: Hashable, Sendable {
    /// The matched DTDD media id — lets the app deep-link to the full page on doesthedogdie.com.
    public let dddMediaID: Int
    public let all: [ContentWarning]

    public init(dddMediaID: Int, all: [ContentWarning]) {
        self.dddMediaID = dddMediaID
        self.all = all
    }

    public static let empty = ContentWarnings(dddMediaID: 0, all: [])

    public var isEmpty: Bool { all.isEmpty }

    /// Confirmed "yes" warnings, most-voted first. Spoilery topics are excluded unless asked for.
    /// `categories` (when non-nil) narrows to the user's sensitivity profile.
    public func confirmed(includeSpoilers: Bool = false,
                          minVotes: Int = 1,
                          categories: Set<String>? = nil) -> [ContentWarning] {
        var seen = Set<String>()
        return all.filter {
            $0.isConfirmed(minVotes: minVotes)
                && (includeSpoilers || !$0.isSpoiler)
                && (categories == nil || $0.category.map(categories!.contains) == true)
        }
        .sorted { $0.yes > $1.yes }
        // A long series carries one topic per episode or season under the same wording; show it once, at its
        // most-voted entry (the sort above puts that first).
        .filter { seen.insert($0.displayName.lowercased()).inserted }
    }
}
