import Foundation

/// What an episode row means for the watch state a client already holds — the shared policy's answer, not
/// this client's (den-core `episode_mark`).
///
/// An action rather than a mark, because the TV and the web store watch state differently and neither shape
/// belongs in the policy. The TV keeps marks, bare watched flags and un-watch stamps in three places; the web
/// keeps one mark per episode. Each applies the action to its own store, and the rule itself stays in one
/// place — which is what makes the two clients provably agree rather than merely intended to.
public enum EpisodeRowAction: Equatable, Sendable {
    /// The episode was un-watched: hold nothing for it.
    case clear
    /// What is already held still wins; change nothing.
    case keep
    /// Watched, with no time known (a tracker import, written at the zero stamp). Record it as watched, but it
    /// must never displace or restamp real progress, and it is not a resume position.
    case flag
    /// Take the row's progress.
    case replace(fraction: Double, at: Date, seconds: Double?)
}

public extension EpisodeRow {
    /// The policy's verdict for this row against the mark a client holds, or nil when it holds none.
    ///
    /// `authoritative` is a row read back from the log's own canonical store rather than rebuilt from local
    /// state: it is the record, so it wins on stamp order — though never over an unknown time.
    func action(held: (fraction: Double, at: Date)?, authoritative: Bool = false) throws -> EpisodeRowAction {
        var request: [String: JSONValue] = [
            "op": .string("episode_mark"), "row": try SyncCore.value(self),
            "authoritative": .bool(authoritative),
        ]
        request["mark"] = held.map { held in
            .object(["fraction": .number(held.fraction),
                     "at": .number(Double(TitleRow.milliseconds(held.at)))])
        } ?? .null
        let answer: Answer = try SyncCore.call(request)
        switch answer.action {
        case "clear": return .clear
        case "keep": return .keep
        case "flag": return .flag
        case "replace":
            guard let fraction = answer.fraction, let at = answer.at else { throw SyncCore.Failure.protocolMismatch }
            return .replace(fraction: fraction, at: TitleRow.date(at), seconds: answer.seconds)
        default: throw SyncCore.Failure.protocolMismatch
        }
    }

    private struct Answer: Decodable {
        let action: String
        let fraction: Double?
        let at: Int64?
        let seconds: Double?
    }
}
