import Foundation

/// Optional language preferences forwarded to Hearth so Remux/Scout can select the right audio track and offer
/// external subtitles on first load.
public struct HearthPlaybackLanguages: Sendable, Equatable {
    public let audio: [String]?
    public let subtitleLanguages: [String]?
    public let originalLanguage: String?

    public init(audio: [String]? = nil, subtitleLanguages: [String]? = nil, originalLanguage: String? = nil) {
        self.audio = audio
        self.subtitleLanguages = subtitleLanguages
        self.originalLanguage = originalLanguage
    }
}

public enum HearthHeartbeatStatus: Sendable, Equatable {
    case alive
    case expired
    case unavailable
}

public extension HearthPlaybackClient {
    func heartbeat(sessionID: String) async -> HearthHeartbeatStatus {
        do {
            let value: HeartbeatDTO = try await send(
                path: "sessions/\(sessionID)/heartbeat", method: "POST", body: HeartbeatBody(v: 1)
            )
            return value.v == 1 && value.alive ? .alive : .unavailable
        } catch HearthPlaybackClientError.refused(let status, let code, _)
            where status == 410 || (status == 404 && code == "not_found") {
            return .expired
        } catch {
            return .unavailable
        }
    }
}

/// Shared matching, language forwarding, and automatic subtitle selection for neutral Hearth track inventories.
public enum HearthTrackMatching {
    public static func isExpiredSession(_ error: any Error) -> Bool {
        guard case HearthPlaybackClientError.refused(let status, let code, _) = error else { return false }
        return status == 410 || (status == 404 && code == "not_found")
    }

    /// Match a Hearth track to the corresponding enumerated player track (`backend.audioTracks` / `subtitleTracks`).
    ///
    /// Order:
    /// 1. Case-insensitive exact label match (unique or ordinal among duplicate labels).
    /// 2. Positional match when both inventories have the same length and canonical language agrees (including `"und"`).
    /// 3. Ordinal same-language match (including `"und"` / `nil`), falling back to the first matching-language track.
    public static func matchingTrack(
        for track: HearthPlaybackTrack,
        in hearthTracks: [HearthPlaybackTrack],
        available: [MediaTrack]
    ) -> MediaTrack? {
        let exactAvailable = available.filter { $0.label.caseInsensitiveCompare(track.label) == .orderedSame }
        if exactAvailable.count == 1 { return exactAvailable.first }
        if exactAvailable.count > 1 {
            let exactHearth = hearthTracks.filter { $0.label.caseInsensitiveCompare(track.label) == .orderedSame }
            if let ordinal = exactHearth.firstIndex(where: { $0.handle == track.handle }),
               exactAvailable.indices.contains(ordinal) {
                return exactAvailable[ordinal]
            }
        }
        let targetLanguage = canonicalOrUnd(track.language)
        if available.count == hearthTracks.count,
           let index = hearthTracks.firstIndex(where: { $0.handle == track.handle }),
           canonicalOrUnd(available[index].languageCode) == targetLanguage {
            return available[index]
        }
        let matchingAvailable = available.filter { canonicalOrUnd($0.languageCode) == targetLanguage }
        guard !matchingAvailable.isEmpty else { return nil }
        let matchingHearth = hearthTracks.filter { canonicalOrUnd($0.language) == targetLanguage }
        if let ordinal = matchingHearth.firstIndex(where: { $0.handle == track.handle }),
           matchingAvailable.indices.contains(ordinal) {
            return matchingAvailable[ordinal]
        }
        return matchingAvailable.first
    }

    /// Pick the initial Hearth subtitle track to activate when Hearth started with subtitles off.
    /// Reuses `TrackAutoPick.subtitle` so explicit Off, preferred language, and foreign-audio auto-subtitling match
    /// direct playback and Den Web.
    /// `filename` is the playing release's file name, which decides what an untagged own track (`und`) is.
    public static func autoPickSubtitle(
        tracks: HearthPlaybackTracks,
        viewer: TrackAutoPick.Viewer,
        activeAudioLanguage: String? = nil,
        filename: String? = nil
    ) -> HearthPlaybackTrack? {
        guard !tracks.subtitles.isEmpty,
              tracks.subtitleSelection.active == nil,
              tracks.subtitleSelection.requested == "off" else { return nil }
        let audioLanguage = activeAudioLanguage
            ?? tracks.audio.first(where: { $0.handle == tracks.audioSelection.active })?.language
        let normalizedAudio = audioLanguage.flatMap { canonicalOrUnd($0) == "und" ? nil : $0 }
        var embeddedIndices: [Int] = []
        var embedded: [SubtitleSelectionPolicy.Embedded] = []
        var externalIndices: [Int] = []
        var external: [SubtitleSelectionPolicy.External] = []
        for (index, track) in tracks.subtitles.enumerated() {
            let lang = canonicalOrUnd(track.language)
            let code = lang == "und" ? nil : track.language
            if isDownload(track) {
                externalIndices.append(index)
                external.append(.init(language: track.language, isPartial: false, hashMatch: false))
            } else {
                embeddedIndices.append(index)
                embedded.append(.init(language: code, isForced: false, isHearingImpaired: false,
                                      isCommentary: false, isBitmap: false, isDefault: false))
            }
        }
        switch TrackAutoPick.subtitle(viewer: viewer, activeAudioLanguage: normalizedAudio,
                                      embedded: embedded, external: external,
                                      externalInventorySettled: true, filename: filename) {
        case .pick(.embedded(let offset)):
            return tracks.subtitles[embeddedIndices[offset]]
        case .pick(.external(let offset)):
            return tracks.subtitles[externalIndices[offset]]
        case .pending, .settled:
            return nil
        }
    }

    /// Ordered subtitle languages to request when starting a neutral session so preferred and shown languages
    /// (plus English) are included in the session playlist even when subtitles start off.
    public static func requestedSubtitleLanguages(
        preferred: [String], shown: Set<String> = [], interfaceLanguage: String
    ) -> [String] {
        var out: [String] = []
        func append(_ raw: String) {
            let code = LanguageCatalog.canonical(raw)
            guard !code.isEmpty, code != "und", !out.contains(code), out.count < 8 else { return }
            out.append(code)
        }
        for lang in preferred { append(lang) }
        for lang in shown.sorted() { append(lang) }
        append(interfaceLanguage)
        append("en")
        return out
    }

    /// Whether a session's subtitle row is a download rather than one of the file's own tracks: a sidecar, or a row
    /// den-remux names "<language> · OpenSubtitles". The automatic pick and the track menu read the same answer.
    public static func isDownload(_ track: HearthPlaybackTrack) -> Bool {
        switch track.delivery {
        case .sidecar: true
        case .embedded, nil: track.label.localizedCaseInsensitiveContains("OpenSubtitles")
        }
    }

    private static func canonicalOrUnd(_ raw: String?) -> String {
        let canonical = LanguageCatalog.canonical(raw ?? "")
        return canonical.isEmpty ? "und" : canonical
    }
}
