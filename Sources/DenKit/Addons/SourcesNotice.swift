import Foundation

/// What a source lookup says when it leaves nothing to play, in one wording for every client. tvOS and iOS each
/// pick the state their screen needs for an answer (`ResolveOutcome`) and take the text from here, so the same
/// answer reads the same on both. The strings are keys in the shared string catalog.
public enum SourcesNotice {
    /// The source-presentation producer requires a newer client contract. Retrying the same build cannot help.
    public static let updateRequired = "Update Den to use these sources."
    /// A refused rebuild: the held list stays, and the viewer retries later.
    public static let limited =
        "The source service is limiting new checks. Previous results are still shown; retry shortly."
    /// No answer from any source plugin, or the id lookup faulted: a retryable unknown, never "no sources".
    public static let unknown = "Source availability is unknown because the check didn’t finish. Try again."
    /// The plugins answered but the sources behind them didn't all, so "none" would be a guess.
    public static let unanswered = "Some sources didn’t answer, so availability is still unknown. Try again."
    /// This profile has no stream plugin to ask.
    public static let unsupported = "No stream sources are available for this profile."

    /// Neutral degradation copy. Provider-specific detail remains the addon's display text and diagnostics.
    public static func degraded(_ scope: SourceFailureScope) -> String {
        switch scope {
        case .source: "A source is temporarily unavailable, so availability is unknown. Try again shortly."
        case .service: "The source service is temporarily unavailable. Try again shortly."
        case .session: "This source operation couldn’t finish. Try again shortly."
        }
    }

    /// What a confirmed empty says for an episode asked about before its air date (it may be out early on a
    /// streaming service): when it airs, since the release most likely doesn't exist yet. nil for an aired
    /// episode, where a confirmed empty is a real "none" in the caller's own words.
    public static func confirmedEmpty(airWindow: AirWindow) -> String? {
        airWindow.airsOn.map(AirWindow.airsNotice)
    }
}
