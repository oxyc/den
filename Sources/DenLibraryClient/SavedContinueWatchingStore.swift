import DenKit
import Foundation

/// Continue Watching as Home last drew it, kept per viewer so a launch never paints the movie-only library row
/// and then inserts series after the episode store opens. The fresh projection replaces this snapshot as one row.
public struct SavedContinueWatching: Sendable, Equatable {
    public let records: [LibraryRecord]
    public let subtitles: [MediaIdentifier: String]

    public init(records: [LibraryRecord], subtitles: [MediaIdentifier: String]) {
        self.records = records
        self.subtitles = subtitles
    }
}

public actor SavedContinueWatchingStore {
    private struct Snapshot: Codable {
        let version: Int
        let profile: String
        let policy: String
        let items: [Item]
    }

    private struct Item: Codable {
        let record: LibraryRecord
        let subtitle: String?
    }

    // v3 replaces action labels ("Continue Watching", "Play Next") with Web's poster caption ("S2 · E3").
    public static let version = 3

    private let profile: String
    private let policy: String
    private let currentPolicy: @Sendable () -> String
    private let writeLease: SavedPresentationWriteAuthority.Lease?
    private let file: URL
    private var stored: Data?

    public init(profile: String, policy: String, currentPolicy: @escaping @Sendable () -> String,
                directory: URL = SavedShelfStore.directory,
                writeLease: SavedPresentationWriteAuthority.Lease? = nil) {
        self.profile = profile
        self.policy = policy
        self.currentPolicy = currentPolicy
        self.writeLease = writeLease
        file = directory.appendingPathComponent(
            "v\(Self.version)-mobile-continue-\(profile.utf8.hexString).json"
        )
    }

    public func load() -> SavedContinueWatching? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            DenLog.shared.warning(.app, "home: saved mobile Continue Watching unreadable: \(DenLog.errorClass(error))")
            return nil
        }
        stored = data
        guard snapshot.version == Self.version, snapshot.profile == profile,
              snapshot.policy == policy else { return nil }
        let records = snapshot.items.map(\.record)
        let subtitles = Dictionary(uniqueKeysWithValues: snapshot.items.compactMap { item in
            item.subtitle.map { (item.record.id, $0) }
        })
        return SavedContinueWatching(records: records, subtitles: subtitles)
    }

    /// Keep the row that actually landed on Home. Empty replaces an old row, but creates no file on a new profile.
    public func save(_ value: SavedContinueWatching) {
        guard currentPolicy() == policy else { return }
        let snapshot = Snapshot(
            version: Self.version, profile: profile, policy: policy,
            items: value.records.prefix(SavedShelfStore.itemsPerRow).map {
                Item(record: $0, subtitle: value.subtitles[$0.id])
            }
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(snapshot)
            if stored == nil { stored = try? Data(contentsOf: file) }
            guard data != stored, !(value.records.isEmpty && stored == nil) else { return }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if let writeLease {
                // Not named after the file: a household profile's name is already ~208 characters, and the file's
                // name plus a UUID passed the 255-byte limit, so the row was never saved on a paired phone.
                let staging = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: staging) }
                try data.write(to: staging)
                guard try writeLease.install(stagedFile: staging, at: file) else { return }
            } else {
                try data.write(to: file, options: .atomic)
            }
            stored = data
        } catch {
            DenLog.shared.warning(.app, "home: mobile Continue Watching not saved: \(DenLog.errorClass(error))")
        }
    }
}
