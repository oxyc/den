import Foundation

/// The audio and subtitle menu both Apple apps show: which tracks it lists, in what order, and the two lines each row
/// reads. Engine-neutral: the apps hand it `MediaTrack`s (or an add-on result's language) and map the answer back onto
/// their own track handles by id or index.
public enum TrackMenuPresentation {
    /// One menu row: the language on top, and what separates it from same-language rows below (nil = nothing to add).
    public struct Row: Sendable, Equatable {
        public let title: String
        public let detail: String?

        public init(title: String, detail: String?) {
            self.title = title
            self.detail = detail
        }
    }

    // MARK: Bitmap subtitles

    /// Whether a subtitle codec is a bitmap (PGS / DVB / DVD / XSUB) rather than text.
    ///
    /// Keyed on the CODEC, never the file extension: `sup` and `idx` name a container, and a `.srt` sidecar carrying a
    /// bitmap would be mislabelled by an extension test. Matched as substrings, because FFmpeg spells these
    /// `hdmv_pgs_subtitle`, `dvd_subtitle`, `dvb_subtitle`. The automatic subtitle pick reads the same answer, so a
    /// codec counts as a picture of text in the menu exactly when it does in the pick.
    public static func isBitmapSubtitle(codec: String) -> Bool {
        let codec = codec.lowercased()
        return bitmapSubtitleCodecs.contains(where: codec.contains)
    }

    private static let bitmapSubtitleCodecs = ["pgs", "dvd_subtitle", "dvb_subtitle", "xsub", "dvbsub"]

    // MARK: Which rows, in what order

    /// The embedded subtitles the menu lists: the viewer's shown languages (untagged tracks always pass), grouped by
    /// language — the preferred language first, then English, then A→Z — and within a language best-first by
    /// `TrackSelection.subtitleRank`, capped at `maximumPerLanguage` (0 = all). Ranking before the cap is what keeps
    /// a Blu-ray's leading `English (Forced)` from taking the only English slot. The selected track always keeps a
    /// row, at the head of its language.
    public static func visibleSubtitles(
        _ tracks: [MediaTrack], shownLanguages: [String], maximumPerLanguage: Int, preferredLanguage: String?,
        selectedID: Int?
    ) -> [MediaTrack] {
        let ranks = tracks.map {
            TrackSelection.subtitleRank(
                isForced: $0.isForced, isHearingImpaired: $0.isHearingImpaired, isCommentary: $0.isCommentary,
                isBitmap: $0.isBitmapSubtitle, isDefault: $0.isDefault
            )
        }
        return menuOrder(
            languages: tracks.map(\.languageCode), ranks: ranks,
            selectedIndex: selectedID.flatMap { id in tracks.firstIndex { $0.id == id } },
            shownLanguages: shownLanguages, maximumPerLanguage: maximumPerLanguage,
            preferredLanguage: preferredLanguage
        ).map { tracks[$0] }
    }

    /// The add-on subtitles the menu lists, as indices into `languages`: the same filter, language order, cap and
    /// selected-row rule as `visibleSubtitles`, keeping the add-on's own best-fit-first order within a language.
    public static func visibleExternalIndices(
        languages: [String], shownLanguages: [String], maximumPerLanguage: Int, preferredLanguage: String?,
        selectedIndex: Int?
    ) -> [Int] {
        menuOrder(
            languages: languages.map(Optional.some), ranks: nil, selectedIndex: selectedIndex,
            shownLanguages: shownLanguages, maximumPerLanguage: maximumPerLanguage,
            preferredLanguage: preferredLanguage
        )
    }

    // swiftlint:disable:next function_parameter_count
    private static func menuOrder(
        languages: [String?], ranks: [Int]?, selectedIndex: Int?, shownLanguages: [String],
        maximumPerLanguage: Int, preferredLanguage: String?
    ) -> [Int] {
        var groups: [String: [Int]] = [:]
        var keys: [String] = []
        for index in languages.indices where index == selectedIndex
            || SubtitleTrackVisibilityPolicy.allows(language: languages[index], shownLanguages: shownLanguages) {
            let key = SubtitleTrackVisibilityPolicy.canonicalBucket(languages[index])
            if groups[key] == nil { keys.append(key) }
            groups[key, default: []].append(index)
        }
        let preferred = preferredLanguage.map(LanguageCatalog.canonical)
        func priority(_ key: String) -> Int { key == preferred ? 0 : key == "en" ? 1 : 2 }
        func name(_ key: String) -> String { subtitleLanguage(languages[groups[key]![0]]) }
        let ordered = keys.sorted { a, b in
            if priority(a) != priority(b) { return priority(a) < priority(b) }
            return name(a).localizedCaseInsensitiveCompare(name(b)) == .orderedAscending
        }
        return ordered.flatMap { key -> [Int] in
            let ranked = groups[key]!.sorted { lhs, rhs in
                if lhs == selectedIndex { return true }
                if rhs == selectedIndex { return false }
                if let ranks, ranks[lhs] != ranks[rhs] { return ranks[lhs] > ranks[rhs] }
                return lhs < rhs
            }
            return maximumPerLanguage > 0 ? Array(ranked.prefix(maximumPerLanguage)) : ranked
        }
    }

    // MARK: A Hearth session's subtitles

    /// One of a Hearth session's subtitle rows, and what it reads.
    public struct HearthRow: Sendable, Equatable {
        public let track: HearthPlaybackTrack
        public let row: Row
    }

    /// A Hearth session's subtitle menu in the direct menu's shape: the file's own tracks (`builtIn`) and the downloads
    /// (`HearthTrackMatching.isDownload`), each filtered, ordered and capped as `visibleSubtitles` and
    /// `visibleExternalIndices` do, the active row always kept. A row reads its language on top. den-remux names rows
    /// "English (in file)" and "English · OpenSubtitles": the section says which, so the detail line keeps only what
    /// the name adds beyond the language. An own track the player enumerated (`engineTracks`, matched by
    /// `HearthTrackMatching.matchingTrack`) lends its roles: Image, Forced, SDH, Commentary.
    public static func hearthSubtitleRows(
        _ tracks: HearthPlaybackTracks, engineTracks: [MediaTrack], shownLanguages: [String],
        maximumPerLanguage: Int, preferredLanguage: String?, locale: Locale = .current, bundle: Bundle = .main
    ) -> (builtIn: [HearthRow], downloads: [HearthRow]) {
        let all = tracks.subtitles
        let own = all.filter { !HearthTrackMatching.isDownload($0) }
        let downloads = all.filter(HearthTrackMatching.isDownload)
        let active = tracks.subtitleSelection.active
        func code(_ track: HearthPlaybackTrack) -> String? {
            SubtitleTrackVisibilityPolicy.isUnknown(track.language) ? nil : track.language
        }
        /// The session's name less the words the section and the language already say.
        func addition(_ track: HearthPlaybackTrack) -> String {
            var name = track.label
            for suffix in [" (in file)", " · OpenSubtitles"] where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
            }
            let language = subtitleLanguage(code(track), locale: locale, bundle: bundle)
            return name.caseInsensitiveCompare(language) == .orderedSame
                || name.caseInsensitiveCompare(LanguageCatalog.name(track.language) ?? "") == .orderedSame ? "" : name
        }
        let ownTracks = own.enumerated().map { offset, track -> MediaTrack in
            let matched = HearthTrackMatching.matchingTrack(for: track, in: all, available: engineTracks)
            return MediaTrack(id: offset, kind: .subtitle, label: addition(track), languageCode: code(track),
                              codec: matched?.codec ?? "", isForced: matched?.isForced ?? false,
                              isHearingImpaired: matched?.isHearingImpaired ?? false,
                              isCommentary: matched?.isCommentary ?? false,
                              isBitmapSubtitle: matched?.isBitmapSubtitle ?? false)
        }
        let visibleOwn = visibleSubtitles(
            ownTracks, shownLanguages: shownLanguages, maximumPerLanguage: maximumPerLanguage,
            preferredLanguage: preferredLanguage, selectedID: own.firstIndex { $0.handle == active })
        let builtIn = zip(visibleOwn, subtitleRows(visibleOwn, locale: locale, bundle: bundle)).map {
            HearthRow(track: own[$0.id], row: $1)
        }
        let shownDownloads = visibleExternalIndices(
            languages: downloads.map(\.language), shownLanguages: shownLanguages,
            maximumPerLanguage: maximumPerLanguage, preferredLanguage: preferredLanguage,
            selectedIndex: downloads.firstIndex { $0.handle == active }
        ).map { downloads[$0] }
        let titles = externalTitles(languages: shownDownloads.map(\.language), locale: locale, bundle: bundle)
        let downloadRows = zip(shownDownloads, titles).map { track, title in
            HearthRow(track: track, row: Row(title: title, detail: addition(track).isEmpty ? nil : addition(track)))
        }
        return (builtIn, downloadRows)
    }

    // MARK: What each row reads

    /// Audio rows: the language, and below it the channel layout / Atmos, codec, Commentary / SDH and any container
    /// title that adds to those. Rows identical on both lines are numbered ("English 1", "English 2").
    ///
    /// The menu's own words ("Unknown", "Forced", "SDH", …) are read in `locale`'s language from the host app's
    /// catalog in `bundle`, as `ShelfHeading` and `AirWindow` resolve theirs; language names, codecs and container
    /// titles are shown as they are.
    public static func audioRows(_ tracks: [MediaTrack], locale: Locale = .current, bundle: Bundle = .main) -> [Row] {
        let details = tracks.map { audioDetail($0, locale: locale, bundle: bundle) }
        let titles = disambiguated(zip(tracks, details).map { (audioBase($0, locale: locale, bundle: bundle), $1) })
        return zip(titles, details).map { Row(title: $0, detail: $1) }
    }

    /// Built-in subtitle rows: the language ("Unknown" for an untagged track), and below it Image / Forced / SDH /
    /// Commentary and any container title ("Latin American", "Signs & Songs"). Numbered and localized like
    /// `audioRows`.
    public static func subtitleRows(_ tracks: [MediaTrack], locale: Locale = .current,
                                    bundle: Bundle = .main) -> [Row] {
        let details = tracks.map { subtitleDetail($0, locale: locale, bundle: bundle) }
        let titles = disambiguated(zip(tracks, details).map {
            (subtitleLanguage($0.languageCode, locale: locale, bundle: bundle), $1)
        })
        return zip(titles, details).map { Row(title: $0, detail: $1) }
    }

    /// Add-on subtitle row titles: the language, numbered where it repeats. Each app writes its own detail line from
    /// what its add-on result carries.
    public static func externalTitles(languages: [String], locale: Locale = .current,
                                      bundle: Bundle = .main) -> [String] {
        numbered(languages.map { subtitleLanguage($0, locale: locale, bundle: bundle) })
    }

    /// A subtitle's language label. Unlike audio, an untagged subtitle's codec ("srt"/"subrip") is meaningless to
    /// show, so format tokens and undetermined languages collapse to "Unknown".
    public static func subtitleLanguage(_ raw: String?, locale: Locale = .current, bundle: Bundle = .main) -> String {
        guard let raw, !SubtitleTrackVisibilityPolicy.isUnknown(raw) else {
            return text("Unknown", locale: locale, bundle: bundle)
        }
        // OpenSubtitles' non-ISO Brazilian-Portuguese codes that LanguageCatalog can't resolve.
        if ["pob", "pb"].contains(raw.lowercased()) { return "Portuguese (Brazil)" }
        return LanguageCatalog.name(raw) ?? raw
    }

    /// Number only rows whose language *and* detail line are both identical (genuinely indistinguishable tracks →
    /// "Spanish 1" / "Spanish 2"). Rows already separated by their detail line keep a clean language.
    private static func disambiguated(_ rows: [(base: String, detail: String?)]) -> [String] {
        func key(_ row: (base: String, detail: String?)) -> String { "\(row.base)\u{1}\(row.detail ?? "")" }
        var totals: [String: Int] = [:]
        rows.forEach { totals[key($0), default: 0] += 1 }
        var seen: [String: Int] = [:]
        return rows.map { row in
            guard totals[key(row), default: 0] > 1 else { return row.base }
            seen[key(row), default: 0] += 1
            return "\(row.base) \(seen[key(row)]!)"
        }
    }

    private static func numbered(_ labels: [String]) -> [String] {
        var totals: [String: Int] = [:]
        labels.forEach { totals[$0, default: 0] += 1 }
        var seen: [String: Int] = [:]
        return labels.map { label in
            guard totals[label, default: 0] > 1 else { return label }
            seen[label, default: 0] += 1
            return "\(label) \(seen[label]!)"
        }
    }

    /// An audio track's language name where known, else the raw language or codec (a codec like "eac3" is still
    /// informative for an untagged audio track).
    private static func audioBase(_ track: MediaTrack, locale: Locale, bundle: Bundle) -> String {
        if let language = track.languageCode, let name = LanguageCatalog.name(language) { return name }
        if let language = track.languageCode { return language }
        return track.codec.isEmpty ? text("Unknown", locale: locale, bundle: bundle) : track.codec
    }

    /// A detail line from English parts: the container title is compared against the English words (a title like
    /// "Director's Commentary" restates "Commentary" in every interface language), then the words are localized.
    private static func detailLine(_ parts: [String], title: String?, locale: Locale, bundle: Bundle) -> String? {
        var shown = parts.map { text($0, locale: locale, bundle: bundle) }
        if let title, !parts.contains(where: { title.localizedCaseInsensitiveContains($0) }) { shown.append(title) }
        return shown.isEmpty ? nil : shown.joined(separator: " · ")
    }

    /// One of the menu's own words in `locale`'s language. English, and any word the catalog lacks, stay as written.
    private static func text(_ key: String, locale: Locale, bundle: Bundle) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        guard language != "en",
              let localized = bundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:))
        else { return key }
        return localized.localizedString(forKey: key, value: key, table: "Localizable")
    }

    private static func audioDetail(_ track: MediaTrack, locale: Locale, bundle: Bundle) -> String? {
        var parts: [String] = []
        if track.isAtmos { parts.append("Atmos") } else if let channels = channelLabel(track.channels) {
            parts.append(channels)
        }
        if let codec = codecLabel(track.codec) { parts.append(codec) }
        if track.isCommentary { parts.append("Commentary") }
        if track.isHearingImpaired { parts.append("SDH") }
        return detailLine(parts, title: trackTitle(track), locale: locale, bundle: bundle)
    }

    /// Bitmap tracks are pictures of text: they render, but can't be restyled or resized the way a text cue can, so
    /// the row says which kind it is rather than looking identical to one.
    private static func subtitleDetail(_ track: MediaTrack, locale: Locale, bundle: Bundle) -> String? {
        var parts: [String] = []
        if track.isBitmapSubtitle { parts.append("Image") }
        if track.isForced { parts.append("Forced") }
        if track.isHearingImpaired { parts.append("SDH") }
        if track.isCommentary { parts.append("Commentary") }
        return detailLine(parts, title: trackTitle(track), locale: locale, bundle: bundle)
    }

    private static func channelLabel(_ channels: Int) -> String? {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        case let c where c > 2: return "\(c)ch"
        default: return nil
        }
    }

    private static func codecLabel(_ codec: String) -> String? {
        switch codec.lowercased() {
        case "eac3": return "Dolby Digital+"
        case "ac3": return "Dolby Digital"
        case "truehd": return "TrueHD"
        case "dts", "dca": return "DTS"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "mp3": return "MP3"
        case let c where c.hasPrefix("pcm"): return "PCM"
        default: return nil
        }
    }

    /// The container's name for the track when it adds signal beyond language/codec. AetherEngine synthesizes
    /// "SPA (subrip)" / "Track 3 (subrip)" when there's no tag; those, and a name that merely restates the language,
    /// carry nothing extra.
    private static func trackTitle(_ track: MediaTrack) -> String? {
        let name = track.label.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        if name == "\(track.languageCode?.uppercased() ?? "") (\(track.codec))" { return nil }
        if name.hasPrefix("Track ") && name.hasSuffix("(\(track.codec))") { return nil }
        if let language = track.languageCode, let display = LanguageCatalog.name(language),
           name.caseInsensitiveCompare(display) == .orderedSame { return nil }
        return name
    }
}
