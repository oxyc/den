import Foundation
import Observation

/// Remembers stream URLs that turned out dead, so resolution drops them instead of offering a link
/// that won't play. Keyed on an opaque Hearth `sourceOptionID` or release filename when present, since
/// play URLs can rotate between resolves. Records carry a timestamp (14-day TTL)
/// and are capped, so the set can't grow unbounded. Local to each device, in its UserDefaults.
@MainActor
@Observable
public final class DeadStreamStore {
    /// The device's store. One instance per process: each keeps the records in memory, so two over the same
    /// defaults would each miss the other's marks.
    public static let standard = DeadStreamStore()

    private let defaults: UserDefaults
    private static let key = "den.deadStreams"
    private let ttl: TimeInterval = 14 * 86_400
    private let cap = 500
    private var records: [String: Double]   // identity → epoch seconds
    /// The stream add-ons in use when last told (`streamAddonsInUse`). In memory only: an install URL can carry a
    /// credential, and a relaunch starts from what is installed then.
    @ObservationIgnored private var streamAddons: Set<String>?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        records = (defaults.dictionary(forKey: Self.key) ?? [:]).compactMapValues { $0 as? Double }
    }

    public func markDead(_ url: URL, content: String, filename: String? = nil,
                         sourceOptionID: String? = nil, now: Date = Date()) {
        markDead(
            identity: Self.identity(url, filename: filename, sourceOptionID: sourceOptionID),
            content: content, now: now
        )
    }

    /// Mark a release dead by its identity (`identity(_:filename:sourceOptionID:)`), for a caller that kept
    /// the identity rather than the URL and file name it came from.
    public func markDead(identity: String, content: String, now: Date = Date()) {
        records["\(content)|\(identity)"] = now.timeIntervalSince1970
        if records.count > cap {   // evict oldest
            for (key, _) in records.sorted(by: { $0.value < $1.value }).prefix(records.count - cap) {
                records[key] = nil
            }
        }
        defaults.set(records, forKey: Self.key)
    }

    public func isDead(_ url: URL, content: String, filename: String? = nil,
                       sourceOptionID: String? = nil, now: Date = Date()) -> Bool {
        let key = Self.deadKey(content, url, filename: filename, sourceOptionID: sourceOptionID)
        guard let stamp = records[key] else { return false }
        return now.timeIntervalSince1970 - stamp <= ttl
    }

    /// The dead-record key: the stream's identity **scoped to the content** it's a stream OF.
    /// Scoping means a dead stream only affects its own title/episode.
    public nonisolated static func deadKey(_ content: String, _ url: URL, filename: String? = nil,
                                           sourceOptionID: String? = nil) -> String {
        "\(content)|\(identity(url, filename: filename, sourceOptionID: sourceOptionID))"
    }

    /// The dead-record key for a resolved stream, using its opaque source option id when present,
    /// else the release filename or URL.
    public nonisolated static func deadKey(_ content: String, _ ranked: RankedStream) -> String {
        "\(content)|\(identity(ranked))"
    }

    /// A stable per-content key (title, or series+season+episode) for scoping dead-stream marks.
    public nonisolated static func contentKey(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil)
        -> String {
        "\(id.mediaType.rawValue):\(id.id.rawValue):\(season ?? -1):\(episode ?? -1)"
    }

    /// Forget every dead-stream record — the marks are addon-specific, so a stream-addon swap makes
    /// them meaningless (and a stale mark would hide a fresh, working URL from the new addon).
    public func clearAll() {
        records.removeAll()
        defaults.removeObject(forKey: Self.key)
    }

    /// The stream add-ons this device plays through now, by any stable id. A set that differs from the one last
    /// told clears every mark (`clearAll`); the first set told is only remembered, since nothing says what the
    /// marks before it came from. Returns whether it cleared. Both apps call it wherever their add-ons change.
    @discardableResult
    public func streamAddonsInUse(_ ids: some Sequence<String>) -> Bool {
        let current = Set(ids)
        defer { streamAddons = current }
        guard let previous = streamAddons, previous != current else { return false }
        clearAll()
        return true
    }

    /// Non-expired identities, for filtering off the main actor.
    public func liveIdentities(now: Date = Date()) -> Set<String> {
        let cutoff = now.timeIntervalSince1970 - ttl
        return Set(records.filter { $0.value >= cutoff }.keys)
    }

    /// Neutral stream identity: opaque Hearth `sourceOptionID` when present, else trimmed release filename,
    /// else the URL string.
    public nonisolated static func identity(_ url: URL, filename: String? = nil,
                                            sourceOptionID: String? = nil) -> String {
        if let optionID = sourceOptionID?.trimmingCharacters(in: .whitespacesAndNewlines), !optionID.isEmpty {
            return "opt:\(optionID)"
        }
        if let name = filename?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "file:\(name.lowercased())"
        }
        return url.absoluteString
    }

    /// Identity for a resolved stream: opaque Hearth `sourceOptionID` when present, else filename/URL.
    public nonisolated static func identity(_ ranked: RankedStream) -> String {
        identity(
            ranked.stream.url,
            filename: ranked.stream.behaviorHints.filename,
            sourceOptionID: ranked.hearthPlaybackSource?.sourceOptionID
                ?? ranked.stream.sourceControl?.sourceOptionID
        )
    }

    /// Reorder resolved streams so a remembered one (by identity) is tried first — so resume
    /// returns to the source you last watched instead of the top-ranked one (#1).
    public nonisolated static func prioritizing(_ streams: [RankedStream], streamID: String?) -> [RankedStream] {
        guard let streamID, let index = streams.firstIndex(where: { identity($0) == streamID }) else { return streams }
        var reordered = streams
        reordered.insert(reordered.remove(at: index), at: 0)
        return reordered
    }

    /// The resolved list as every play path offers it: releases this device saw decode in software or never
    /// play sink to the end (a demotion, never a filter: with nothing else, they still play), and releases marked
    /// dead for `content` are dropped. `dead` is `liveIdentities()`, read on the main actor.
    public nonisolated static func applyingMemories(_ ordered: [RankedStream], content: String,
                                                    dead: Set<String>,
                                                    defaults: UserDefaults = .standard) -> [RankedStream] {
        let known = SoftwareDecodeStore.identities(defaults).union(StalledSourceStore.identities(defaults: defaults))
        let sunk = ordered.filter { !known.contains(identity($0).lowercased()) }
            + ordered.filter { known.contains(identity($0).lowercased()) }
        guard !dead.isEmpty else { return sunk }
        return sunk.filter { !dead.contains(deadKey(content, $0)) }
    }
}
