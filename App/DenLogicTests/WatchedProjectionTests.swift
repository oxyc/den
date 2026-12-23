@testable import DenKit
import DenLibraryClient
import Foundation
import Observation
import Testing
@testable import Den

/// The off-main projection behind the Watchlist and Continue Watching, at the size of a real household: 500 series,
/// ~8,000 episode rows in the shared episode store, beside a library of 1,300 records.
///
/// It must give exactly what the store's own (main-thread) builders give — the same history, captions, billboard,
/// row and report — before and after each kind of change, while redoing only the series a change touched.
@MainActor
@Suite("Watched projection")
struct WatchedProjectionTests {
    private static let seriesCount = 500
    private static let base = 1_750_000_000.0

    private struct Household {
        let store: EpisodeProgressStore
        let library: LibraryModel
    }

    private static func date(_ offset: Int) -> Date { Date(timeIntervalSince1970: base + Double(offset)) }

    private static func record(_ id: MediaIdentifier, _ status: WatchStatus, at offset: Int,
                               progress: Double = 0) -> LibraryRecord {
        LibraryRecord(id: id, status: status, progress: progress, timeSeconds: progress > 0 ? 1_200 : nil,
                      addedAt: date(offset), watchedAt: status == .watched ? date(offset) : nil,
                      title: "T\(id.id.rawValue)", posterPath: "/t\(id.id.rawValue).jpg", at: date(offset))
    }

    /// Each series has seen 15 of its 16 episodes and holds one newer mark: part-way into the 16th, or — every third
    /// series — the 15th just finished again. One in five has no season layout yet. One is dismissed, one has an
    /// episode un-watched since it was seen, and two are watched as a whole in the library. ~8,000 rows, arrived
    /// through the record log as a household's do.
    private static func household() async throws -> Household {
        let store = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")))
        var states: [EpisodeState] = []
        func row(_ raw: Int, _ season: Int, _ episode: Int, _ value: Double, at offset: Int,
                 seconds: Double? = nil, viewing: Int = 0) throws -> EpisodeState {
            try #require(EpisodeState(row: EpisodeRow(
                schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: raw), season: season, episode: episode,
                progress: WireProgress(value: value, at: WireStamp(t: TitleRow.milliseconds(date(offset)), c: 0, d: "tv1"),
                                       viewing: viewing, seconds: seconds))))
        }
        for raw in 1...seriesCount {
            for number in 1...14 {
                states.append(try row(raw, (number - 1) / 8 + 1, (number - 1) % 8 + 1, 1, at: raw * 100 + number))
            }
            let finished = raw % 3 == 0
            states.append(try row(raw, 2, 7, 1, at: finished ? raw * 100 + 50 : raw * 100 + 15,
                                  seconds: finished ? 2_400 : nil))
            if !finished { states.append(try row(raw, 2, 8, 0.4, at: raw * 100 + 50, seconds: 900)) }
        }
        states.append(try row(20, 1, 9, 0, at: 20 * 100 + 60, viewing: 1))
        _ = store.mergeFromLog(episodes: states,
                               extras: [MediaIdentifier(10, .tv): TitleExtras(dismissedAt: date(10 * 100 + 60))])
        for raw in 1...seriesCount {
            let id = MediaIdentifier(raw, .tv)
            let item = MediaItem(identifier: id, title: "S\(raw)", overview: "", posterPath: "/s\(raw).jpg",
                                 backdropPath: nil, voteAverage: 7, releaseDate: nil)
            if raw % 5 != 0 {
                store.noteShape(MediaDetail(
                    identifier: id, title: item.title, overview: "", tagline: nil, posterPath: item.posterPath,
                    backdropPath: nil, voteAverage: 7, releaseDate: nil, genres: [], runtime: nil, status: nil,
                    homepage: nil,
                    seasons: (1...2).map { Season(id: TMDBID($0), seasonNumber: $0, name: "", overview: "",
                                                  posterPath: nil, episodeCount: 8, airDate: nil) },
                    lastEpisodeToAir: EpisodeCoord(season: 2, episode: 8)))
            } else {
                store.noteDisplay(item, for: id)
            }
        }
        let library = LibraryModel(store: InMemoryLibraryStore(libraryRecords()))
        await library.refresh()
        return Household(store: store, library: library)
    }

    private static func libraryRecords() -> [LibraryRecord] {
        var records: [LibraryRecord] = []
        // The watchlist: series with and without episodes seen, and films.
        records += (480...520).map { record(MediaIdentifier($0, .tv), .watchlist, at: 90_000 + $0) }
        records += (1_000..<1_100).map { record(MediaIdentifier($0, .movie), .watchlist, at: 91_000 + $0) }
        // Films in progress, and films and series watched as a whole.
        records += (2_000..<2_050).map {
            record(MediaIdentifier($0, .movie), .inProgress, at: 30_000 + $0 * 10, progress: 0.3)
        }
        records += (3_000..<4_100).map { record(MediaIdentifier($0, .movie), .watched, at: 40_000 + $0) }
        records += [30, 60, 600, 601].map { record(MediaIdentifier($0, .tv), .watched, at: 95_000 + $0) }
        return records
    }

    /// Everything a reader of the row sees of each item.
    private static func describe(_ items: [ContinueItem]) -> [String] {
        items.map { item in
            switch item {
            case .episode(let entry):
                "\(entry.id) \(entry.series.title) s\(entry.coord.season)e\(entry.coord.episode) \(entry.fraction) "
                    + "\(entry.resumeSeconds) \(entry.stillPath ?? "-") \(entry.updatedAt.timeIntervalSince1970)"
            case .movie(let movie, let fraction, let seconds):
                "\(movie.identifier) \(fraction) \(seconds ?? -1)"
            }
        }
    }

    /// The projection against the store's own builders, after whatever changed last.
    private func expectMatches(_ home: Household, _ projection: WatchedProjection, _ step: String) async throws {
        let (store, library) = (home.store, home.library)
        for type in [nil, MediaType.movie, .tv] {
            let list = await ContinueItem.list(episodeProgress: store, library: library, mediaType: type)
            #expect(Self.describe(await projection.continueItems(mediaType: type)) == Self.describe(list),
                    "Continue Watching (\(type?.rawValue ?? "all")) after \(step)")
        }
        let watched = try #require(projection.watched)
        let history = store.historyEntries(library: library.watchlist + library.continueWatching + library.watched)
        let collections = EpisodeLibraryCollections(titleWatched: library.watched, episodeHistory: history)
        #expect(watched.collections.episodeHistory == history, "history after \(step)")
        #expect(watched.records == collections.watched, "Watched after \(step)")
        #expect(watched.records.map { watched.collections.historySubtitle(for: $0.id) }
                == collections.watched.map { collections.historySubtitle(for: $0.id) }, "captions after \(step)")
        #expect(WatchlistLayout.billboard(library.watchlist) { watched.startedSeries.contains($0) }
                == WatchlistLayout.billboard(library.watchlist) { store.episodeTally(series: $0).seen > 0 },
                "billboard after \(step)")
        let report = store.continueWatchingReport(titleWatched: { library.isWatched($0) },
                                                  named: { library.record($0)?.displayItem })
        #expect(await projection.continueWatchingReport() == report, "report after \(step)")
        let series = (1...Self.seriesCount + 400).map { MediaIdentifier($0, .tv) }
        #expect(series.filter { watched.markedSeries.contains($0) } == series.filter { store.isStarted(series: $0) },
                "poster badges after \(step)")
        let titles = series + Self.libraryRecords().map(\.id)
        #expect(titles.map { projection.standing($0) } == titles.map { Self.legacyStanding($0, home) },
                "poster standings after \(step)")
        Self.expectWatchlistBody(watched, library: library, step)
        let now = store.now()
        let layouts = store.continueStates().compactMap { key, state -> MediaIdentifier? in
            guard let id = EpisodeProgressStore.episodeSeriesID(key), id.mediaType == .tv,
                  EpisodeProgressStore.needsLayout(shape: store.shapes[key], state: state, now: now) else { return nil }
            return id
        }
        #expect(Set(await projection.seriesNeedingLayout()) == Set(layouts), "layouts to fetch after \(step)")
    }

    @Test("gives what the store's own builders give, before and after each kind of change")
    func matchesTheStore() async throws {
        let home = try await Self.household()
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        try await expectMatches(home, projection, "the first projection")

        home.store.record(series: MediaIdentifier(7, .tv), season: 2, episode: 8, fraction: 0.7,
                          seriesItem: nil, timeSeconds: 1_600, at: Self.date(1_000_000), syncsSoon: false)
        try await expectMatches(home, projection, "a progress save")
        #expect(home.store.markEpisode(series: MediaIdentifier(8, .tv), season: 2, episode: 8, watched: true))
        try await expectMatches(home, projection, "an episode marked seen")
        #expect(home.store.markEpisode(series: MediaIdentifier(14, .tv), season: 1, episode: 3, watched: false))
        try await expectMatches(home, projection, "an episode marked unseen")
        home.store.clear(series: MediaIdentifier(9, .tv))
        try await expectMatches(home, projection, "a series cleared")
        home.store.dismiss(MediaIdentifier(11, .tv))
        home.store.dismiss(MediaIdentifier(2_003, .movie))
        try await expectMatches(home, projection, "a series and a film dismissed")
        home.store.noteShape(series: MediaIdentifier(5, .tv),
                             seasons: (1...3).map {
                                 Season(id: TMDBID($0), seasonNumber: $0, name: "", overview: "", posterPath: nil,
                                        episodeCount: 8, airDate: nil)
                             },
                             lastAired: EpisodeCoord(season: 3, episode: 2), backdropPath: "/b5.jpg")
        try await expectMatches(home, projection, "a season layout noted")
        await home.library.markWatched(MediaIdentifier(12, .tv))
        try await expectMatches(home, projection, "a series marked watched in the library")
        await home.library.remove(MediaIdentifier(3_000, .movie))
        try await expectMatches(home, projection, "a film removed from the library")
        await home.library.toggleWatchlist(MediaIdentifier(1_000, .movie).placeholder)
        await home.library.addToWatchlist(MediaIdentifier(5, .tv).placeholder)
        try await expectMatches(home, projection, "the watchlist changed")
        await home.library.updateProgress(MediaIdentifier(2_010, .movie), to: 0.8, timeSeconds: 3_000, syncsSoon: false)
        try await expectMatches(home, projection, "a film's progress save")
    }

    @Test("a library change redraws only the badges of the titles it changed")
    func badgesRedrawOnlyTheirTitle() async throws {
        let home = try await Self.household()
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        let changing = MediaIdentifier(1_001, .movie)
        let others = [MediaIdentifier(1_002, .movie), MediaIdentifier(3_500, .movie), MediaIdentifier(7, .tv)]
        #expect(projection.standing(changing) == .watchlist)
        let redrawn = Flag()
        let untouched = Flag()
        withObservationTracking { _ = projection.standing(changing) } onChange: { redrawn.set() }
        withObservationTracking { for id in others { _ = projection.standing(id) } } onChange: { untouched.set() }

        await home.library.markWatched(changing)
        _ = await projection.continueItems()
        #expect(redrawn.value)
        #expect(projection.standing(changing) == .watched)
        #expect(!untouched.value, "no other badge redraws")
    }

    /// Whether `watched` — all a poster badge or the Watchlist reads of the projection — was replaced by `change`.
    private func republishes(_ projection: WatchedProjection, _ change: () -> Void) async -> Bool {
        let replaced = Flag()
        withObservationTracking { _ = projection.watched } onChange: { replaced.set() }
        change()
        _ = await projection.continueItems()
        return replaced.value
    }

    @Test("a progress save that starts nothing new republishes nothing a badge or the Watchlist reads")
    func progressSaveKeepsWatched() async throws {
        let home = try await Self.household()
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        let before = try #require(projection.watched)
        let replaced = await republishes(projection) {
            home.store.record(series: MediaIdentifier(7, .tv), season: 2, episode: 8, fraction: 0.7,
                              seriesItem: nil, timeSeconds: 1_600, at: Self.date(1_000_000), syncsSoon: false)
        }
        #expect(!replaced)
        #expect(projection.lastContinueItems().first?.id == MediaIdentifier(7, .tv), "the row follows the save")
        #expect(projection.watched == before)
    }

    @Test("a save that starts a series flips its badge")
    func firstSaveStartsASeries() async throws {
        let home = try await Self.household()
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        let fresh = MediaIdentifier(900, .tv)
        #expect(projection.watched?.markedSeries.contains(fresh) == false)
        let replaced = await republishes(projection) {
            home.store.record(series: fresh, season: 1, episode: 1, fraction: 0.1, timeSeconds: 120,
                              at: Self.date(1_000_000), syncsSoon: false)
        }
        #expect(replaced)
        #expect(projection.watched?.markedSeries.contains(fresh) == true)
        #expect(home.store.isStarted(series: fresh))
    }

    @Test("the launch repairs ask about the same series as the store's own walk")
    func launchRepairsMatch() async throws {
        let home = try await Self.household()
        // A series that arrived from another device with no name: the wire carries none.
        let nameless = MediaIdentifier(9_999, .tv)
        let row = EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: nameless.id.rawValue),
                             season: 1, episode: 2,
                             progress: WireProgress(value: 0.3, at: WireStamp(t: 1_800_000_000_000, c: 0, d: "phone"),
                                                    viewing: 0, seconds: 300))
        #expect(home.store.mergeFromLog(episodes: [try #require(EpisodeState(row: row))], extras: [:]))
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        let asked = Asked()
        home.store.resolveDisplay = { id in await asked.note(id); return nil }
        await home.store.hydrateMissingContinueDisplay()
        let walked = await asked.take()
        await home.store.hydrateMissingContinueDisplay(await projection.seriesNeedingDisplay())
        #expect(await asked.take() == walked)
        #expect(walked.contains(nameless))
    }

    @Test("an episode-only row follows exact approval without a title-library record")
    func episodeOnlyApprovalRevokesAndRestoresSelectively() async throws {
        let id = MediaIdentifier(990_001, .tv)
        let unrelated = MediaIdentifier(990_002, .movie)
        let defaults = try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        let episodes = EpisodeProgressStore(defaults: defaults)
        episodes.record(series: id, season: 1, episode: 2, fraction: 0.4,
                        seriesItem: MediaItem(identifier: id, title: "Episode only", overview: "",
                                              posterPath: "/p.jpg", backdropPath: nil, voteAverage: 0,
                                              releaseDate: nil),
                        timeSeconds: 900, at: Self.date(1_000_000), syncsSoon: false)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let projection = WatchedProjection(episodes: episodes, library: library)
        #expect(await projection.continueItems().map(\.id) == [id])
        let before = projection.watched

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id, unrelated])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(await projection.continueItems().map(\.id) == [id])
        #expect(projection.watched == before, "an unrelated approval performs no episode projection rebuild")

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [unrelated])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(await projection.continueItems().isEmpty)
        #expect(projection.watched?.records.contains(where: { $0.id == id }) == false)

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [unrelated, id])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(await projection.continueItems().map(\.id) == [id], "restoration reuses retained episode rows")
    }

    @Test("a retained policy delta is consumed once across later content updates")
    func contentOnlyUpdateDoesNotRepeatPolicyWidePermissionCapture() async throws {
        let home = try await Self.household()
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 7, unknownRatings: .block), approved: []
        )
        home.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        #expect(projection.presentationAuthorityCaptures == 1)

        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 8, unknownRatings: .block), approved: []
        )
        home.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        _ = await projection.continueItems()
        #expect(home.library.lastPresentationChange?.policyChanged == true)
        #expect(projection.presentationAuthorityCaptures == 2)

        await home.library.addToWatchlist(MediaIdentifier(990_003, .movie).placeholder)
        _ = await projection.continueItems()
        #expect(projection.presentationAuthorityCaptures == 2,
                "retaining lastPresentationChange must not rescan every title after content-only work")
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var value: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    private actor Asked {
        private var ids: Set<MediaIdentifier> = []
        func note(_ id: MediaIdentifier) { ids.insert(id) }
        func take() -> Set<MediaIdentifier> {
            defer { ids = [] }
            return ids
        }
    }

    /// Before: what the Watchlist's `body` and Home's `refilter` did on the main thread. After: the projection's
    /// work, all of it off the main thread except copying its input. Printed (`BENCH`), not asserted.
    @Test("cost at household size, before and after")
    func householdBenchmark() async throws {
        let home = try await Self.household()
        let (store, library) = (home.store, home.library)
        let clock = ContinuousClock()
        func watchlistBody() {
            _ = WatchlistLayout.billboard(library.watchlist) { store.episodeTally(series: $0).seen > 0 }
            let collections = EpisodeLibraryCollections(
                titleWatched: library.watched,
                episodeHistory: store.historyEntries(library: library.watchlist + library.continueWatching
                                                         + library.watched))
            _ = Dictionary(collections.watched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let save = { (fraction: Double) in
            store.record(series: MediaIdentifier(7, .tv), season: 2, episode: 8, fraction: fraction,
                         timeSeconds: 1_600 * fraction, at: Self.date(1_000_000 + Int(fraction * 1_000)), syncsSoon: false)
        }

        let bodyBefore = clock.measure { watchlistBody() }
        var listed = ContinuousClock.now
        _ = await ContinueItem.list(episodeProgress: store, library: library)
        let continueColdBefore = listed.duration(to: .now)
        #expect(save(0.5))
        let bodyAfterSaveBefore = clock.measure { watchlistBody() }
        listed = .now
        _ = await ContinueItem.list(episodeProgress: store, library: library)
        let continueSaveBefore = listed.duration(to: .now)

        let projector = WatchedProjector()
        var input = WatchedProjector.Input()
        let capture = clock.measure { input = WatchedProjector.Input(episodes: store, library: library, sequence: 1) }
        var start = ContinuousClock.now
        let first = await projector.update(input)
        let buildAfter = start.duration(to: .now)
        #expect(first?.watched != nil)
        #expect(save(0.6))
        let next = WatchedProjector.Input(episodes: store, library: library, sequence: 2)
        start = .now
        let afterSave = await projector.update(next)
        let saveAfter = start.duration(to: .now)
        #expect(afterSave?.watched == nil, "a progress save mid-episode changes nothing the Watchlist shows")
        #expect(afterSave?.continuing.first?.id == MediaIdentifier(7, .tv), "the row, built in the same update")

        print("BENCH TV Watchlist snapshot (500 series, \(store.canonicalEpisodes.count) rows, \(store.marks.count) marks): "
              + "before \(Self.ms(bodyBefore)) ms on "
              + "the main thread per body; after \(Self.ms(buildAfter)) ms off it to build, \(Self.ms(capture)) ms on it "
              + "to copy the input")
        print("BENCH TV one progress save: before \(Self.ms(bodyAfterSaveBefore)) ms (the Watchlist body again, on the "
              + "main thread); after \(Self.ms(saveAfter)) ms off it (one series redone, nothing republished)")
        print("BENCH TV Continue Watching: before \(Self.ms(continueColdBefore)) ms cold, \(Self.ms(continueSaveBefore)) "
              + "ms after one save, on the main thread; after one save \(Self.ms(saveAfter)) ms off it, in the same update")
    }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.2f", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}

/// The poster standings and the Watchlist's body, against what the screens worked out themselves before.
extension WatchedProjectionTests {
    /// The badge as `PosterStandingBadge` worked it out before, from the library's record and the episode store.
    private static func legacyStanding(_ id: MediaIdentifier, _ home: Household) -> TitleStanding? {
        let record = home.library.record(id).flatMap { $0.isDeleted.value ? nil : $0 }
        let started = id.mediaType == .tv && home.store.isStarted(series: id)
        switch record?.status.value {
        case .watched: return .watched
        case .inProgress: return .watching
        case .watchlist: return started ? .watching : .watchlist
        case .some(.none), nil: return started ? .watching : nil
        }
    }

    /// The projected Watchlist against what its `body` worked out itself before, for every filter and paging depth.
    private static func expectWatchlistBody(_ watched: WatchedSnapshot, library: LibraryModel, _ step: String) {
        let shown = watched.watchlist
        let slides = WatchlistLayout.billboard(library.watchlist) { watched.startedSeries.contains($0) }
        #expect(shown.slides == slides, "billboard after \(step)")
        #expect(shown.billboardKey == "watchlist-\(slides.map(\.identifier).hashValue)", "billboard key after \(step)")
        #expect(shown.savedMovies == library.watchlist.filter { $0.id.mediaType == .movie }.map(\.displayItem),
                "saved films after \(step)")
        #expect(shown.savedSeries == library.watchlist.filter { $0.id.mediaType == .tv }.map(\.displayItem),
                "saved series after \(step)")
        #expect(shown.hasMixedTypes == WatchlistLayout.hasMixedTypes(watched.records), "type filter after \(step)")
        for filter in MediaTypeFilter.allCases {
            let filtered = WatchlistLayout.filtered(watched.records, by: filter)
            #expect(shown.filtered(by: filter) == filtered, "\(filter) after \(step)")
            for count in [0, 1, 24, 48, 240, filtered.count, filtered.count + 24] {
                #expect(shown.months(filter, first: count) == WatchlistLayout.months(Array(filtered.prefix(count))),
                        "\(filter) months of \(count) after \(step)")
            }
        }
        for record in watched.records {
            let caption = watched.byID[record.id].flatMap {
                WatchlistLayout.watchedCaption(
                    progress: $0.id.mediaType == .tv ? watched.collections.historySubtitle(for: $0.id) : nil,
                    watchedAt: $0.watchedAt)
            }
            #expect(shown.captions[record.id] == caption, "caption of \(record.id) after \(step)")
        }
    }

    /// Before: what the Watchlist's `body` worked out per render on the main thread — billboard, saved rows, Watched
    /// filtered twice, its months and each card's caption twice. After: the same reads from the projection. Printed
    /// (`BENCH`), not asserted.
    @Test("Watchlist body cost at household size, before and after")
    func watchlistBodyBenchmark() async throws {
        let home = try await Self.household()
        let projection = WatchedProjection(episodes: home.store, library: home.library)
        _ = await projection.continueItems()
        let watched = try #require(projection.watched)
        let library = home.library
        let clock = ContinuousClock()
        let before = clock.measure {
            let slides = WatchlistLayout.billboard(library.watchlist) { watched.startedSeries.contains($0) }
            _ = "watchlist-\(slides.map(\.identifier).hashValue)"
            for type in [MediaType.movie, .tv] { _ = library.watchlist.filter { $0.id.mediaType == type }.map(\.displayItem) }
            let filtered = WatchlistLayout.filtered(watched.records, by: .all)
            _ = WatchlistLayout.hasMixedTypes(watched.records)
            let months = WatchlistLayout.months(Array(filtered.prefix(48)))
            _ = WatchlistLayout.months(Array(WatchlistLayout.filtered(watched.records, by: .all).prefix(48)))
            for record in months.flatMap(\.records) {
                for _ in 0..<2 {
                    _ = WatchlistLayout.watchedCaption(
                        progress: record.id.mediaType == .tv ? watched.collections.historySubtitle(for: record.id) : nil,
                        watchedAt: record.watchedAt)
                }
            }
        }
        let after = clock.measure {
            let shown = watched.watchlist
            _ = (shown.slides, shown.billboardKey, shown.savedMovies, shown.savedSeries, shown.hasMixedTypes)
            _ = shown.filtered(by: .all)
            let months = shown.months(.all, first: 48)
            _ = shown.months(.all, first: 48)
            for record in months.flatMap(\.records) { _ = (shown.captions[record.id], shown.captions[record.id]) }
        }
        let build = clock.measure {
            _ = WatchlistPresentation(watchlist: library.watchlist, collections: watched.collections,
                                      startedSeries: watched.startedSeries)
        }
        print("BENCH TV Watchlist body (\(watched.records.count) watched, \(library.watchlist.count) saved, two pages "
              + "shown): before \(Self.ms(before)) ms on the main thread per body; after \(Self.ms(after)) ms, the "
              + "\(Self.ms(build)) ms of working it out done off it with the snapshot")
    }
}

private extension MediaIdentifier {
    /// A bare item for this id, as a card passes one to the library.
    var placeholder: MediaItem {
        MediaItem(identifier: self, title: "T\(id.rawValue)", overview: "", posterPath: "/t\(id.rawValue).jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }
}
