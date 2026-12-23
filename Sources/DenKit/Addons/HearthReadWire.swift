import Foundation

struct ReadOperationEnvelope<Payload: Encodable>: Encodable {
    let projectionContext: HearthReadProjectionContext
    let request: Payload
}

struct EmptyReadObject: Encodable {}
struct ReadLocatorWire: Encodable { let addon, type, id: String }
struct ReadCapabilitiesWire: Decodable {
    let v, readResources, minimumClientVersion, minimumLibraryWire: Int
}
struct ReadUpgradeWire: Decodable {
    let minimumClientVersion, minimumLibraryWire: Int?
}
struct ReadErrorWire: Decodable { let error: String? }

struct ReadArgumentWire: Codable {
    let value: HearthReadArgumentValue

    init(_ value: HearthReadArgumentValue) { self.value = value }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            value = .single(single)
        } else {
            value = .multiple(try container.decode([String].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .single(let single): try container.encode(single)
        case .multiple(let list): try container.encode(list)
        }
    }
}

struct ReadCatalogRequestWire: Encodable {
    let authority, catalogId, type: String
    let arguments: [String: ReadArgumentWire]
}

struct ReadMetadataRequestWire: Encodable {
    let authority: String
    let content: AddonContentIdentity
    let locator: ReadLocatorWire
    let arguments: [String: ReadArgumentWire]
}

struct ReadVideoResourceRequestWire: Encodable {
    let authority: String
    let content: AddonContentIdentity
    let video: AddonVideoIdentity
    let locator: ReadLocatorWire
    let arguments: [String: ReadArgumentWire]
}

struct ReadAddonsResponseWire: Decodable { let addons: [ReadAddonWire] }
struct ReadCatalogResponseWire: Decodable { let items: [ReadCatalogItemWire] }

struct ReadAddonWire: Decodable {
    struct Extra: Decodable {
        let name: String
        let required: Bool?
        let choices: [String]?
        let maximumSelections: Int?
    }
    struct Catalog: Decodable {
        let type, id, name: String
        let extras: [Extra]?
    }
    struct Resource: Decodable {
        let name: String
        let types: [String]?
        let idPrefixes: [String]?
        let support: String
    }

    let authority, manifestId, manifestVersion, name: String
    let description: String?
    let catalogs: [Catalog]?
    let resources: [Resource]?

    func value() -> HearthReadAddon? {
        guard AddonContentIdentity.isValidAddonAuthority(authority) else { return nil }
        let parsedCatalogs = (catalogs ?? []).map { catalog in
            HearthReadCatalog(
                type: catalog.type, catalogID: catalog.id, name: catalog.name,
                extras: (catalog.extras ?? []).map {
                    HearthReadExtra(
                        name: $0.name, required: $0.required ?? false,
                        choices: $0.choices, maximumSelections: $0.maximumSelections
                    )
                }
            )
        }
        let parsedResources = (resources ?? []).compactMap { resource -> HearthReadResource? in
            guard let support = HearthReadResourceSupport(rawValue: resource.support) else { return nil }
            return HearthReadResource(
                name: resource.name, types: resource.types ?? [],
                idPrefixes: resource.idPrefixes ?? [], support: support
            )
        }
        return HearthReadAddon(
            authority: authority, manifestID: manifestId, manifestVersion: manifestVersion,
            name: name, description: description, catalogs: parsedCatalogs, resources: parsedResources
        )
    }
}

struct ReadArtworkWire: Decodable {
    let poster, background, logo, thumbnail: String?

    func value(relativeTo baseURL: URL) -> HearthReadArtwork {
        HearthReadArtwork(
            poster: safeReadURL(poster, relativeTo: baseURL),
            background: safeReadURL(background, relativeTo: baseURL),
            logo: safeReadURL(logo, relativeTo: baseURL),
            thumbnail: safeReadURL(thumbnail, relativeTo: baseURL)
        )
    }
}

struct ReadFactsWire: Decodable {
    let description, releaseInfo, runtime, country, language, rating: String?
    let genres: [String]?

    private enum CodingKeys: String, CodingKey {
        case description, releaseInfo, runtime, country, language, rating, genres
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        description = try? container.decodeIfPresent(String.self, forKey: .description)
        releaseInfo = Self.decodeText(container, key: .releaseInfo)
        runtime = Self.decodeText(container, key: .runtime)
        country = Self.decodeText(container, key: .country)
        language = Self.decodeText(container, key: .language)
        rating = Self.decodeText(container, key: .rating)
        genres = try? container.decodeIfPresent([String].self, forKey: .genres)
    }

    private static func decodeText(_ container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) -> String? {
        if let string = try? container.decodeIfPresent(String.self, forKey: key) { return string }
        if let integer = try? container.decodeIfPresent(Int.self, forKey: key) { return String(integer) }
        if let number = try? container.decodeIfPresent(Double.self, forKey: key) { return String(number) }
        return nil
    }

    var value: HearthReadFacts {
        HearthReadFacts(
            description: description, releaseInfo: releaseInfo, runtime: runtime,
            country: country, language: language, genres: genres ?? [], rating: rating
        )
    }
}

struct ReadCatalogItemWire: Decodable {
    let identity: AddonContentIdentity
    let name: String
    let external: [AddonContentIdentity]?
    let minimumAge: Int?
    let artwork: ReadArtworkWire?
    let facts: ReadFactsWire?

    func value(relativeTo baseURL: URL) -> HearthReadCatalogItem? {
        guard identity.isValid else { return nil }
        return HearthReadCatalogItem(
            identity: identity, name: name,
            external: (external ?? []).filter(\.isValid),
            minimumAge: minimumAge,
            artwork: artwork?.value(relativeTo: baseURL) ?? .init(),
            facts: facts?.value ?? .init()
        )
    }
}

struct ReadLinkActionWire: Decodable {
    let kind: String
    let url: String?
    let authority, type, catalogId: String?
    let arguments: [String: ReadArgumentWire]?
    let identity: AddonContentIdentity?
    let video: AddonVideoIdentity?

    func value() -> HearthReadLinkAction? {
        switch kind {
        case "external":
            guard let url = url.flatMap(URL.init(string:)), url.scheme == "https" else { return nil }
            return .external(url)
        case "catalog":
            guard let authority, AddonContentIdentity.isValidAddonAuthority(authority),
                  let type, let catalogId else { return nil }
            return .catalog(
                authority: authority, type: type, catalogID: catalogId,
                arguments: (arguments ?? [:]).mapValues(\.value)
            )
        case "content":
            guard let identity, identity.isAddonOwned else { return nil }
            if let video, !(video.isValid && video.content == identity) { return nil }
            return .content(identity: identity, video: video)
        default:
            return nil
        }
    }
}

struct ReadLinkWire: Decodable {
    let label: String
    let category: String?
    let action: ReadLinkActionWire

    func value() -> HearthReadLink? {
        guard let parsed = action.value() else { return nil }
        return HearthReadLink(label: label, category: category, action: parsed)
    }
}

struct ReadExternalActionWire: Decodable {
    let label, kind: String
    let url: String?
    let identity: AddonContentIdentity?
    let video: AddonVideoIdentity?

    func value() -> HearthReadExternalAction? {
        let action = ReadLinkActionWire(
            kind: kind, url: url, authority: nil, type: nil, catalogId: nil,
            arguments: nil, identity: identity, video: video
        ).value()
        guard let action else { return nil }
        return HearthReadExternalAction(label: label, action: action)
    }
}

struct ReadSubtitleTrackWire: Decodable {
    struct Delivery: Decodable { let url: String? }
    let id, language: String
    let label: String?
    let delivery: Delivery?

    func value(relativeTo baseURL: URL) -> HearthReadSubtitleTrack? {
        guard !id.isEmpty, !language.isEmpty else { return nil }
        return HearthReadSubtitleTrack(
            id: id, language: language, label: label,
            deliveryURL: safeReadURL(delivery?.url, relativeTo: baseURL)
        )
    }
}

struct ReadSourceOptionWire: Decodable {
    struct Media: Decodable { let container: String?; let sizeBytes: Int? }
    let sourceOptionId, readiness: String
    let actions: [String]?
    let name, description, legacyTitle, bingeGroup: String?
    let media: Media?
    let subtitles: [ReadSubtitleTrackWire]?

    func value(relativeTo baseURL: URL) -> HearthReadSourceOption? {
        guard !sourceOptionId.isEmpty,
              let parsedReadiness = SourceListReadiness(rawValue: readiness) else { return nil }
        return HearthReadSourceOption(
            sourceOptionID: sourceOptionId,
            readiness: parsedReadiness,
            actions: Set(actions ?? []),
            name: name, description: description, legacyTitle: legacyTitle,
            container: media?.container, sizeBytes: media?.sizeBytes,
            subtitles: (subtitles ?? []).compactMap { $0.value(relativeTo: baseURL) },
            bingeGroup: bingeGroup
        )
    }
}

struct ReadBehaviorWire: Decodable {
    let defaultVideo: AddonVideoIdentity?
    let defaultVideoId: String?
    let isLive, hasScheduledVideos: Bool?

    func value(for content: AddonContentIdentity) -> HearthReadBehavior {
        let resolvedDefault: AddonVideoIdentity?
        if let defaultVideo, defaultVideo.isValid {
            resolvedDefault = defaultVideo
        } else if let defaultVideoId, !defaultVideoId.isEmpty {
            let candidate = AddonVideoIdentity(content: content, id: defaultVideoId)
            resolvedDefault = candidate.isValid ? candidate : nil
        } else {
            resolvedDefault = nil
        }
        return HearthReadBehavior(
            defaultVideo: resolvedDefault,
            isLive: isLive ?? false,
            hasScheduledVideos: hasScheduledVideos ?? false
        )
    }
}

struct ReadVideoWire: Decodable {
    let identity: AddonVideoIdentity
    let title, overview, released, runtime, thumbnail, contentRef: String?
    let season, episode: Int?
    let behavior: ReadBehaviorWire?
    let sources: [ReadSourceOptionWire]?
    let externalActions: [ReadExternalActionWire]?

    func value(relativeTo baseURL: URL) -> HearthReadVideo? {
        guard identity.isValid else { return nil }
        return HearthReadVideo(
            identity: identity, title: title, overview: overview,
            season: season, episode: episode, released: released, runtime: runtime,
            thumbnail: safeReadURL(thumbnail, relativeTo: baseURL),
            behavior: behavior?.value(for: identity.content) ?? .init(),
            sources: sources?.compactMap { $0.value(relativeTo: baseURL) },
            externalActions: (externalActions ?? []).compactMap { $0.value() },
            contentRef: contentRef
        )
    }
}

struct ReadMetadataWire: Decodable {
    let identity: AddonContentIdentity
    let name: String
    let external: [AddonContentIdentity]?
    let minimumAge: Int?
    let artwork: ReadArtworkWire?
    let facts: ReadFactsWire?
    let links: [ReadLinkWire]?
    let videos: [ReadVideoWire]?
    let behavior: ReadBehaviorWire?

    func value(relativeTo baseURL: URL) -> HearthReadMetadata? {
        guard identity.isValid else { return nil }
        return HearthReadMetadata(
            identity: identity, name: name,
            external: (external ?? []).filter(\.isValid),
            minimumAge: minimumAge,
            artwork: artwork?.value(relativeTo: baseURL) ?? .init(),
            facts: facts?.value ?? .init(),
            links: (links ?? []).compactMap { $0.value() },
            videos: (videos ?? []).compactMap { $0.value(relativeTo: baseURL) },
            behavior: behavior?.value(for: identity) ?? .init()
        )
    }
}

struct ReadSourceAnswerWire: Decodable {
    let sources: [ReadSourceOptionWire]?
    let externalActions: [ReadExternalActionWire]?
    let contentRef: String?

    func value(relativeTo baseURL: URL) -> HearthReadSourceAnswer {
        HearthReadSourceAnswer(
            sources: (sources ?? []).compactMap { $0.value(relativeTo: baseURL) },
            externalActions: (externalActions ?? []).compactMap { $0.value() },
            contentRef: contentRef
        )
    }
}

struct ReadSubtitleAnswerWire: Decodable {
    let tracks: [ReadSubtitleTrackWire]
}

func safeReadURL(_ raw: String?, relativeTo baseURL: URL) -> URL? {
    guard let raw, !raw.isEmpty,
          let resolved = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
          AddonClient.acceptsAddonURL(resolved) else { return nil }
    return resolved
}
