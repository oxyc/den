import Foundation
import Observation
import os
import Testing
@testable import Den
@testable import DenKit

/// Search shows its results when TMDB and atlas name them, and fills in posters as each title's
/// details land. These tests hold the detail requests shut to prove the order: the results are published while
/// every detail is still in flight, the next keystroke cancels the requests, and once they all land the list is
/// the one the search used to return only after waiting for them.
@MainActor
@Suite("Search streaming")
struct SearchStreamingTests {
    /// A gate every detail request waits at until `open()`; a request cancelled while waiting is counted.
    private final class HeldTMDB: HTTPClient, @unchecked Sendable {
        struct Stats { var started = 0, finished = 0, cancelled = 0 }
        private let lock = NSLock()
        private var stats = Stats()
        private var isOpen = false
        private var allowed: Set<Int> = []
        private var held: [UUID: (id: Int, continuation: CheckedContinuation<Void, Error>)] = [:]
        private var watchers: [(predicate: @Sendable (Stats) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        var snapshot: Stats { lock.withLock { stats } }

        /// Lets every held request, and every later one, through.
        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                isOpen = true
                defer { held = [:] }
                return held.values.map(\.continuation)
            }
            waiting.forEach { $0.resume() }
        }

        /// Lets requests for these titles through, and keeps holding the rest.
        func open(only ids: Set<Int>) {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                allowed.formUnion(ids)
                let released = held.filter { ids.contains($0.value.id) }
                released.keys.forEach { held[$0] = nil }
                return released.values.map(\.continuation)
            }
            waiting.forEach { $0.resume() }
        }

        /// Returns once the counters satisfy `predicate`.
        func wait(until predicate: @escaping @Sendable (Stats) -> Bool) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if predicate(stats) { lock.unlock(); continuation.resume(); return }
                watchers.append((predicate, continuation))
                lock.unlock()
            }
        }

        private func change(_ update: (inout Stats) -> Void) {
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                update(&stats)
                let met = watchers.filter { $0.predicate(stats) }
                watchers.removeAll { $0.predicate(stats) }
                return met.map(\.continuation)
            }
            ready.forEach { $0.resume() }
        }

        private func hold(_ title: Int) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    if isOpen || allowed.contains(title) { lock.unlock(); continuation.resume(); return }
                    if Task.isCancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                    held[id] = (title, continuation)
                    lock.unlock()
                }
            } onCancel: {
                let entry = lock.withLock { held.removeValue(forKey: id) }
                entry?.continuation.resume(throwing: CancellationError())
            }
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let json: String
            if url.path.contains("/search/multi") {
                json = """
                {"page":1,"total_pages":1,"results":[
                  {"media_type":"movie","id":9100,"title":"Zeta Elsewhere","poster_path":"/z.jpg","genre_ids":[18],
                   "release_date":"2001-01-01"}
                ]}
                """
            } else if let id = Int(url.lastPathComponent) {
                change { $0.started += 1 }
                do { try await hold(id) } catch { change { $0.cancelled += 1 }; throw error }
                change { $0.finished += 1 }
                json = """
                {"id":\(id),"title":"Detail \(id)","overview":"o","vote_average":7,"genres":[],
                 "poster_path":"/\(id).jpg","release_date":"2001-01-01"}
                """
            } else {
                json = "{}"
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }
    }

    /// TMDB names one title with its poster (9100); atlas names three more by title alone, in its order, so their
    /// posters wait on the detail requests the stub holds.
    private func discovery(_ http: HeldTMDB) -> TMDBDiscovery {
        let cards = [(9001, "Zeta Prime"), (9003, "Zeta Dreads"), (9002, "Zeta Prime Returns")].map { id, title in
            MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "", posterPath: nil,
                      backdropPath: nil, voteAverage: 0, releaseDate: nil)
        }
        var discovery = TMDBDiscovery(client: TMDBClient(httpClient: http, apiKey: "k"))
        discovery.atlasQuery = { _ in AtlasQueryAnswer(cards: cards, reading: nil) }
        return discovery
    }

    private func media(_ items: [SearchItem]) -> [MediaItem] {
        items.compactMap { if case .media(let item) = $0 { item } else { nil } }
    }

    @Test("results are published while every detail request is still held, then settle with every poster")
    func test_resultsPublishBeforeDetails() async throws {
        let http = HeldTMDB()
        let discovery = discovery(http)
        var snapshots = discovery.searchSnapshots("zeta").makeAsyncIterator()

        var shown = try #require(try await snapshots.next())
        while media(shown.items).count < 4, let next = try await snapshots.next() { shown = next }
        #expect(!shown.settled)
        #expect(http.snapshot.finished == 0, "published with no detail answered")
        let cards = media(shown.items)
        #expect(Set(cards.map(\.tmdbID.rawValue)) == [9001, 9002, 9003, 9100], "every hit is named")
        #expect(cards.filter { $0.posterPath == nil }.count == 3, "atlas's hits are cards by name, posters pending")
        #expect(cards.first { $0.tmdbID.rawValue == 9100 }?.posterPath == "/z.jpg", "TMDB's own hit needs no detail")

        http.open()
        var last = shown
        while let next = try await snapshots.next() { last = next }
        #expect(last.settled)
        #expect(media(last.items).map(\.tmdbID.rawValue) == [9100, 9001, 9003, 9002],
                "TMDB's hit leads, atlas's follow in its order")
        #expect(media(last.items).allSatisfy { $0.posterPath != nil }, "every poster landed")
        #expect(http.snapshot.finished == 3)
    }

    @Test("atlas is asked once per search, even when it fails to answer or the query has stray spaces")
    func test_atlasIsAskedOnce() async throws {
        let http = HeldTMDB()
        http.open()
        var discovery = discovery(http)
        let calls = OSAllocatedUnfairLock(initialState: (reading: 0, semantic: 0))
        discovery.atlasQuery = { _ in calls.withLock { $0.reading += 1 }; return nil }
        discovery.semanticSearch = { _ in calls.withLock { $0.semantic += 1 }; return [] }

        for try await _ in discovery.searchSnapshots("zeta  ") {}

        #expect(calls.withLock { $0.reading } == 1)
        #expect(calls.withLock { $0.semantic } == 0,
                "the semantic lane is atlas's answer; a second /index/query only embeds the words again")
    }

    @Test("details that land together repaint once")
    func test_landingsAreCoalesced() async throws {
        let http = HeldTMDB()
        var discovery = discovery(http)
        discovery.landingCoalesce = .seconds(3600)   // a wait no landing outlasts; only the first and settled paints remain
        http.open()
        var snapshots: [SearchSnapshot] = []
        for try await snapshot in discovery.searchSnapshots("zeta") { snapshots.append(snapshot) }
        #expect(snapshots.map(\.settled) == [false, true], "three details landed, and none painted alone")
    }

    @Test("a repaint is delivered for details that landed, before the rest")
    func test_landedDetailRepaintsWithoutWaitingForTheRest() async throws {
        let http = HeldTMDB()
        var discovery = discovery(http)
        discovery.landingCoalesce = .zero
        var snapshots = discovery.searchSnapshots("zeta").makeAsyncIterator()
        _ = try await snapshots.next()
        http.open(only: [9001])   // the other two stay held, so the search cannot settle first
        var partial: SearchSnapshot?
        while partial == nil, let next = try await snapshots.next() {
            if media(next.items).contains(where: { $0.posterPath == "/9001.jpg" }) { partial = next }
        }
        #expect(partial?.settled == false, "a poster shows before the search settles")
        http.open()
        while try await snapshots.next() != nil {}   // let the search finish
    }

    /// Waits until the model has put at least `count` results on screen.
    private func untilLoaded(_ model: SearchModel, count: Int = 1) async {
        for await loaded in Observations({
            if case .loaded(let items) = model.state { items.count >= count } else { false }
        }) where loaded { return }
    }

    private func model(_ discovery: TMDBDiscovery, preferences: UserPreferences? = nil) -> SearchModel {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        return SearchModel(discovery: discovery, preferences: preferences ?? UserPreferences(defaults: defaults),
                           library: LibraryModel(store: InMemoryLibraryStore()))
    }

    @Test("the search screen shows results while details are in flight, and the next keystroke cancels them")
    func test_modelShowsResultsThenCancelsDetailsOnNextKeystroke() async throws {
        let http = HeldTMDB()
        let model = model(discovery(http))
        model.query = "zeta"
        model.submitSearch()
        await untilLoaded(model, count: 4)
        guard case .loaded(let shown) = model.state else { Issue.record("nothing shown"); return }
        #expect(Set(media(shown).map(\.tmdbID.rawValue)) == [9001, 9002, 9003, 9100])
        #expect(http.snapshot.finished == 0, "shown with no detail answered")

        await http.wait(until: { $0.started == 3 })   // the details are in flight
        model.query = "zeta p"                         // the next keystroke
        await http.wait(until: { $0.cancelled == 3 })
        #expect(http.snapshot.finished == 0, "none of the superseded search's details completed")
        model.searchTask?.cancel()
        await model.searchTask?.value
    }

    @Test("the settled list drops a title with no poster; a hidden genre never shows while its genres are unknown")
    func test_filtersHoldUntilDetailsLand() async throws {
        let http = HeldTMDB()
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let preferences = UserPreferences(defaults: defaults)
        preferences.toggleGenre(99)   // any genre filter: atlas's cards' genres are unknown until their details land
        let model = model(discovery(http), preferences: preferences)
        model.query = "zeta"
        model.submitSearch()
        await untilLoaded(model)
        guard case .loaded(let shown) = model.state else { Issue.record("nothing shown"); return }
        #expect(media(shown).map(\.tmdbID.rawValue) == [9100], "only the title whose genres TMDB named is shown")

        http.open()
        await model.searchTask?.value
        guard case .loaded(let settled) = model.state else { Issue.record("nothing settled"); return }
        #expect(media(settled).map(\.tmdbID.rawValue) == [9100, 9001, 9003, 9002], "the held-back titles arrive with their details")
    }
}
