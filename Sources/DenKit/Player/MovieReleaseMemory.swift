import Foundation

/// The release each movie was last played from, so Play and Play on TV resume on it. Episodes keep theirs
/// in the episode store; movies had nowhere, so a resumed film re-picked the top-ranked release and the
/// saved position meant nothing in a different cut or encode. Local to each device, like the dead-release marks,
/// and keyed by release identity (`DeadStreamStore.identity`) because a play URL changes on every resolve.
public struct MovieReleaseMemory: Sendable {
    public static let standard = MovieReleaseMemory(defaults: .standard)
    /// Oldest entries drop off past this, so the list can't grow without bound.
    public static let capacity = 200
    private static let key = "den.movieChosenStream"

    /// UserDefaults is thread-safe; it just isn't marked Sendable (the same exemption `LibraryBackup` takes).
    nonisolated(unsafe) let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The release identity last played for `id`, or nil.
    public func chosenStream(for id: MediaIdentifier) -> String? {
        entries().last { $0.first == Self.entryKey(id) }?.last
    }

    /// `resolved`'s play URLs, the release `id` was last played from first and the rest kept as fallbacks.
    /// A saved position only means the same thing in the same release.
    public func resumeOrder(_ resolved: [RankedStream], for id: MediaIdentifier) -> [URL] {
        leading(resolved, for: id).map(\.stream.url)
    }

    /// `resolved` with the release `id` was last played from moved to the front.
    public func leading(_ resolved: [RankedStream], for id: MediaIdentifier) -> [RankedStream] {
        DeadStreamStore.prioritizing(resolved, streamID: chosenStream(for: id))
    }

    /// Remember `identity` as the release `id` was played from; the newest entry moves to the end.
    public func record(_ identity: String, for id: MediaIdentifier) {
        let key = Self.entryKey(id)
        var list = entries().filter { $0.first != key }
        list.append([key, identity])
        defaults.set(Array(list.suffix(Self.capacity)), forKey: Self.key)
    }

    private func entries() -> [[String]] {
        (defaults.array(forKey: Self.key) as? [[String]] ?? []).filter { $0.count == 2 }
    }

    private static func entryKey(_ id: MediaIdentifier) -> String { "\(id.mediaType.rawValue)-\(id.id.rawValue)" }
}
