import Foundation

/// The deliberately small contract shared with the Top Shelf extension. It contains display-ready URLs rather
/// than library objects: extensions have a much lower memory limit and must not initialize Den's app graph.
struct TopShelfSnapshot: Codable, Equatable, Sendable {
    struct Section: Codable, Equatable, Sendable {
        let title: String
        let items: [Item]
    }

    struct Item: Codable, Equatable, Sendable {
        enum Shape: String, Codable, Sendable { case poster, hdtv }

        let id: String
        let title: String
        let imageURL: URL
        let displayURL: URL
        let shape: Shape
        let progress: Double?
    }

    let version: Int
    let profileID: String
    let sessionID: String
    let sequence: UInt64
    let expiresAt: Date
    let generatedAt: Date
    let interfaceLanguage: String?
    var sections: [Section]
}

/// Used by the extension as well as app integration tests. Legacy snapshots carry no ownership/expiry
/// evidence and intentionally disappear on upgrade until the app publishes a current snapshot.
enum TopShelfSnapshotReader {
    static let fileName = "top-shelf-v1.json"
    static let lifetime: TimeInterval = 24 * 60 * 60

    static func load(from container: URL, now: Date = Date()) -> TopShelfSnapshot? {
        guard let handle = try? FileHandle(forReadingFrom: container.appendingPathComponent(fileName)) else { return nil }
        defer { try? handle.close() }
        let maximumBytes = 1_048_576
        guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes,
              let snapshot = try? JSONDecoder().decode(TopShelfSnapshot.self, from: data),
              snapshot.version == 2, !snapshot.profileID.isEmpty, !snapshot.sessionID.isEmpty, snapshot.sequence > 0,
              snapshot.generatedAt <= now, snapshot.expiresAt > now,
              snapshot.expiresAt.timeIntervalSince(snapshot.generatedAt) <= lifetime else { return nil }
        return snapshot
    }
}
