import Foundation

/// Picks the track matching a preferred language (V2-20) — used to auto-apply a season-wide
/// audio/subtitle preference to the next episode.
public enum TrackSelection {
    /// What den-core's `audio_pick` reads of one audio track.
    public struct AudioCandidate: Encodable, Equatable, Sendable {
        public var language: String?
        public var isDefault: Bool
        public var isCommentary: Bool
        public var channels: Int
        public var isAtmos: Bool

        public init(language: String?, isDefault: Bool = false, isCommentary: Bool = false, channels: Int = 0,
                    isAtmos: Bool = false) {
            self.language = language
            self.isDefault = isDefault
            self.isCommentary = isCommentary
            self.channels = channels
            self.isAtmos = isAtmos
        }

        enum CodingKeys: String, CodingKey {
            case language, channels
            case isDefault = "default", isCommentary = "commentary", isAtmos = "atmos"
        }
    }

    /// den-core's `audio_pick` answer: a position in the candidates passed, and why it was chosen.
    public struct AudioPick: Decodable, Equatable, Sendable {
        public enum Reason: String, Decodable, Sendable { case kept, wanted, unlabelled, `default`, first }
        public let index: Int
        public let reason: Reason

        /// A language decided it: the kept or a wanted one, or an unlabelled track over one in a language nobody
        /// asked for. Otherwise it is the container's default or first track, which a player opens on anyway.
        public var isLanguageChoice: Bool { reason == .kept || reason == .wanted || reason == .unlabelled }
    }

    /// The audio track to play, by den-core's `audio_pick` — the rule Hearth's Remux and Scout pick with too. Tried in
    /// order: `kept` (the language already being heard this session), then `wanted` (the preferred language, else the
    /// title's original). nil for no tracks, and for a refusal, which is logged: the player keeps its own track then.
    public static func audioPick(_ tracks: [AudioCandidate], kept: String?, wanted: [String]) -> AudioPick? {
        do {
            var request: [String: JSONValue] = ["op": .string("audio_pick"), "tracks": try SyncCore.value(tracks),
                                                "wanted": try SyncCore.value(wanted)]
            if let kept { request["kept"] = .string(kept) }
            return try SyncCore.call(request)
        } catch {
            DenLog.shared.error(.player, "audio pick refused: \(DenLog.errorClass(error))")
            return nil
        }
    }

    public static func preferred(_ tracks: [MediaTrack], language: String?) -> MediaTrack? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = LanguageCatalog.canonical(trimmed)
        guard !wanted.isEmpty else { return nil }
        let audio = tracks.filter { $0.kind == .audio }
        if !audio.isEmpty {
            let pick = audioPick(audio.map(audioCandidate), kept: nil, wanted: [trimmed])
            guard let pick, pick.reason == .wanted else { return nil }
            return audio[pick.index]
        }
        let exact = tracks.filter {
            LanguageCatalog.canonical(($0.languageCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                == wanted
        }
        return exact.max { subtitleRank($0) < subtitleRank($1) }
    }

    public static func audioCandidate(_ track: MediaTrack) -> AudioCandidate {
        .init(language: track.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              isDefault: track.isDefault, isCommentary: track.isCommentary, channels: track.channels,
              isAtmos: track.isAtmos)
    }

    public static func subtitleRank(isForced: Bool, isHearingImpaired: Bool, isCommentary: Bool,
                                    isBitmap: Bool, isDefault: Bool, dub: Bool = false) -> Int {
        let tier = subtitleTier(isForced: isForced, isHearingImpaired: isHearingImpaired, dub: false)
        var score = -(dub ? 2 - tier : tier) * 1_000
        if isCommentary { score -= 10_000 }
        if isBitmap { score -= 5 }
        if isDefault { score += 1 }
        return score
    }

    public static func subtitleTier(isForced: Bool, isHearingImpaired: Bool, dub: Bool = false) -> Int {
        let tier = isForced ? 2 : isHearingImpaired ? 1 : 0
        return dub ? 2 - tier : tier
    }

    public static func externalSubtitleTier(isPartial: Bool, dub: Bool = false) -> Int {
        let tier = isPartial ? 2 : 0
        return dub ? 2 - tier : tier
    }

    public static func externalSubtitleRank(isPartial: Bool, hashMatch: Bool, dub: Bool = false) -> Int {
        -externalSubtitleTier(isPartial: isPartial, dub: dub) * 1_000 + (hashMatch ? 100 : 0)
    }

    private static func subtitleRank(_ track: MediaTrack) -> Int {
        subtitleRank(
            isForced: track.isForced, isHearingImpaired: track.isHearingImpaired,
            isCommentary: track.isCommentary, isBitmap: track.isBitmapSubtitle,
            isDefault: track.isDefault
        )
    }
}
