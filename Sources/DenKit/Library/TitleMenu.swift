import Foundation

/// One action a title card's menu offers (the web poster's ⋯, den-edge `titleMenuItems`; a long-press on iPhone/iPad).
public enum TitleMenuAction: Hashable, Sendable {
    /// Play on this device; a series carries the episode it resumes at.
    case play(resume: EpisodeCoord?)
    /// Play on the household device with this id.
    case playOn(device: String)
    case watchlist(listed: Bool)
    case seen(Bool)
    /// One opinion; choosing the selected one again clears it.
    case reaction(Reaction, selected: Bool)
    case removeFromContinueWatching
    /// Off Coming up: the same dismissal as Continue Watching's.
    case removeFromComingUp
    case share
}

/// Which actions a title card offers, in order — den-edge `web/src/lib/titleActions.ts`'s rule, so a card on the
/// web and on a phone offer the same things for the same title.
///
/// One difference, forced by what the native clients can do rather than chosen:
/// - A series plays only with an exact episode (native playback and a TV dispatch both refuse a series without one),
///   so without a Continue Watching episode it offers no Play. The web's Play opens the title page to pick one.
public struct TitleMenu: Equatable, Sendable {
    public static let reactions: [Reaction] = [.dislike, .like, .love]

    public var type: MediaType
    /// The episode a series resumes at, from Continue Watching.
    public var resume: EpisodeCoord?
    /// The household devices that take a Play, the one used last first.
    public var playTargets: [String] = []
    public var listed = false
    public var seen = false
    public var reaction: Reaction?
    /// The card is on the Continue Watching row.
    public var continueWatching = false
    /// The card is on the Coming up row.
    public var comingUp = false
    /// Marking a whole series Seen needs its season layout; false where none can be loaded (a Kid profile on iOS
    /// queries no TMDB metadata). Un-marking needs none.
    public var canMarkSeriesSeen = true

    public init(type: MediaType) { self.type = type }

    public var actions: [TitleMenuAction] {
        var actions: [TitleMenuAction] = []
        if type == .movie || resume != nil {
            actions.append(.play(resume: type == .tv ? resume : nil))
            actions += playTargets.map { .playOn(device: $0) }
        }
        actions.append(.watchlist(listed: listed))
        if seen || type != .tv || canMarkSeriesSeen { actions.append(.seen(seen)) }
        actions += Self.reactions.map { .reaction($0, selected: reaction == $0) }
        if continueWatching { actions.append(.removeFromContinueWatching) }
        if comingUp, type == .tv { actions.append(.removeFromComingUp) }
        actions.append(.share)
        return actions
    }
}
