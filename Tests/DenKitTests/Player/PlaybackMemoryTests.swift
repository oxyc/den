@testable import DenKit
import Foundation
import Testing

/// What a device learnt by playing releases, applied by the one rule both Apple apps order their lists with.
@MainActor
@Suite("Playback memories")
struct PlaybackMemoryTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "playback-memory-\(UUID())")! }

    private func ranked(_ name: String) -> RankedStream {
        RankedStream(stream: AddonStream(id: name, url: URL(string: "https://media.example/\(name).mkv")!,
                                         title: name, behaviorHints: .none),
                     metadata: StreamMetadata())
    }

    @Test("software-decoded and never-played releases sink, in order; dead ones for this title drop")
    func applyingMemories() {
        let store = defaults()
        let (a, b, c, d) = (ranked("a"), ranked("b"), ranked("c"), ranked("d"))
        SoftwareDecodeStore.remember(DeadStreamStore.identity(a), defaults: store)
        StalledSourceStore.remember(DeadStreamStore.identity(b), defaults: store)
        let content = DeadStreamStore.contentKey(MediaIdentifier(1, .movie))
        let dead: Set = [DeadStreamStore.deadKey(content, c)]
        let ordered = DeadStreamStore.applyingMemories([a, b, c, d], content: content, dead: dead, defaults: store)
        #expect(ordered.map(\.stream.title) == ["d", "a", "b"])
        let otherTitle = DeadStreamStore.contentKey(MediaIdentifier(2, .movie))
        #expect(DeadStreamStore.applyingMemories([c], content: otherTitle, dead: dead, defaults: store).count == 1,
                "a dead mark only hides the release for its own title")
    }

    @Test("a mark by identity is the same mark as one by URL and file name")
    func markByIdentity() {
        let store = DeadStreamStore(defaults: defaults())
        let url = URL(string: "https://media.example/play/token-1")!
        let identity = DeadStreamStore.identity(url, filename: "Film.2020.1080p.mkv")
        store.markDead(identity: identity, content: "movie:1:-1:-1")
        #expect(store.isDead(URL(string: "https://media.example/play/token-2")!, content: "movie:1:-1:-1",
                             filename: "Film.2020.1080p.mkv"), "the rotating token doesn't hide the mark")
        #expect(!store.isDead(url, content: "movie:2:-1:-1", filename: "Film.2020.1080p.mkv"))
    }

    @Test("a change of stream add-ons clears the dead marks; the first set seen and an unchanged one keep them")
    func addonChangeClearsDeadMarks() {
        let store = DeadStreamStore(defaults: defaults())
        let url = URL(string: "https://media.example/a.mkv")!
        store.markDead(url, content: "movie:1:-1:-1")
        #expect(!store.streamAddonsInUse(["scout"]), "the first set is only remembered")
        #expect(!store.streamAddonsInUse(["scout"]))
        #expect(store.isDead(url, content: "movie:1:-1:-1"))
        #expect(store.streamAddonsInUse(["scout", "streams"]))
        #expect(!store.isDead(url, content: "movie:1:-1:-1"), "a mark made under another add-on set means nothing")
        store.markDead(url, content: "movie:1:-1:-1")
        #expect(!store.streamAddonsInUse(["streams", "scout"]), "order is not a change")
        #expect(store.isDead(url, content: "movie:1:-1:-1"))
    }

    @Test("a release that played clears its stalled mark")
    func stalledForgotten() {
        let store = defaults()
        StalledSourceStore.remember("Release", defaults: store)
        #expect(StalledSourceStore.contains("release", defaults: store))
        StalledSourceStore.forget("release", defaults: store)
        #expect(!StalledSourceStore.contains("release", defaults: store))
    }

    @Test("opaque Hearth sourceOptionID matches between playback write sites and resolved RankedStream memories")
    func hearthSourceOptionIdentityMatchesAcrossWriteAndReadSites() throws {
        let store = defaults()
        let deadStore = DeadStreamStore(defaults: store)
        let content = DeadStreamStore.contentKey(MediaIdentifier(42, .movie))
        let hearthURL = URL(string: "https://hearth.invalid/option/opt-1")!
        let baseURL = URL(string: "https://hearth.example")!
        let source = try #require(
            HearthPlaybackSource(baseURL: baseURL, contentRef: "movie:42", sourceOptionID: "opt-1")
        )
        let hints = BehaviorHints(
            bingeGroup: nil, notWebReady: false, proxyHeaders: [:],
            countryAllowlist: nil, videoHash: nil, videoSize: nil, filename: "Movie.2025.2160p.mkv"
        )
        let rankedA = RankedStream(
            stream: AddonStream(
                id: "s1", url: hearthURL, title: "Source A", behaviorHints: hints,
                sourceControl: SourceControl(sourceOptionID: "opt-1", readiness: .ready, actions: [.play])
            ),
            metadata: StreamMetadata(),
            hearthPlaybackSource: source
        )
        let rankedB = RankedStream(
            stream: AddonStream(
                id: "s2", url: URL(string: "https://hearth.invalid/option/opt-2")!, title: "Source B",
                behaviorHints: .none,
                sourceControl: SourceControl(sourceOptionID: "opt-2", readiness: .ready, actions: [.play])
            ),
            metadata: StreamMetadata(),
            hearthPlaybackSource: HearthPlaybackSource(
                baseURL: baseURL, contentRef: "movie:42", sourceOptionID: "opt-2"
            )
        )

        let playbackIdentity = DeadStreamStore.identity(
            hearthURL, filename: "Movie.2025.2160p.mkv", sourceOptionID: source.sourceOptionID
        )
        #expect(playbackIdentity == "opt:opt-1")
        #expect(playbackIdentity == DeadStreamStore.identity(rankedA))

        let prioritized = DeadStreamStore.prioritizing([rankedB, rankedA], streamID: playbackIdentity)
        #expect(prioritized.first?.stream.id == "s1")

        StalledSourceStore.remember(playbackIdentity, defaults: store)
        let demoted = DeadStreamStore.applyingMemories([rankedA, rankedB], content: content, dead: [], defaults: store)
        #expect(demoted.map(\.stream.id) == ["s2", "s1"])

        deadStore.markDead(
            hearthURL, content: content, filename: "Movie.2025.2160p.mkv",
            sourceOptionID: source.sourceOptionID
        )
        let filtered = DeadStreamStore.applyingMemories(
            [rankedA, rankedB], content: content, dead: deadStore.liveIdentities(), defaults: store
        )
        #expect(filtered.map(\.stream.id) == ["s2"])
    }
}
