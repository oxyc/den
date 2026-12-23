import Foundation

/// A library that can match a title to playable candidates (M2-07).
public protocol LibrarySource: Sendable {
    func matches(name: String, year: Int?) async -> [StreamCandidate]
}

/// Gathers playable sources for a title — **own-library (Jellyfin/Plex) first**
/// (instant, rate-limit-free); addon streams (M3) append
/// later. Queries sources in parallel; a failing source contributes nothing rather
/// than failing the whole resolution.
public struct SourceResolver: Sendable {
    private let sources: [any LibrarySource]

    public init(sources: [any LibrarySource]) {
        self.sources = sources
    }

    public func resolve(name: String, year: Int? = nil) async -> [StreamCandidate] {
        let groups = await withTaskGroup(of: [StreamCandidate].self) { group in
            for source in sources {
                group.addTask { await source.matches(name: name, year: year) }
            }
            var all: [[StreamCandidate]] = []
            for await result in group { all.append(result) }
            return all
        }
        // Preserve source order (library first); within, AVPlayer-eligible (true
        // DV/Atmos) ranked ahead of the universal engine.
        return groups.flatMap { $0 }.sorted { lhs, rhs in
            rank(lhs) < rank(rhs)
        }
    }

    private func rank(_ candidate: StreamCandidate) -> Int {
        // Lower is better: local + AVPlayer-eligible first.
        var score = candidate.isLocalLibrary ? 0 : 100
        score += candidate.engine == .avPlayer ? 0 : 1
        return score
    }
}

/// Adapts a `JellyfinClient` + session to `LibrarySource`.
public struct JellyfinLibrarySource: LibrarySource {
    private let client: JellyfinClient
    private let session: JellyfinSession
    public init(client: JellyfinClient, session: JellyfinSession) {
        self.client = client
        self.session = session
    }
    public func matches(name: String, year: Int?) async -> [StreamCandidate] {
        guard let items = try? await client.search(term: name, year: year, session: session) else { return [] }
        return items.map { client.candidate(for: $0, session: session) }
    }
}

/// Adapts a `PlexClient` to `LibrarySource`.
public struct PlexLibrarySource: LibrarySource {
    private let client: PlexClient
    public init(client: PlexClient) { self.client = client }
    public func matches(name: String, year: Int?) async -> [StreamCandidate] {
        guard let items = try? await client.search(term: name, year: year) else { return [] }
        return items.map { client.candidate(for: $0) }
    }
}
