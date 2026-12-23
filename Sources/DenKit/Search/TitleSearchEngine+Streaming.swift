import Foundation
import os

/// Progressive search. The results are known when the lanes answer — TMDB's multi-search and atlas's cards each
/// name their titles — so they are shown then, a card without a poster by its name. What each card is still
/// missing (poster, localized title, rating) is one TMDB detail request per title; those are fetched after the
/// first paint, and the results repaint as they land, gathered into one repaint per `landingCoalesce`. The next
/// keystroke cancels the lot.
///
/// What is held back until a title's details land is only what cannot be known without them: whether a hit is
/// a poster-less or adult title (a search screen hides those once the snapshot is settled), and the localized
/// title the exact-title anchor is compared on. Once every request has answered, the settled snapshot is the list
/// the search used to return after waiting for all of them.
extension TitleSearchEngine {
    typealias SnapshotContinuation = AsyncThrowingStream<SearchSnapshot, any Error>.Continuation

    /// Every state of the search for `query`, newest last; the last one is settled. Ending the iteration (the next
    /// keystroke's search replacing this one) cancels every request it started.
    public func snapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, any Error> {
        AsyncThrowingStream { continuation in
            let running = LaneCancellation()
            let search = Task { await self.runSearch(query, continuation, running) }
            continuation.onTermination = { _ in search.cancel(); running.cancelAll() }
        }
    }

    private func runSearch(_ query: String, _ continuation: SnapshotContinuation, _ running: LaneCancellation) async {
        if let cached = await searchCache.get(query) {   // repeat/backspace query → instant paint
            continuation.yield(SearchSnapshot(items: cached, settled: true)); continuation.finish(); return
        }
        // DT-I — atlas reads the words and routes them (`SearchLane`). A country, decade or year it
        // reads uncontested ("spanish series about a heist", "80s korean horror", "recent thrillers")
        // takes the facet lane. Everything else, and every query when atlas is not there, takes the
        // TMDB + addon + semantic lanes below. Those start at once, beside atlas's answer, since they
        // are where most queries end up.
        // Ordinary profiles have other safe lanes, so an Atlas routing failure remains a soft degradation here.
        // `eligibleStream` below is the fail-closed path and deliberately preserves the same error.
        // A reading later than `atlasRoutingWait` routes nothing: the query takes the general lanes as it does with
        // no atlas, and the late answer still fills their semantic lane.
        let answerTask = Task { try? await self.atlasQuery?(query) }
        let wholeLanes = GeneralLanes(self, TMDBTitleSearch.normalize(query))
        running.hold { answerTask.cancel(); wholeLanes.cancel() }
        let answer = await routingAnswer(answerTask)
        // Typed past: nobody reads this search, and every lane below would only ask atlas and TMDB for it.
        guard !Task.isCancelled else { continuation.finish(); return }
        let (facetResults, text) = await routed(query, answer: answer)
        if !facetResults.isEmpty {
            wholeLanes.cancel()
            continuation.yield(SearchSnapshot(items: facetResults, settled: true))
            await searchCache.set(query, facetResults)
            continuation.finish(); return
        }
        let (normalized, lanes) = generalLanes(for: text, query: query, started: wholeLanes, answer: answerTask,
                                               holding: running)
        await streamGeneral(query, normalized, lanes, continuation)
    }

    /// atlas's answer when it arrives within `atlasRoutingWait`, else nil. The request itself keeps running. Not a
    /// task group: one would wait for its child awaiting `answer.value`, which cancelling does not end.
    private func routingAnswer(_ answer: Task<AtlasQueryAnswer?, Never>) async -> AtlasQueryAnswer? {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<AtlasQueryAnswer?, Never>?>(initialState: nil)
        let finish: @Sendable (AtlasQueryAnswer?) -> Void = { value in
            waiting.withLock { held in
                defer { held = nil }
                return held
            }?.resume(returning: value)
        }
        return await withCheckedContinuation { continuation in
            waiting.withLock { $0 = continuation }
            Task { finish(await answer.value) }
            Task { [atlasRoutingWait] in
                try? await Task.sleep(for: atlasRoutingWait)
                finish(nil)
            }
        }
    }

    /// The general lanes' results: first paint once TMDB has answered, the addon and semantic tail as they
    /// answer, then every title's details as they land. On a TMDB failure the tail still surfaces (search matters
    /// most when TMDB is down); only a total blank rethrows.
    private func streamGeneral(_ query: String, _ normalized: TMDBTitleSearch.NormalizedQuery, _ lanes: GeneralLanes,
                               _ continuation: SnapshotContinuation) async {
        var tmdb: [SearchItem]?
        var tmdbError: (any Error)?
        do { tmdb = await expandingTopPerson(try await lanes.tmdb.value) } catch { tmdbError = error }
        var fusion = SearchFusion(query: normalized.text, tmdb: tmdb)
        if let tmdbError {
            fusion.addon = await lanes.addon.value
            fusion.semantic = await lanes.semantic.value
            if fusion.addon.isEmpty && fusion.semantic.isEmpty {
                continuation.finish(throwing: tmdbError); return
            }
        }
        let box = SearchFusionBox(fusion)
        // First paint: TMDB, exact title promoted to the front.
        continuation.yield(SearchSnapshot(items: box.value.interim, settled: false))

        let coalescer = LandingCoalescer(after: landingCoalesce) {
            continuation.yield(SearchSnapshot(items: box.value.interim, settled: false))
        }
        await landDetails(box, coalescer, lanes: tmdbError == nil ? lanes : nil)
        coalescer.cancel()
        guard !Task.isCancelled else { continuation.finish(); return }
        let landed = box.value
        // The "similar" splice below costs another hop (neighbour ids, then their details); paint what has
        // landed before it.
        if tmdb != nil, similarTitles != nil {
            continuation.yield(SearchSnapshot(items: landed.interim, settled: false))
        }
        let final = tmdb == nil
            ? landed.interim
            : await anchoringExactTitle(in: landed.fused, query: normalized.text)
        guard !Task.isCancelled else { continuation.finish(); return }
        continuation.yield(SearchSnapshot(items: final, settled: true))
        if tmdb != nil { await searchCache.set(query, final) }   // cache the full success (not the TMDB-down fallback)
        continuation.finish()
    }

    /// Fetch the details every shown title is waiting on, each recorded as it lands. With `lanes`, the slow tail
    /// is awaited alongside: addon searchable-catalog hits complement TMDB (deduped), then the semantic "movies
    /// about X" tail, each shown as it answers. Without them (TMDB is down, and the tail is already in the box)
    /// only the tail's own titles remain.
    private func landDetails(_ box: SearchFusionBox, _ coalescer: LandingCoalescer, lanes: GeneralLanes?) async {
        let landing = SearchLanding(engine: self, box: box, coalescer: coalescer)
        let fusion = box.value
        await withTaskGroup(of: Void.self) { group in
            guard let lanes else {
                let tail = fusion.semantic.compactMap(\.mediaIdentifier)
                group.addTask { await landing.land(tail) }
                return
            }
            group.addTask {
                let items = await lanes.addon.value
                box.update { $0.addon = items }
                coalescer.touch()
            }
            group.addTask {
                let items = await lanes.semantic.value
                box.update { $0.semantic = items }
                coalescer.touch()
                await landing.land(items.compactMap(\.mediaIdentifier))
            }
        }
    }
}

/// What the general lanes returned for one search, and which of its titles' details have landed.
struct SearchFusion: Sendable {
    let query: String
    /// TMDB's hits; nil when TMDB failed.
    let tmdb: [SearchItem]?
    var addon: [SearchItem] = []
    var semantic: [SearchItem] = []
    var entries: [MediaIdentifier: TitleHydrationCache.Entry] = [:]
    /// Titles whose detail request has answered, with a card (`entries`) or without.
    var attempted: Set<MediaIdentifier> = []

    init(query: String, tmdb: [SearchItem]?) {
        self.query = query
        self.tmdb = tmdb
    }

    /// The semantic hits: the hydrated card where its details landed, the card as it came where they have not,
    /// and nothing where the request failed (a title with no card to draw).
    private var semanticCards: [SearchItem] {
        semantic.compactMap { item in
            guard let id = item.mediaIdentifier else { return item }
            if let entry = entries[id] { return .media(entry.item) }
            return attempted.contains(id) ? nil : item
        }
    }

    /// The fused list before the exact-title anchor and the "similar" splice. With TMDB down it is the tail,
    /// exact titles promoted.
    var fused: [SearchItem] {
        var seen = Set<String>()
        guard let tmdb else {
            let tail = addon.filter { seen.insert($0.id).inserted } + semanticCards.filter { seen.insert($0.id).inserted }
            return TitleSearchEngine.promotingExactTitleMatches(tail, query: query)
        }
        let titleAndTMDB = tmdb.filter { seen.insert($0.id).inserted }
        let addonItems = addon.filter { seen.insert($0.id).inserted }
        // atlas's embedding index holds no titles, cast or directors, so for a query that names a
        // title or a person it can only add what merely sounds alike ("the matrix" → Marty Supreme).
        let named = titleAndTMDB.contains { TitleSearchEngine.isExactTitle($0, query: query) }
            || { if case .person? = tmdb.first { return true } else { return false } }()
        let semanticTail = named ? [] : semanticCards.filter { seen.insert($0.id).inserted }
        return titleAndTMDB + addonItems + semanticTail
    }

    /// What is shown while details are still landing: `fused`, exact titles promoted to the front.
    var interim: [SearchItem] { TitleSearchEngine.promotingExactTitleMatches(fused, query: query) }
}

public extension SearchItem {
    /// The title this item is, nil for a person.
    var mediaIdentifier: MediaIdentifier? {
        if case .media(let item) = self { return item.identifier }
        return nil
    }
}

/// A `SearchFusion` that the detail requests, each on its own task, record their answers into.
final class SearchFusionBox: Sendable {
    private let state: OSAllocatedUnfairLock<SearchFusion>
    init(_ fusion: SearchFusion) { state = OSAllocatedUnfairLock(initialState: fusion) }
    var value: SearchFusion { state.withLock { $0 } }
    func update(_ change: @Sendable (inout SearchFusion) -> Void) { state.withLock { change(&$0) } }
}

/// Fetches titles' details and records each answer, asking for a repaint.
struct SearchLanding: Sendable {
    let engine: TitleSearchEngine
    let box: SearchFusionBox
    let coalescer: LandingCoalescer

    func land(_ id: MediaIdentifier) async {
        let entry = await engine.hydrationEntry(id)
        guard !Task.isCancelled else { return }   // the search was replaced; its answer has no reader
        box.update { fusion in
            fusion.attempted.insert(id)
            if let entry { fusion.entries[id] = entry }
        }
        coalescer.touch()
    }

    /// Every id, in order: the first are requested first.
    func land(_ ids: [MediaIdentifier]) async {
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await land(id) } }
        }
    }
}

/// Gathers repaint requests: the first one starts a wait, and everything that lands during it is one repaint.
final class LandingCoalescer: Sendable {
    private struct State {
        var pending: Task<Void, Never>?
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let interval: Duration
    private let repaint: @Sendable () -> Void

    init(after interval: Duration, repaint: @escaping @Sendable () -> Void) {
        self.interval = interval
        self.repaint = repaint
    }

    func touch() {
        state.withLock { current in
            guard current.pending == nil, !current.stopped else { return }
            current.pending = Task { [self] in
                do { try await Task.sleep(for: interval) } catch { return }
                // Under the lock, so `cancel()` returns only once a repaint it raced has been delivered: none
                // can follow the settled snapshot it is called ahead of.
                state.withLock { current in
                    current.pending = nil
                    if !current.stopped { repaint() }
                }
            }
        }
    }

    /// Drop the repaint that is waiting, and any asked for after. Returns with no repaint running.
    func cancel() {
        let pending = state.withLock { current -> Task<Void, Never>? in
            current.stopped = true
            defer { current.pending = nil }
            return current.pending
        }
        pending?.cancel()
    }
}
