import Foundation
import Testing
@testable import DenKit

/// The shelves a Home last drew, kept for the next launch on every client: one file per viewer, read back only by
/// that viewer under the policy it was written under, and never rewritten when nothing changed.
@Suite("Saved shelves")
struct SavedShelfStoreTests {
    private let shelves = [DiscoveryShelf(id: "trending", title: "Trending", items: [
        MediaItem(identifier: MediaIdentifier(9, .movie), title: "Kept", overview: "", posterPath: "/k.jpg",
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)])]

    private func store(_ profile: String, policy: String = "", in directory: URL) -> SavedShelfStore {
        SavedShelfStore(profile: profile, policy: policy, currentPolicy: { policy }, directory: directory)
    }

    @Test("a viewer reads back its own shelves, and no other viewer or policy does")
    func isolatedPerViewerAndPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        await store("mobile:local", in: directory).save(shelves, heroShelfID: nil)

        #expect(await store("mobile:local", in: directory).load()?.map(\.id) == ["trending"])
        #expect(await store("mobile:local", in: directory).load()?.first?.items.map(\.title) == ["Kept"])
        #expect(await store("mobile:household:x:profile:kid", in: directory).load() == nil)
        #expect(await store("mobile:local", policy: "age:7", in: directory).load() == nil)
    }

    @Test("semantic headings survive the warm-launch cache without storing localized output")
    func semanticHeadingRoundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let heading = ShelfHeading.becauseWatched("Dune")
        let semantic = [DiscoveryShelf(id: "because", heading: heading, items: shelves[0].items)]
        await store("semantic", in: directory).save(semantic, heroShelfID: nil)

        let restored = try #require(await store("semantic", in: directory).load()?.first)
        #expect(restored.heading == heading)
        #expect(restored.heading.id == "recommendation.because_watched")
        #expect(restored.heading.args == ["title": "Dune"])
        #expect(restored.title == "Because you watched Dune")
    }

    @Test("a pre-fix snapshot reopens canonical headings and legacy strings")
    func serializedHeadingCompatibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let subject = store("compat", in: directory)
        await subject.save([DiscoveryShelf(id: "seed", title: "Seed", items: [])], heroShelfID: nil)
        let file = try #require(
            FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first
        )
        try Data(#"""
        {"version":3,"profile":"compat","policy":"","rows":[
          {"id":"canonical","title":"Popular on Netflix","heading":{
            "id":"atlas.catalog.popular_on","args":{"service":"Netflix"},"fallback":"Popular on Netflix"
          },"items":[]},
          {"id":"legacy","title":"Old heading","heading":"Old heading","items":[]}
        ]}
        """#.utf8).write(to: file)

        let restored = try #require(await subject.load())
        #expect(restored.map(\.id) == ["canonical", "legacy"])
        #expect(restored[0].heading.id == "atlas.catalog.popular_on")
        #expect(restored[0].heading.args == ["service": "Netflix"])
        #expect(restored[1].heading.id == "den.legacy")
        #expect(restored[1].title == "Old heading")
    }

    @Test("a file from another format version, or one that does not decode, reads as nothing saved")
    func versionAndUnreadable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        await store("mobile:local", in: directory).save(shelves, heroShelfID: nil)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)

        let older = SavedShelfStore.Snapshot(version: SavedShelfStore.version - 1, profile: "mobile:local", policy: "",
                                             rows: [])
        try JSONEncoder().encode(older).write(to: file)
        #expect(await store("mobile:local", in: directory).load() == nil)

        try Data("not json".utf8).write(to: file)
        #expect(await store("mobile:local", in: directory).load() == nil)
    }

    @Test("shelves fetched before the policy changed are not kept under it")
    func policyChangedSinceOpening() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tightened = SavedShelfStore(profile: "kid", policy: "", currentPolicy: { "age:7" }, directory: directory)
        await tightened.save(shelves, heroShelfID: nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path), "nothing was written")
    }

    @Test("a retired Home writer cannot overwrite the same policy after an authority ABA")
    func retiredWriterCannotCommitAfterAuthorityABA() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = SavedPresentationWriteAuthority()
        let originalLease = authority.lease()
        let old = SavedShelfStore(
            profile: "kid", policy: "approval-a",
            // The policy string is identical again after A→B→A; only the retired commit lease distinguishes it.
            currentPolicy: { "approval-a" },
            directory: directory, writeLease: originalLease
        )
        await old.save(shelves, heroShelfID: nil)

        authority.invalidate()
        authority.invalidate()
        let restoredLease = authority.lease()
        let stale = [DiscoveryShelf(id: "stale", title: "Stale", items: [])]
        await old.save(stale, heroShelfID: nil)

        let restored = SavedShelfStore(
            profile: "kid", policy: "approval-a",
            currentPolicy: { restoredLease.isCurrent ? "approval-a" : "retired" },
            directory: directory, writeLease: restoredLease
        )
        #expect(await restored.load()?.map(\.id) == ["trending"])
    }

    @Test("a writer staged before an authority ABA cannot win the final install")
    func heldStagedWriterCannotCommitAfterAuthorityABA() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = SavedPresentationWriteAuthority()
        let gate = SavedShelfInstallGate()
        let old = SavedShelfStore(
            profile: "kid", policy: "approval-a", currentPolicy: { "approval-a" }, directory: directory,
            writeLease: authority.lease(), beforeInstall: { await gate.enter() }
        )
        let stale = [DiscoveryShelf(id: "stale", title: "Stale", items: [])]
        let held = Task { await old.save(stale, heroShelfID: nil) }
        await gate.waitUntilEntered()

        authority.invalidate()
        authority.invalidate()
        let current = SavedShelfStore(
            profile: "kid", policy: "approval-a", currentPolicy: { "approval-a" }, directory: directory,
            writeLease: authority.lease()
        )
        await current.save(shelves, heroShelfID: nil)
        await gate.open()
        await held.value

        #expect(await current.load()?.map(\.id) == ["trending"])
    }

    @Test("the billboard's shelf keeps as many cards as it shows; every other shelf keeps a screenful")
    func heroKeepsMore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = (1...50).map {
            MediaItem(identifier: MediaIdentifier($0, .movie), title: "T\($0)", overview: "", posterPath: "/\($0).jpg",
                      backdropPath: nil, voteAverage: 0, releaseDate: nil)
        }
        await store("tv", in: directory).save([DiscoveryShelf(id: "hero", title: "Hero", items: items),
                                               DiscoveryShelf(id: "row", title: "Row", items: items)],
                                              heroShelfID: "hero")
        let kept = try #require(await store("tv", in: directory).load())
        #expect(kept.map(\.items.count) == [40, SavedShelfStore.itemsPerRow])
    }

    @Test("a TMDB score is drawn with its card for six months from when this device first saw it")
    func tmdbScoreLifetime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_000_000)
        func store(at now: Date) -> SavedShelfStore {
            SavedShelfStore(profile: "tv", policy: "", currentPolicy: { "" }, directory: directory, now: { now })
        }
        let rated = [DiscoveryShelf(id: "row", title: "Row", items: [
            MediaItem(identifier: MediaIdentifier(9, .movie), title: "Rated", overview: "", posterPath: "/r.jpg",
                      backdropPath: nil, voteAverage: 7.5, releaseDate: nil)])]
        await store(at: start).save(rated, heroShelfID: nil)

        #expect(await store(at: start.addingTimeInterval(179 * 86_400)).load()?.first?.items.first?.voteAverage == 7.5)
        #expect(await store(at: start.addingTimeInterval(181 * 86_400)).load()?.first?.items.first?.voteAverage == 0)
    }

    @Test("a kept card drops a TMDB score but keeps another source's, and its reason")
    func keptSlideScores() throws {
        let why = RecommendWhy(score: 1, fit: 0.5, profile: 0.4, people: 0, confidence: 0.9, fresh: 0, arrived: 0,
                               quality: 0.7, buzz: 0.1, reason: "profile")
        let tmdb = MediaItem(identifier: MediaIdentifier(1, .movie), title: "A", overview: "", posterPath: "/a.jpg",
                             backdropPath: nil, voteAverage: 7.5, releaseDate: nil)
        let imdb = MediaItem(identifier: MediaIdentifier(2, .movie), title: "B", overview: "", posterPath: "/b.jpg",
                             backdropPath: nil, voteAverage: 8.1, releaseDate: nil, ratingSource: .imdb)
        let decode = { (slide: KeptSlide) in try JSONDecoder().decode(KeptSlide.self, from: JSONEncoder().encode(slide)) }

        #expect(try decode(KeptSlide(tmdb)).item.voteAverage == 0)
        let kept = try decode(KeptSlide(imdb, why: why))
        #expect(kept.item.voteAverage == 8.1 && kept.item.ratingSource == .imdb)
        #expect(kept.why == why)
    }

    @Test("saving what is already kept leaves the file alone")
    func unchangedNotRewritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        await store("mobile:local", in: directory).save(shelves, heroShelfID: nil)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let marked = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: marked], ofItemAtPath: file.path)

        let next = store("mobile:local", in: directory)
        _ = await next.load()
        await next.save(shelves, heroShelfID: nil)
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        #expect(modified == marked)
    }

    @Test("finished surfaces are independent for the same viewer")
    func surfacesAreIndependent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shelves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let movies = SavedShelfStore(profile: "viewer", surface: .movies, policy: "",
                                     currentPolicy: { "" }, directory: directory)
        let series = SavedShelfStore(profile: "viewer", surface: .series, policy: "",
                                     currentPolicy: { "" }, directory: directory)
        await movies.save(shelves, heroShelfID: nil)
        #expect(await movies.load()?.first?.items.first?.title == "Kept")
        #expect(await series.load() == nil)
    }
}

private actor SavedShelfInstallGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        released = true
        openWaiters.forEach { $0.resume() }
        openWaiters.removeAll()
    }
}
