import Foundation

/// A TMDB numeric id, typed so it can't be mixed with other integers.
public struct TMDBID: Hashable, Codable, Sendable, RawRepresentable, CustomStringConvertible {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public init(_ value: Int) { self.rawValue = value }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(Int.self)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
    public var description: String { String(rawValue) }
}

/// An IMDb id (`tt0137523`). Addons are keyed by these; the TMDB↔IMDb bridge
/// (`/external_ids`) resolves them.
public struct IMDbID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init?(_ raw: String?) {
        guard let raw, raw.hasPrefix("tt"), raw.count > 2 else { return nil }
        rawValue = raw
    }
    public var description: String { rawValue }
}

/// The universal identity key: TMDB id + what it is. Never pass a bare `Int`.
public struct MediaIdentifier: Hashable, Codable, Sendable {
    public let id: TMDBID
    public let mediaType: MediaType
    public init(id: TMDBID, mediaType: MediaType) {
        self.id = id
        self.mediaType = mediaType
    }
    public init(_ id: Int, _ mediaType: MediaType) {
        self.init(id: TMDBID(id), mediaType: mediaType)
    }

    /// Stable accessibility id for this title's poster — one spelling for the UITest selectors. The poster
    /// cards/rows each re-derived it inline (some from a `MediaItem.tmdbID`, one from a bare id's `.id`),
    /// which is exactly how a selector silently drifts.
    public var posterAccessibilityID: String { "poster_\(mediaType.rawValue)_\(id.rawValue)" }
}
