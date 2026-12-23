import Foundation

/// Whether a release will play in a language the viewer wants, judged from what the file actually
/// contains rather than from its title.
///
/// The question this answers is narrow on purpose: **is this a dub?** Not "which languages are here" —
/// that is a list nobody reads from a sofa — and not "are there subtitles", which is a separate concern
/// the player's own menus already serve. A Swedish series offered as an Italian dub is the failure worth
/// a badge; everything else is noise.
public enum AudioVerdict: Equatable, Sendable {
    /// Nobody read the file. Says nothing, shows nothing — an unprobed release is unknown, not deficient.
    case unknown
    /// Contains audio the viewer wants (their preference, or the title's own language).
    case wanted
    /// Contains audio, none of it wanted. Carries the single language when there is exactly one, so the
    /// badge can name it — "Italian dub" explains itself in a way "Dubbed" does not.
    case dubbed(only: String?)

    /// Whether this should sink in the pick order. Only a PROVEN dub does — an unprobed release is
    /// unknown, not bad, and must never be demoted for a fact nobody established.
    public var isDub: Bool {
        if case .dubbed = self { return true }
        return false
    }
}

public enum AudioJudgement {
    /// Judge a release.
    ///
    /// - `original` is the title's own language (TMDB's `original_language`), which only the app knows —
    ///   the addon reports what is in the file and nothing about what the title is.
    /// - `preferred` is the viewer's audio-language setting, when they have one. Someone who prefers
    ///   Italian is not being dubbed at by an Italian track, so their preference counts as wanted too.
    ///
    /// **An untagged track counts as wanted.** A muxer that wrote no language usually didn't bother, and
    /// what it didn't bother to label is nearly always the source audio — a dub is the thing someone went
    /// out of their way to add, and labels. Treating untagged as suspect would put a warning on a large
    /// share of ordinary releases; treating it as original costs at most a missed warning on a rare one.
    public static func verdict(for metadata: StreamMetadata,
                               original: String?,
                               preferred: String? = nil) -> AudioVerdict {
        guard metadata.wasProbed else { return .unknown }
        if metadata.untaggedAudioTracks > 0 { return .wanted }
        let languages = metadata.audioLanguages.map { LanguageCatalog.canonical($0) }
        guard !languages.isEmpty else { return .unknown }   // probed, but the container named nothing
        let wanted = [preferred, original]
            .compactMap { $0 }
            .map { LanguageCatalog.canonical($0) }
        // No idea what the title's own language is (a bare addon result, metadata still loading) — then
        // nothing here is a dub, because there is nothing to be a dub OF.
        guard !wanted.isEmpty else { return .unknown }
        if languages.contains(where: wanted.contains) { return .wanted }
        return .dubbed(only: languages.count == 1 ? languages[0] : nil)
    }
}
