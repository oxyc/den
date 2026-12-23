import Foundation

/// A validated Stremio addon manifest (`GET {base}/manifest.json`). Den consumes
/// `stream` + `subtitles` for playback and `catalog` for browse rows (ADDON-01); it still
/// ignores addon `meta` for discovery (that's TMDB).
public struct AddonManifest: Sendable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let resources: [String]   // "stream", "subtitles", "catalog", …
    public let types: [String]       // "movie", "series"
    /// Declared catalogs (`catalog` addons) — each becomes a browse row on the matching-type tab.
    public let catalogs: [AddonCatalog]
    /// A Den addon's install id (`denInstallId`), as its `REVOKED_INSTALLS` takes it: what revokes this one install.
    public let installID: String?
    /// The sources a Den addon credits (`denAttribution`), in display order; stock addons have none.
    public let attributions: [Attribution]
    /// What a Den addon declares it offers (`denCapabilities`, den-spec capabilities-v1); nil when the manifest has no
    /// valid field, which `supports(_:)` answers from the id.
    public let capabilities: Set<String>?

    public init(id: String, name: String, version: String,
                resources: [String], types: [String], catalogs: [AddonCatalog] = [], installID: String? = nil,
                attributions: [Attribution] = [], capabilities: Set<String>? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.resources = resources
        self.types = types
        self.catalogs = catalogs
        self.installID = installID
        self.attributions = attributions
        self.capabilities = capabilities
    }

    public func provides(_ resource: String) -> Bool { resources.contains(resource) }

    /// den-spec capabilities-v1 §3: a declared list decides alone; a manifest without one is judged by the id that
    /// implied the capability before the field. Only the id comparison is replaced: resources, install validation,
    /// signatures and live probes stay with the caller.
    public func supports(_ capability: AddonCapability) -> Bool {
        if let capabilities { return capabilities.contains(capability.rawValue) }
        return id == capability.legacyManifestID
    }
}

/// The capabilities a Den client branches on (den-spec capabilities-v1 §2).
public enum AddonCapability: String, Sendable, CaseIterable {
    /// Den's dataset protocol: `/dataset`, policy-scoped catalogs, shareable catalog metas, title maturity.
    case dataset
    /// May be the household's playback authority (playback-sessions-v1).
    case playbackSessions
    case readResources
    case jobs
    case activity
    /// Trailer metas at the install origin's `/reel` mount.
    case trailers
    /// `PUT <base>/wake/target` (wake-controller-v1).
    case wakeController
    /// den-remux's segment scanner takes this install as an episode's release source.
    case segmentScan

    /// The manifest id that implied this capability before `denCapabilities`.
    public var legacyManifestID: String {
        switch self {
        case .dataset: "com.den.atlas"
        case .playbackSessions, .readResources, .jobs, .activity, .trailers, .wakeController, .segmentScan:
            "com.den.hearth"
        }
    }
}

/// One source credit (den-spec `wire/attribution-v1`): the whole statement as plain text, optionally the part of it
/// that links and where it links. Only an https `url` is kept; anything else is dropped and the statement stays.
public struct Attribution: Sendable, Equatable {
    public let text: String
    public let link: String?
    public let url: URL?

    public init(text: String, link: String? = nil, url: String? = nil) {
        self.text = text
        self.link = link
        self.url = url.flatMap(URL.init(string:)).flatMap { $0.scheme?.lowercased() == "https" && $0.host != nil ? $0 : nil }
    }

    /// The statement for a screen that can't follow a link (tvOS): the address is spelled out after the linked words,
    /// so a license or terms that require the link still reach the reader — unless the text already names it.
    public var displayText: String {
        guard let url, let host = url.host else { return text }
        let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        let address = (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + path
        guard !text.localizedCaseInsensitiveContains(address) else { return text }
        if let link, let range = text.range(of: link) {
            return text.replacingCharacters(in: range, with: "\(link) (\(address))")
        }
        return text.hasSuffix(".") ? "\(text.dropLast()) (\(address))." : "\(text) (\(address))"
    }
}

/// The Den **superset** resources (beyond stock Stremio's `stream`/`catalog`/`meta`/`subtitles`) that Den
/// understands. Kept as named constants so routing (`manifest.provides(DenAddonResource.dataset)`) can't drift
/// from a stray string literal.
public enum DenAddonResource {
    /// FP-1 — a Feature Provider: the addon serves `{base}/dataset.json` (a `DatasetDescriptor`) pointing at a
    /// downloadable labels+vectors recommendation dataset that Den syncs on-device and refreshes periodically.
    public static let dataset = "dataset"
}

/// One catalog a `catalog` addon declares (`{type, id, name}`), e.g. `{movie, nfx, "Netflix"}`.
public struct AddonCatalog: Sendable, Equatable, Identifiable {
    public let type: MediaType
    public let catalogID: String
    public let name: String
    public let heading: ShelfHeading?
    /// The catalog declares a `country` extra (den-atlas's region-aware "most popular" rows) — so the
    /// app forwards the device region on the request. Absent → the addon uses its own default.
    public let supportsCountry: Bool
    /// The catalog declares a `search` extra (Stremio's native search) — so it can answer
    /// `/catalog/{type}/{id}/search={q}.json`. Den fuses such a catalog's hits into text search (ADDON-03).
    public let supportsSearch: Bool
    /// The catalog declares a `skip` extra — so it can be paged past its first response. Stremio's `skip` is an
    /// item OFFSET; a short page means the end (there is no total count in the protocol).
    public let supportsSkip: Bool
    /// The declared options for Stremio's `genre` extra — its one generic single-select facet slot (real addons
    /// overload it: Cinemeta puts *years* in it). Empty when the catalog declares no options, which includes any
    /// legacy `extraSupported`-only manifest — the slot's existence is knowable, its values are not.
    public let genreOptions: [String]
    /// Extras the addon requires; a catalog is unusable as a plain row if it demands one we can't supply.
    public let requiredExtras: [String]
    /// The TMDB watch-provider id(s) this catalog covers, when the addon declares them (den-atlas's
    /// `denProviderIds`; JustWatch's package id is the same number). Empty for a generic or cross-provider
    /// catalog. This is what lets a chart row be matched to a `WatchService` without parsing its name.
    ///
    /// A SET because the id is per-country: Prime Video is 119 in most markets and 9 in the US, and the
    /// manifest can't know which country it will be used from.
    public let serviceIDs: Set<Int>
    /// Whether this catalog covers `serviceID` — matching any of the ids the addon declared.
    public func covers(_ serviceID: Int) -> Bool { serviceIDs.contains(serviceID) }
    /// Stable row id across an addon (an addon can declare the same catalog for movie + series).
    public var id: String { "\(type.rawValue):\(catalogID)" }

    /// Whether this catalog can be rendered as a plain browse row — i.e. every extra it *requires* is one we
    /// can supply. A catalog demanding `genre` can't be, options or not: no browse path sends a genre, so the bare
    /// request answers nothing. Nor can one requiring `search`.
    public var isBrowsable: Bool {
        requiredExtras.allSatisfy { name in
            switch name {
            case "country": return supportsCountry
            case "skip": return true          // we can always send skip=0
            default: return false             // search, or anything we don't understand
            }
        }
    }

    public init(type: MediaType, catalogID: String, name: String, heading: ShelfHeading? = nil,
                supportsCountry: Bool = false, supportsSearch: Bool = false,
                supportsSkip: Bool = false, genreOptions: [String] = [],
                requiredExtras: [String] = [], serviceIDs: Set<Int> = []) {
        self.type = type
        self.catalogID = catalogID
        self.name = name
        self.heading = heading
        self.supportsCountry = supportsCountry
        self.supportsSearch = supportsSearch
        self.supportsSkip = supportsSkip
        self.genreOptions = genreOptions
        self.requiredExtras = requiredExtras
        self.serviceIDs = serviceIDs
    }
}

/// One item from a `catalog` response (`.metas[]`). IMDb-keyed on the wire, but carries `moviedb_id`
/// (TMDB) — the bridge into Den's identity — plus its own poster (often hosted off-TMDB).
public struct AddonCatalogItem: Sendable, Equatable {
    public let moviedbID: Int?
    public let imdbID: String?
    public let type: MediaType
    public let name: String
    public let posterURL: URL?
    public let year: Int?
    public let imdbRating: Double?
    public let popularity: Double
    /// When the title lands on the service (den-atlas's `denAt`), for an arrivals chart. nil everywhere else,
    /// which is the normal case: a popularity chart never carries one.
    public let arrivesAt: Date?

    public init(moviedbID: Int?, imdbID: String?, type: MediaType, name: String,
                posterURL: URL?, year: Int?, imdbRating: Double?, popularity: Double,
                arrivesAt: Date? = nil) {
        self.moviedbID = moviedbID
        self.imdbID = imdbID
        self.type = type
        self.name = name
        self.posterURL = posterURL
        self.year = year
        self.imdbRating = imdbRating
        self.popularity = popularity
        self.arrivesAt = arrivesAt
    }

    /// Maps into a `MediaItem` via `moviedb_id` (so posters/detail/play flow through Den's TMDB pipeline);
    /// items without a TMDB id are dropped (they can't open a detail page). The poster is the addon's own
    /// absolute URL, which `TMDBImage.poster` passes through — no extra TMDB fetch to render the row.
    public func toMediaItem() -> MediaItem? {
        guard let moviedbID else { return nil }
        let releaseDate = year.flatMap {
            Calendar(identifier: .gregorian).date(from: DateComponents(year: $0, month: 1, day: 1))
        }
        return MediaItem(
            identifier: MediaIdentifier(moviedbID, type),
            title: name,
            overview: "",
            posterPath: posterURL?.absoluteString,
            backdropPath: nil,
            voteAverage: imdbRating ?? 0,
            releaseDate: releaseDate,
            genreIDs: [],
            originalLanguage: nil,
            popularity: popularity,
            arrivesAt: arrivesAt,
            ratingSource: .imdb)
    }
}

/// Stream `behaviorHints` (V2-03 / SPEC): honored at playback.
public struct BehaviorHints: Sendable, Equatable {
    /// Up-Next auto-pick grouping.
    public let bingeGroup: String?
    /// Force the universal engine (not web-ready for AVPlayer).
    public let notWebReady: Bool
    /// Per-stream HTTP headers the player MUST send (some hosts refuse a request without them).
    public let proxyHeaders: [String: String]?
    /// Allowed countries (the Stremio wire field is `countryWhitelist`).
    public let countryAllowlist: [String]?
    /// OpenSubtitles hash matching.
    public let videoHash: String?
    public let videoSize: Int?
    /// The release file name (e.g. `Movie.2024.2160p.UHD.BluRay.REMUX.HDR.HEVC-GROUP.mkv`).
    ///
    /// Distinct from `AddonStream.title`, which is a *display* label an addon composes for the
    /// picker. Subtitle providers rank on release fit when there is no hash match, and they need the
    /// real name to do it — the display label just looks like one.
    public let filename: String?

    public static let none = BehaviorHints(bingeGroup: nil, notWebReady: false,
                                           proxyHeaders: nil, countryAllowlist: nil,
                                           videoHash: nil, videoSize: nil, filename: nil)

    public init(bingeGroup: String?, notWebReady: Bool, proxyHeaders: [String: String]?,
                countryAllowlist: [String]?, videoHash: String?, videoSize: Int?,
                filename: String? = nil) {
        self.bingeGroup = bingeGroup
        self.notWebReady = notWebReady
        self.proxyHeaders = proxyHeaders
        self.countryAllowlist = countryAllowlist
        self.videoHash = videoHash
        self.videoSize = videoSize
        self.filename = filename
    }
}

/// One stream option from an addon `/stream` response. Den plays **http(s) url**
/// streams; entries without a url (`infoHash`, `ytId`, …) are dropped — Den has no
/// acquisition logic of its own, so whatever produces a playable url happens inside the addon.
public struct AddonStream: Sendable, Equatable, Identifiable {
    public let id: String
    public let url: URL
    /// The addon's display title (many addons encode resolution/codec/size here).
    public let title: String
    /// Verbatim source-list copy. nil is a legacy response and keeps `title` as the display path.
    public let presentation: SourcePresentation?
    /// Neutral source-list controls. nil is a legacy response and keeps the pre-contract controls.
    public let sourceControl: SourceControl?
    public let behaviorHints: BehaviorHints
    /// Optional display metadata supplied by the addon (its `attributes`), so the app shows
    /// resolution/HDR/codec badges without parsing the title on-device. `nil` for addons that don't
    /// provide it — the app then just shows the raw title.
    public let serverMetadata: StreamMetadata?

    public init(id: String, url: URL, title: String, behaviorHints: BehaviorHints,
                serverMetadata: StreamMetadata? = nil, presentation: SourcePresentation? = nil,
                sourceControl: SourceControl? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.behaviorHints = behaviorHints
        self.serverMetadata = serverMetadata
        self.presentation = presentation
        self.sourceControl = sourceControl
    }
}

/// Parsed trailers from an addon `/meta` response (T3). Two shapes:
/// **direct-URL** (Fusion `meta.links[].trailers`, a playable `.mp4`/`.m3u8`) →
/// inline; **YouTube id** (Stremio `meta.trailers[].source`) → the Open-in-YouTube floor.
public struct AddonMeta: Sendable, Equatable {
    public let directTrailerURLs: [URL]
    public let youtubeIDs: [String]
    public init(directTrailerURLs: [URL], youtubeIDs: [String]) {
        self.directTrailerURLs = directTrailerURLs
        self.youtubeIDs = youtubeIDs
    }
    public static let none = AddonMeta(directTrailerURLs: [], youtubeIDs: [])
}

/// A subtitle track from an addon `/subtitles` response.
public struct AddonSubtitle: Sendable, Equatable, Identifiable {
    public let id: String
    public let url: URL
    public let language: String
    /// Detail for the picker (den-subtitles supplies these; generic addons leave them at defaults).
    /// The uploader's release string, e.g. "Fight.Club.1999.1080p.BluRay.x264-GROUP".
    public let release: String?
    public let hd: Bool
    /// This sub was matched to the exact playing file by hash → already in sync.
    public let hashMatch: Bool
    public let trusted: Bool
    public let downloads: Int
    /// Machine- or AI-translated (low quality) — shown dimmed / demoted.
    public let machineTranslated: Bool
    public let foreignPartsOnly: Bool
    public let looksDubbed: Bool

    public init(id: String, url: URL, language: String, release: String? = nil, hd: Bool = false,
                hashMatch: Bool = false, trusted: Bool = false, downloads: Int = 0,
                machineTranslated: Bool = false, foreignPartsOnly: Bool = false,
                looksDubbed: Bool = false) {
        self.id = id
        self.url = url
        self.language = language
        self.release = release
        self.hd = hd
        self.hashMatch = hashMatch
        self.trusted = trusted
        self.downloads = downloads
        self.machineTranslated = machineTranslated
        self.foreignPartsOnly = foreignPartsOnly
        self.looksDubbed = looksDubbed
    }
}
