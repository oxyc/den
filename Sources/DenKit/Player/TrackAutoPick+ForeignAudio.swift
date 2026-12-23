import Foundation

extension TrackAutoPick {
    /// A release whose every audio track is in a language nobody asked for.
    public struct ForeignOnlyAudio: Sendable, Equatable {
        /// The canonical languages the file's tracks carry, in track order, without repeats.
        public let tracks: [String]
        /// The canonical languages that would have made it suitable, in the order they were asked for.
        public let wanted: [String]

        public init(tracks: [String], wanted: [String]) {
            self.tracks = tracks
            self.wanted = wanted
        }

        /// For the device log: what the file has against what was wanted.
        public var summary: String {
            "audio only in [\(tracks.joined(separator: ","))], wanted [\(wanted.joined(separator: ","))]"
        }
    }

    /// Whether an opened file can only be heard in a language the viewer has no use for, so an automatic source
    /// pick should move on to the next release. Returns nil when it is fine to play: some track is the title's
    /// original language, a preferred one, or the one already heard this session; a track carries no language tag
    /// (nothing can be said of it); or nothing is known to compare against. Languages arrive as ISO 639-2 from a
    /// container and 639-1 from a preference, and compare through `LanguageCatalog.canonical`.
    public static func foreignOnlyAudio(trackLanguages: [String?], original: String?, preferred: [String],
                                        kept: String?) -> ForeignOnlyAudio? {
        let tracks = trackLanguages.map(keptLanguage)
        guard !tracks.isEmpty, !tracks.contains(where: { $0 == nil }) else { return nil }
        let heard = unique(tracks.compactMap { $0 })
        let wanted = unique(([kept] + preferred.map { Optional($0) } + [original]).compactMap(keptLanguage))
        guard !wanted.isEmpty, wanted.allSatisfy({ !heard.contains($0) }) else { return nil }
        return ForeignOnlyAudio(tracks: heard, wanted: wanted)
    }

    private static func unique(_ languages: [String]) -> [String] {
        var seen = Set<String>()
        return languages.filter { seen.insert($0).inserted }
    }
}
