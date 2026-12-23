import DenKit
import Foundation

extension DownloadQueue {
    // MARK: - Reading

    /// Home's shelf: Hearth's durable download list as returned by the server.
    var pending: [Entry] { entries }

    /// Whether the shelf has work currently in flight.
    var isDownloadingAnything: Bool {
        entries.contains { status($0.id).state.isInFlight }
    }

    /// Everything queued for one title, in season/episode order. Drives the detail page's summary.
    func entries(for id: MediaIdentifier) -> [Entry] {
        entries.filter { $0.mediaType == id.mediaType.rawValue && $0.mediaID == id.id.rawValue }
            .sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
    }

    /// Whether a download is currently in flight for this title or episode.
    func isDownloading(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil) -> Bool {
        entries.contains {
            $0.mediaType == id.mediaType.rawValue && $0.mediaID == id.id.rawValue
                && $0.season == season && $0.episode == episode
                && status($0.id).state.isInFlight
        }
    }

    func status(_ id: String) -> Status { statuses[id] ?? Status() }

    /// One landed download is named; several are counted.
    static func landedNotice(_ landed: [Entry]) -> String? {
        guard let first = landed.first else { return nil }
        guard landed.count == 1 else { return "\(landed.count) downloads are ready to play." }
        let name = [first.title, first.coordinate].compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return name.isEmpty ? "Your download is ready to play." : "\(name) is ready to play."
    }

    static let startedNotice = "Downloading in the background — you can leave, it keeps going."

    static func isTrouble(_ status: Status) -> Bool {
        switch status.state {
        case .failed, .notStarted, .unreachable: true
        case .starting, .fetching, .noWorkingRelease, .cancelled, .ready: false
        }
    }

    static func headline(_ status: Status) -> String {
        status.shelfLabel
    }

    static func facts(_ entry: Entry, status: Status, now _: Date = Date()) -> [String] {
        var lines: [String] = []
        if let completed = status.completedBytes, let total = status.totalBytes, total > 0 {
            let done = ByteCountFormatter.string(fromByteCount: completed, countStyle: .file)
            let full = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            lines.append("\(done) of \(full)")
        } else if let size = entry.sizeBytes, size > 0 {
            lines.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        return lines
    }

    /// A durable download item projected from Hearth's jobs read model.
    struct Entry: Identifiable, Equatable, Sendable {
        var id: String
        var mediaType: String
        var mediaID: Int
        var season: Int?
        var episode: Int?
        var title: String
        var sizeBytes: Int?
        var queuedAt: Date
        var wanted: Bool = false
        /// Equality-only durable graph coordinates. Never parsed for content or provider meaning.
        var jobRequestID: String?
        var jobReferenceID: String?
        var jobID: String?
        var jobActions: [String]?
        var jobRequestKind: String?
        var jobArtworkURL: URL?

        var isWanted: Bool { wanted }

        var identifier: MediaIdentifier? {
            guard mediaID > 0 else { return nil }
            return MediaType(rawValue: mediaType).map { MediaIdentifier(mediaID, $0) }
        }

        /// "S2E4", or nil for a movie.
        var coordinate: String? {
            guard let season, let episode else { return nil }
            return "S\(season)E\(episode)"
        }
    }

    /// Observed status of a durable download item.
    struct Status: Equatable, Sendable {
        var state: State = .starting
        var progress: Double?
        var completedBytes: Int64?
        var totalBytes: Int64?
        var checkedAt: Date?

        var shelfLabel: String { state.shelfLabel }
    }

    enum State: Equatable, Sendable {
        case starting
        case fetching
        case notStarted
        case unreachable
        case noWorkingRelease
        case failed
        case cancelled
        case ready

        var isInFlight: Bool { self == .starting || self == .fetching }

        /// Notice shown when starting a durable download did not succeed.
        var durableStartNotice: String? {
            switch self {
            case .ready: return "That one's already there — it plays instantly."
            case .unreachable: return "Downloads couldn’t be reached. Try again."
            case .notStarted: return "Download couldn’t be started."
            case .starting, .fetching, .noWorkingRelease, .failed, .cancelled: return nil
            }
        }

        var shelfLabel: String {
            switch self {
            case .starting: return "Queued"
            case .fetching: return "Downloading"
            case .notStarted: return "Not started"
            case .unreachable: return "Unavailable"
            case .noWorkingRelease: return "Waiting for a source"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            case .ready: return "Ready to play"
            }
        }
    }
}
