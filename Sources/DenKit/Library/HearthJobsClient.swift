import Foundation

/// Provider-neutral durable download intent served by Hearth.
///
/// Every identifier supplied by Hearth is equality-only. This client never decodes a target reference or uses it
/// as content identity; display and navigation come exclusively from the descriptor shipped beside job records.
public actor HearthJobsClient {
    public static let nativeGeneration = 1

    public enum Failure: Error, Equatable, Sendable {
        /// Hearth is still in the legacy phase and has not offered the jobs API.
        case legacy
        case updateRequired(minimum: Int?)
        case cutoverInProgress
        case unavailable
        case refused(String)
        case invalidResponse
    }

    public struct ContentIdentity: Codable, Hashable, Sendable {
        public let namespace: String
        public let type: String
        public let id: String

        public init(namespace: String, type: String, id: String) {
            self.namespace = namespace
            self.type = type
            self.id = id
        }

        public init(_ identifier: MediaIdentifier) {
            namespace = "tmdb"
            type = identifier.mediaType == .movie ? "movie" : "tv"
            id = String(identifier.id.rawValue)
        }

        public var mediaIdentifier: MediaIdentifier? {
            guard namespace == "tmdb", let raw = Int(id), raw > 0 else { return nil }
            let mediaType: MediaType? = switch type {
            case "movie": .movie
            case "tv": .tv
            default: nil
            }
            return mediaType.map { MediaIdentifier(raw, $0) }
        }
    }

    public struct VideoIdentity: Codable, Hashable, Sendable {
        public let content: ContentIdentity
        public let id: String

        public init(content: ContentIdentity, id: String) {
            self.content = content
            self.id = id
        }
    }

    public struct Target: Codable, Hashable, Sendable {
        public let kind: String
        public let ref: String
    }

    public struct TargetRequest: Codable, Hashable, Sendable {
        public let kind: String
        public let content: ContentIdentity
        public let video: VideoIdentity?
        public let group: VideoIdentity?

        public static func film(_ identifier: MediaIdentifier) -> Self {
            let content = ContentIdentity(identifier)
            return Self(kind: "film", content: content,
                        video: VideoIdentity(content: content, id: "movie"), group: nil)
        }

        public static func episode(_ identifier: MediaIdentifier, season: Int, episode: Int) -> Self {
            let content = ContentIdentity(identifier)
            return Self(kind: "episode", content: content,
                        video: VideoIdentity(content: content, id: "episode:\(season):\(episode)"), group: nil)
        }

        public static func season(_ identifier: MediaIdentifier, season: Int) -> Self {
            let content = ContentIdentity(identifier)
            return Self(kind: "season", content: content, video: nil,
                        group: VideoIdentity(content: content, id: "season:\(season)"))
        }

        private enum CodingKeys: String, CodingKey { case kind, content, video, group }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            kind = try values.decode(String.self, forKey: .kind)
            content = try values.decode(ContentIdentity.self, forKey: .content)
            video = try values.decodeIfPresent(VideoIdentity.self, forKey: .video)
            group = try values.decodeIfPresent(VideoIdentity.self, forKey: .group)
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(kind, forKey: .kind)
            try values.encode(content, forKey: .content)
            try values.encodeIfPresent(video, forKey: .video)
            try values.encodeIfPresent(group, forKey: .group)
        }

        private init(kind: String, content: ContentIdentity, video: VideoIdentity?, group: VideoIdentity?) {
            self.kind = kind
            self.content = content
            self.video = video
            self.group = group
        }
    }

    public struct Descriptor: Codable, Equatable, Sendable {
        public let target: Target
        public let content: ContentIdentity
        public let video: VideoIdentity?
        public let group: VideoIdentity?
        public let name: String
        public let videoTitle: String?
        public let season: Int?
        public let episode: Int?
        public let artwork: [String: String]?
        public let displayLocale: String
    }

    public struct Advertisement: Codable, Equatable, Sendable {
        public let version: Int
        public let targetResolution: Int
        public let minimumClientGeneration: Int
        public let cutoverId: String?
        public let phase: String
    }

    public struct RequestRecord: Codable, Equatable, Sendable {
        public let requestId: String
        public let kind: String
        public let target: Target
        public let status: String
        public let requestedAt: Int64
    }

    public struct ReferenceRecord: Codable, Equatable, Sendable {
        public let referenceId: String
        public let requestId: String
        public let jobId: String
        public let status: String
    }

    public struct Progress: Codable, Equatable, Sendable {
        public let completedBytes: Int64
        public let totalBytes: Int64?
    }

    public struct JobRecord: Codable, Equatable, Sendable {
        public let jobId: String
        public let target: Target
        public let state: String
        public let attempt: Int
        public let progress: Progress?
        public let actions: [String]
        public let createdAt: Int64
        public let updatedAt: Int64
    }

    public struct Records: Codable, Equatable, Sendable {
        public let requests: [RequestRecord]
        public let references: [ReferenceRecord]
        public let jobs: [JobRecord]
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let denJobs: Advertisement
        public let records: Records
        public let targets: [Descriptor]

        public var downloads: [Download] {
            let requests = Dictionary(records.requests.map { ($0.requestId, $0) }, uniquingKeysWith: { first, _ in first })
            let jobs = Dictionary(records.jobs.map { ($0.jobId, $0) }, uniquingKeysWith: { first, _ in first })
            let targets = Dictionary(targets.map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
            return records.references.compactMap { reference in
                guard let request = requests[reference.requestId], let job = jobs[reference.jobId],
                      let descriptor = targets[job.target] else { return nil }
                return Download(reference: reference, request: request, job: job, descriptor: descriptor,
                                requestDescriptor: targets[request.target])
            }.sorted {
                if $0.requestedAt != $1.requestedAt { return $0.requestedAt > $1.requestedAt }
                return $0.referenceId < $1.referenceId
            }
        }
    }

    public struct Download: Identifiable, Equatable, Sendable {
        public enum State: String, Equatable, Sendable {
            case queued, wanted, active, failed, completed, cancelled
        }

        public let referenceId: String
        public let requestId: String
        public let jobId: String
        public let requestKind: String
        public let content: ContentIdentity
        public let video: VideoIdentity?
        public let group: VideoIdentity?
        public let name: String
        public let videoTitle: String?
        public let season: Int?
        public let episode: Int?
        public let artwork: [String: String]
        public let requestedAt: Date
        public let state: State
        public let progress: Double?
        public let completedBytes: Int64?
        public let totalBytes: Int64?
        public let actions: [String]

        public var id: String { referenceId }
        public var mediaIdentifier: MediaIdentifier? { content.mediaIdentifier }
        public var canCancel: Bool { actions.contains("cancel") && state != .cancelled }
        public var canRetry: Bool { actions.contains("retry") && state == .failed }

        fileprivate init(reference: ReferenceRecord, request: RequestRecord, job: JobRecord,
                         descriptor: Descriptor, requestDescriptor: Descriptor?) {
            referenceId = reference.referenceId
            requestId = request.requestId
            jobId = job.jobId
            requestKind = request.kind
            content = descriptor.content
            video = descriptor.video
            group = requestDescriptor?.group
            name = descriptor.name
            videoTitle = descriptor.videoTitle
            season = descriptor.season
            episode = descriptor.episode
            artwork = descriptor.artwork ?? [:]
            requestedAt = Date(timeIntervalSince1970: Double(request.requestedAt) / 1_000)
            if reference.status == "cancelled" {
                state = .cancelled
            } else if reference.status == "completed" {
                state = .completed
            } else {
                state = State(rawValue: job.state) ?? .failed
            }
            completedBytes = job.progress?.completedBytes
            totalBytes = job.progress?.totalBytes
            if let completed = job.progress?.completedBytes, let total = job.progress?.totalBytes, total > 0 {
                progress = min(1, max(0, Double(completed) / Double(total)))
            } else {
                progress = nil
            }
            actions = reference.status == "active" ? job.actions : []
        }
    }

    public struct Resolution: Codable, Equatable, Sendable {
        public let target: Target
        public let descriptor: Descriptor
    }

    public struct CommandReceipt: Codable, Equatable, Sendable {
        public let commandId: String
        public let requestId: String?
        public let referenceIds: [String]?
        public let jobIds: [String]?
        public let jobId: String?
        public let attempt: Int?
        public let cancelledReferenceIds: [String]?
        public let cancelledJobIds: [String]?
        public let error: String?
    }

    let http: any HTTPClient
    var selectedBase: URL?
    var advertisement: Advertisement?

    public init(http: any HTTPClient) { self.http = http }
}
