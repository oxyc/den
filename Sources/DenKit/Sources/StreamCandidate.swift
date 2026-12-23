import Foundation

/// A playable source for a title. Own-library matches
/// (Jellyfin/Plex) come first — instant, rate-limit-free; addon streams (M3) follow.
public struct StreamCandidate: Sendable, Equatable, Identifiable {
    public enum Origin: String, Sendable, Equatable {
        case jellyfin, plex, addon
        public var isLocalLibrary: Bool { self == .jellyfin || self == .plex }
    }

    public let id: String
    public let origin: Origin
    public let url: URL
    public let title: String
    public let container: MediaContainer
    public let videoCodec: VideoCodec?
    /// Optional per-stream HTTP headers (debrid proxyHeaders; V2-03). nil for library.
    public let headers: [String: String]?

    public init(id: String, origin: Origin, url: URL, title: String,
                container: MediaContainer, videoCodec: VideoCodec? = nil,
                headers: [String: String]? = nil) {
        self.id = id
        self.origin = origin
        self.url = url
        self.title = title
        self.container = container
        self.videoCodec = videoCodec
        self.headers = headers
    }

    /// The engine that will play this candidate (V2-01 routing).
    public var engine: EngineKind { PlayerRouter.engine(container: container, codec: videoCodec) }
    public var isLocalLibrary: Bool { origin.isLocalLibrary }
}
