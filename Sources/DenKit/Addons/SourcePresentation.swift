import Foundation
/// Display-only, producer-localized copy from den-spec source-presentation v1.
public struct SourcePresentation: Sendable, Equatable {
    public let name: String?
    public let description: String?
    public let legacyTitle: String?
    public init(name: String? = nil, description: String? = nil, legacyTitle: String? = nil) {
        self.name = name
        self.description = description
        self.legacyTitle = legacyTitle
    }
    /// One VoiceOver label that preserves the producer's independent fields and any intentional newlines.
    public var accessibilityLabel: String {
        [name, description, name == nil && description == nil ? legacyTitle : nil]
            .compactMap { $0 }
            .joined(separator: "\n")
    }
}
public enum SourceListReadiness: String, Sendable, Equatable {
    case ready, preparing, unavailable, unknown
}
public enum SourceAction: String, Sendable, Equatable, Hashable {
    case play, prepare
}
/// How likely and how quickly a source can play, as its producer judges it (`denSource.availability`): `instant`
/// plays now; `strong`, `fair` and `weak` need preparing, from likely-and-quick to slow or uncertain; `unavailable`
/// can't be prepared now. Display and ranking only: readiness and actions still decide what Den may do.
public enum SourceAvailabilityTier: String, Sendable, Equatable, CaseIterable {
    case instant, strong, fair, weak, unavailable

    /// Lit bars of the three-bar signal glyph.
    public var bars: Int {
        switch self {
        case .instant, .strong: 3
        case .fair: 2
        case .weak: 1
        case .unavailable: 0
        }
    }

    /// Which tier an automatic pick prefers among sources that need preparing; lower is preferred.
    var preference: Int {
        switch self {
        case .instant: 0
        case .strong: 1
        case .fair: 2
        case .weak: 3
        case .unavailable: 4
        }
    }
}
/// Neutral controls advertised for one source option. A non-nil value means the response advertised the
/// contract; an absent or malformed per-stream extension is represented as unknown with no actions.
public struct SourceControl: Sendable, Equatable {
    public let sourceOptionID: String?
    /// Opaque title/episode locator echoed only to the configured Hearth playback facade.
    public let contentRef: String?
    public let readiness: SourceListReadiness
    public let actions: Set<SourceAction>
    /// The producer's availability tier; nil when it sent none or one this client doesn't know.
    public let availabilityTier: SourceAvailabilityTier?
    public init(sourceOptionID: String?, contentRef: String? = nil,
                readiness: SourceListReadiness, actions: Set<SourceAction>,
                availabilityTier: SourceAvailabilityTier? = nil) {
        self.sourceOptionID = sourceOptionID
        self.contentRef = contentRef
        self.readiness = readiness
        self.actions = actions
        self.availabilityTier = availabilityTier
    }
    public static let unknown = SourceControl(sourceOptionID: nil, contentRef: nil,
                                              readiness: .unknown, actions: [])
    /// The remote's Select action. Invalid combinations decode to `.unknown`, so this is unambiguous.
    public var primaryAction: SourceAction? {
        if actions.contains(.play) { return .play }
        if actions.contains(.prepare) { return .prepare }
        return nil
    }

    /// A preparation is actionable only when the client can durably own the returned job and preparation handle.
    /// Clients without that jobs surface keep the neutral readiness and opaque locators for display, but must not
    /// start work that they cannot later adopt, cancel, retry, or close.
    public func gatedForPreparationJobs(owned: Bool) -> SourceControl {
        guard !owned, primaryAction == .prepare else { return self }
        return SourceControl(sourceOptionID: sourceOptionID, contentRef: contentRef,
                             readiness: readiness, actions: actions.subtracting([.prepare]),
                             availabilityTier: availabilityTier)
    }
}
extension AddonClient.Wire {
    struct SourcePresentationAdvertisementDTO: Decodable {
        let version: Int
        let minimumClientVersion: Int
        let interfaceLocale: String
    }
    struct DenSourceDTO: Decodable {
        let sourceOptionId: String?
        let contentRef: String?
        let readiness: String?
        let actions: [String]?
        let media: SourceMediaDTO?
        let availability: AvailabilityDTO?
        var validMedia: SourceMediaDTO? { toControl() == .unknown ? nil : media }

        func toControl() -> SourceControl {
            guard let sourceOptionId, !sourceOptionId.isEmpty,
                  let rawActions = actions, Set(rawActions).count == rawActions.count,
                  let readiness = SourceListReadiness(rawValue: readiness ?? "unknown") else { return .unknown }
            let parsed = Set(rawActions.compactMap(SourceAction.init(rawValue:)))
            guard parsed.count == rawActions.count else { return .unknown }
            let allowed: Set<SourceAction> = switch readiness {
            case .ready: [.play]
            case .unavailable: [.prepare]
            case .preparing, .unknown: []
            }
            guard parsed.isSubset(of: allowed) else { return .unknown }
            return SourceControl(sourceOptionID: sourceOptionId, contentRef: contentRef,
                                 readiness: readiness, actions: parsed, availabilityTier: availability?.tier)
        }
    }
    /// The optional `availability` tier, read on its own terms: a value of another type or a word this client
    /// doesn't know is no tier, and never costs the source its readiness, actions or place in the list.
    struct AvailabilityDTO: Decodable {
        let tier: SourceAvailabilityTier?

        init(from decoder: any Decoder) throws {
            tier = (try? decoder.singleValueContainer().decode(String.self))
                .flatMap(SourceAvailabilityTier.init(rawValue:))
        }
    }
    struct SourceMediaDTO: Decodable {
        let container: String?
        let videoCodec: String?
        let audioCodecs: [String]?
        let frameRate: RationalDTO?
        let languages: [String]?
        let sizeBytes: Int?

        struct RationalDTO: Decodable { let numerator: Int; let denominator: Int }

        func merging(into existing: StreamMetadata?) -> StreamMetadata {
            var metadata = existing ?? StreamMetadata()
            if metadata.container == nil, let container, !container.isEmpty { metadata.container = container }
            if metadata.videoCodec == nil, let videoCodec {
                metadata.videoCodec = StreamMetadata.videoCodec(fromTag: videoCodec)
            }
            if metadata.audioCodec == nil, let codec = audioCodecs?.first, !codec.isEmpty {
                metadata.audioCodec = codec
            }
            if metadata.frameRate == nil, let frameRate, frameRate.numerator > 0, frameRate.denominator > 0 {
                let value = Double(frameRate.numerator) / Double(frameRate.denominator)
                if value.isFinite, value <= 240 { metadata.frameRate = value }
            }
            if metadata.audioLanguages.isEmpty, let languages {
                metadata.audioLanguages = languages.filter { !$0.isEmpty }.map(LanguageCatalog.canonical)
            }
            if metadata.sizeBytes == nil, let sizeBytes, sizeBytes >= 0 { metadata.sizeBytes = sizeBytes }
            return metadata
        }
    }
}

extension AddonClient.Wire.StreamResponse {
    func sourcePresentationMode(requestedLocale: String?) throws -> Bool {
        guard let advertised = denSourcePresentation else { return false }
        guard requestedLocale == advertised.interfaceLocale,
              advertised.version == 1, (0...1).contains(advertised.minimumClientVersion) else {
            throw AddonError.http(426)
        }
        return true
    }
}
