import Foundation

/// Projection context sent to Hearth `read-resources-v1` routes.
public struct HearthReadProjectionContext: Encodable, Equatable, Sendable {
    public struct ContentPolicy: Encodable, Equatable, Sendable {
        public let maximumAge: Int?
        public let unknownRatings: AddonContentPolicyGate.UnknownRatings
        public let revision: String

        public init(
            maximumAge: Int? = nil,
            unknownRatings: AddonContentPolicyGate.UnknownRatings = .allow,
            revision: String = "default"
        ) {
            self.maximumAge = maximumAge
            self.unknownRatings = unknownRatings
            self.revision = revision
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(maximumAge, forKey: .maximumAge)
            try container.encode(unknownRatings.rawValue, forKey: .unknownRatings)
            try container.encode(revision, forKey: .revision)
        }

        private enum CodingKeys: String, CodingKey {
            case maximumAge, unknownRatings, revision
        }
    }

    public let interfaceLocale: String
    public let profileID: String
    public let contentPolicy: ContentPolicy
    public let kidApprovals: [AddonContentIdentity]

    public init(
        interfaceLocale: String,
        profileID: String,
        contentPolicy: ContentPolicy = .init(),
        kidApprovals: [AddonContentIdentity] = []
    ) {
        self.interfaceLocale = interfaceLocale
        self.profileID = profileID
        self.contentPolicy = contentPolicy
        self.kidApprovals = kidApprovals
    }

    public var policyGate: AddonContentPolicyGate {
        AddonContentPolicyGate(
            maximumAge: contentPolicy.maximumAge,
            unknownRatings: contentPolicy.unknownRatings,
            approvedKeys: Set(kidApprovals.map(\.storageKey))
        )
    }

    private enum CodingKeys: String, CodingKey {
        case interfaceLocale
        case profileID = "profileId"
        case contentPolicy
        case kidApprovals
    }
}

public enum HearthReadResourceSupport: String, Decodable, Equatable, Sendable {
    case declared
    case recognized
    case executable
    case tested

    public var isInvocable: Bool { self == .executable || self == .tested }
}

public struct HearthReadResource: Equatable, Sendable {
    public let name: String
    public let types: [String]
    public let idPrefixes: [String]
    public let support: HearthReadResourceSupport

    public init(name: String, types: [String], idPrefixes: [String], support: HearthReadResourceSupport) {
        self.name = name
        self.types = types
        self.idPrefixes = idPrefixes
        self.support = support
    }
}

public struct HearthReadExtra: Equatable, Hashable, Sendable {
    public let name: String
    public let required: Bool
    public let choices: [String]?
    public let maximumSelections: Int?

    public init(name: String, required: Bool, choices: [String]? = nil, maximumSelections: Int? = nil) {
        self.name = name
        self.required = required
        self.choices = choices
        self.maximumSelections = maximumSelections
    }
}

public struct HearthReadCatalog: Equatable, Hashable, Sendable, Identifiable {
    public let type: String
    public let catalogID: String
    public let name: String
    public let extras: [HearthReadExtra]

    public var id: String { "\(type):\(catalogID)" }

    public init(type: String, catalogID: String, name: String, extras: [HearthReadExtra] = []) {
        self.type = type
        self.catalogID = catalogID
        self.name = name
        self.extras = extras
    }

    public var supportsPagination: Bool {
        extras.contains { $0.name == "skip" }
    }

    public var filterExtras: [HearthReadExtra] {
        extras.filter { $0.name != "skip" }
    }

    public var initialArguments: [String: HearthReadArgumentValue] {
        var result: [String: HearthReadArgumentValue] = [:]
        for extra in filterExtras where extra.required {
            if let first = extra.choices?.first, !first.isEmpty {
                result[extra.name] = .single(first)
            }
        }
        return result
    }

    public func hasMissingRequiredExtras(in arguments: [String: HearthReadArgumentValue]) -> Bool {
        filterExtras.contains { extra in
            guard extra.required else { return false }
            switch arguments[extra.name] {
            case .single(let value): return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .multiple(let values): return values.isEmpty
            case nil: return true
            }
        }
    }
}

public enum HearthReadArgumentValue: Equatable, Hashable, Sendable {
    case single(String)
    case multiple([String])
}

public struct HearthReadAddon: Equatable, Sendable, Identifiable {
    public let authority: String
    public let manifestID: String
    public let manifestVersion: String
    public let name: String
    public let description: String?
    public let catalogs: [HearthReadCatalog]
    public let resources: [HearthReadResource]

    public var id: String { authority }

    public init(
        authority: String, manifestID: String, manifestVersion: String,
        name: String, description: String? = nil,
        catalogs: [HearthReadCatalog], resources: [HearthReadResource]
    ) {
        self.authority = authority
        self.manifestID = manifestID
        self.manifestVersion = manifestVersion
        self.name = name
        self.description = description
        self.catalogs = catalogs
        self.resources = resources
    }

    public var unsupportedResources: [HearthReadResource] {
        resources.filter { !$0.support.isInvocable }
    }
}

public struct HearthReadArtwork: Equatable, Hashable, Sendable {
    public let poster: URL?
    public let background: URL?
    public let logo: URL?
    public let thumbnail: URL?

    public init(poster: URL? = nil, background: URL? = nil, logo: URL? = nil, thumbnail: URL? = nil) {
        self.poster = poster
        self.background = background
        self.logo = logo
        self.thumbnail = thumbnail
    }
}

public struct HearthReadFacts: Equatable, Hashable, Sendable {
    public let description: String?
    public let releaseInfo: String?
    public let runtime: String?
    public let country: String?
    public let language: String?
    public let genres: [String]
    public let rating: String?

    public init(
        description: String? = nil, releaseInfo: String? = nil, runtime: String? = nil,
        country: String? = nil, language: String? = nil, genres: [String] = [], rating: String? = nil
    ) {
        self.description = description
        self.releaseInfo = releaseInfo
        self.runtime = runtime
        self.country = country
        self.language = language
        self.genres = genres
        self.rating = rating
    }

    public var summaryParts: [String] {
        [releaseInfo, runtime, country, language].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
    }
}

public struct HearthReadCatalogItem: Equatable, Hashable, Sendable, Identifiable {
    public let identity: AddonContentIdentity
    public let name: String
    public let external: [AddonContentIdentity]
    public let minimumAge: Int?
    public let artwork: HearthReadArtwork
    public let facts: HearthReadFacts

    public var id: String { identity.storageKey }

    public init(
        identity: AddonContentIdentity, name: String,
        external: [AddonContentIdentity] = [], minimumAge: Int? = nil,
        artwork: HearthReadArtwork = .init(), facts: HearthReadFacts = .init()
    ) {
        self.identity = identity
        self.name = name
        self.external = external
        self.minimumAge = minimumAge
        self.artwork = artwork
        self.facts = facts
    }
}

public enum HearthReadLinkAction: Equatable, Hashable, Sendable {
    case external(URL)
    case catalog(authority: String, type: String, catalogID: String, arguments: [String: HearthReadArgumentValue])
    case content(identity: AddonContentIdentity, video: AddonVideoIdentity?)
}

public struct HearthReadLink: Equatable, Hashable, Sendable {
    public let label: String
    public let category: String?
    public let action: HearthReadLinkAction

    public init(label: String, category: String? = nil, action: HearthReadLinkAction) {
        self.label = label
        self.category = category
        self.action = action
    }
}

public struct HearthReadSubtitleTrack: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let language: String
    public let label: String?
    public let deliveryURL: URL?

    public init(id: String, language: String, label: String? = nil, deliveryURL: URL? = nil) {
        self.id = id
        self.language = language
        self.label = label
        self.deliveryURL = deliveryURL
    }
}

public struct HearthReadSourceOption: Equatable, Hashable, Sendable, Identifiable {
    public let sourceOptionID: String
    public let readiness: SourceListReadiness
    public let actions: Set<String>
    public let name: String?
    public let description: String?
    public let legacyTitle: String?
    public let container: String?
    public let sizeBytes: Int?
    public let subtitles: [HearthReadSubtitleTrack]
    public let bingeGroup: String?

    public var id: String { sourceOptionID }
    public var canPlay: Bool { readiness == .ready && actions.contains("play") }
    public var displayTitle: String {
        for candidate in [name, legacyTitle, description] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        return "Source"
    }

    public init(
        sourceOptionID: String, readiness: SourceListReadiness, actions: Set<String>,
        name: String? = nil, description: String? = nil, legacyTitle: String? = nil,
        container: String? = nil, sizeBytes: Int? = nil,
        subtitles: [HearthReadSubtitleTrack] = [], bingeGroup: String? = nil
    ) {
        self.sourceOptionID = sourceOptionID
        self.readiness = readiness
        self.actions = actions
        self.name = name
        self.description = description
        self.legacyTitle = legacyTitle
        self.container = container
        self.sizeBytes = sizeBytes
        self.subtitles = subtitles
        self.bingeGroup = bingeGroup
    }
}

public struct HearthReadExternalAction: Equatable, Hashable, Sendable {
    public let label: String
    public let action: HearthReadLinkAction

    public init(label: String, action: HearthReadLinkAction) {
        self.label = label
        self.action = action
    }
}

public struct HearthReadBehavior: Equatable, Hashable, Sendable {
    public let defaultVideo: AddonVideoIdentity?
    public let isLive: Bool
    public let hasScheduledVideos: Bool

    public init(defaultVideo: AddonVideoIdentity? = nil, isLive: Bool = false, hasScheduledVideos: Bool = false) {
        self.defaultVideo = defaultVideo
        self.isLive = isLive
        self.hasScheduledVideos = hasScheduledVideos
    }
}

public struct HearthReadVideo: Equatable, Hashable, Sendable, Identifiable {
    public let identity: AddonVideoIdentity
    public let title: String?
    public let overview: String?
    public let season: Int?
    public let episode: Int?
    public let released: String?
    public let runtime: String?
    public let thumbnail: URL?
    public let behavior: HearthReadBehavior
    public let sources: [HearthReadSourceOption]?
    public let externalActions: [HearthReadExternalAction]
    public let contentRef: String?

    public var id: String { identity.storageKey }
    public var isLive: Bool { behavior.isLive }
    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return identity.id
    }

    public init(
        identity: AddonVideoIdentity, title: String? = nil, overview: String? = nil,
        season: Int? = nil, episode: Int? = nil, released: String? = nil,
        runtime: String? = nil, thumbnail: URL? = nil,
        behavior: HearthReadBehavior = .init(),
        sources: [HearthReadSourceOption]? = nil,
        externalActions: [HearthReadExternalAction] = [],
        contentRef: String? = nil
    ) {
        self.identity = identity
        self.title = title
        self.overview = overview
        self.season = season
        self.episode = episode
        self.released = released
        self.runtime = runtime
        self.thumbnail = thumbnail
        self.behavior = behavior
        self.sources = sources
        self.externalActions = externalActions
        self.contentRef = contentRef
    }
}

public struct HearthReadSourceAnswer: Equatable, Sendable {
    public let sources: [HearthReadSourceOption]
    public let externalActions: [HearthReadExternalAction]
    public let contentRef: String?

    public init(
        sources: [HearthReadSourceOption],
        externalActions: [HearthReadExternalAction] = [],
        contentRef: String? = nil
    ) {
        self.sources = sources
        self.externalActions = externalActions
        self.contentRef = contentRef
    }

    public func playableSources(baseURL: URL) -> [(option: HearthReadSourceOption, source: HearthPlaybackSource)] {
        guard let contentRef, !contentRef.isEmpty else { return [] }
        return sources.compactMap { option in
            guard option.canPlay,
                  let source = HearthPlaybackSource(
                      baseURL: baseURL, contentRef: contentRef, sourceOptionID: option.sourceOptionID
                  ) else { return nil }
            return (option, source)
        }
    }
}

public struct HearthReadMetadata: Equatable, Sendable {
    public let identity: AddonContentIdentity
    public let name: String
    public let external: [AddonContentIdentity]
    public let minimumAge: Int?
    public let artwork: HearthReadArtwork
    public let facts: HearthReadFacts
    public let links: [HearthReadLink]
    public let videos: [HearthReadVideo]
    public let behavior: HearthReadBehavior

    public init(
        identity: AddonContentIdentity, name: String,
        external: [AddonContentIdentity] = [], minimumAge: Int? = nil,
        artwork: HearthReadArtwork = .init(), facts: HearthReadFacts = .init(),
        links: [HearthReadLink] = [], videos: [HearthReadVideo] = [],
        behavior: HearthReadBehavior = .init()
    ) {
        self.identity = identity
        self.name = name
        self.external = external
        self.minimumAge = minimumAge
        self.artwork = artwork
        self.facts = facts
        self.links = links
        self.videos = videos
        self.behavior = behavior
    }

    /// Deliberate navigation ordering for live, non-episodic, and episodic addon items.
    ///
    /// - Live channels keep their channel identity rather than rewriting into a scheduled episode.
    /// - Non-episodic items synthesize their single video from `behavior.defaultVideo` or `identity.id`.
    /// - Episodic series retain original addon video IDs verbatim.
    public func orderedVideos(requestedVideoID: String? = nil) -> [HearthReadVideo] {
        if behavior.isLive {
            let liveIdentity = behavior.defaultVideo.flatMap { video in
                video.isValid && video.content == identity ? video : nil
            } ?? AddonVideoIdentity(content: identity, id: identity.id)
            if let existing = videos.first(where: { $0.identity == liveIdentity }) {
                return [existing]
            }
            return [HearthReadVideo(
                identity: liveIdentity, title: name,
                behavior: HearthReadBehavior(isLive: true, hasScheduledVideos: behavior.hasScheduledVideos)
            )]
        }
        if videos.isEmpty {
            let defaultID = behavior.defaultVideo.flatMap { video in
                video.isValid && video.content == identity ? video : nil
            } ?? AddonVideoIdentity(content: identity, id: identity.id)
            return [HearthReadVideo(identity: defaultID, title: name)]
        }
        guard let requestedVideoID,
              let selected = videos.first(where: { $0.identity.id == requestedVideoID }) else {
            return videos
        }
        return [selected] + videos.filter { $0.identity.id != requestedVideoID }
    }

    public var isEpisodic: Bool {
        !behavior.isLive && (videos.count > 1 || videos.contains { $0.season != nil || $0.episode != nil })
    }
}
