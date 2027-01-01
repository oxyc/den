import DenKit
import Foundation

/// Home as last drawn, kept per profile so the next launch draws it before anything has been fetched: the rows, in
/// the store every client shares (`SavedShelfStore`, which says how they are isolated), and Continue Watching beside
/// them under the same rules — per profile, stamped with the atlas policy, read and written off the main actor.
actor SavedHomeStore {
    /// Continue Watching as last drawn, in its own file beside the rows: it changes on its own schedule (after
    /// playback, not after a fetch), so neither write rewrites the other.
    struct ContinueSnapshot: Codable {
        let version: Int
        let profile: String
        let policy: String
        let items: [ContinueCard]
    }

    /// A Continue Watching card as drawn: the title, how far in, and for a series the episode it resumes.
    struct ContinueCard: Codable {
        let card: KeptSlide
        let fraction: Double
        let seconds: Double?
        let episode: KeptEpisode?

        struct KeptEpisode: Codable {
            let season: Int
            let episode: Int
            let stillPath: String?
            let chosenStreamID: String?
            let updatedAt: Date
            /// The day an episode waited for comes out (`Entry.upcoming`); absent in a page kept before it existed.
            var outOn: Date?
        }

        init(_ item: ContinueItem) {
            switch item {
            case .episode(let entry):
                card = KeptSlide(entry.series)
                fraction = entry.fraction
                seconds = entry.resumeSeconds
                var outOn: Date?
                if case .out(let date, _) = entry.upcoming { outOn = date }
                episode = KeptEpisode(season: entry.coord.season, episode: entry.coord.episode, stillPath: entry.stillPath,
                                      chosenStreamID: entry.chosenStreamID, updatedAt: entry.updatedAt, outOn: outOn)
            case .movie(let item, let fraction, let timeSeconds):
                card = KeptSlide(item)
                self.fraction = fraction
                seconds = timeSeconds
                episode = nil
            }
        }

        var item: ContinueItem {
            guard let episode else { return .movie(card.item, fraction: fraction, timeSeconds: seconds) }
            return .episode(EpisodeProgressStore.Entry(
                series: card.item, coord: EpisodeCoord(season: episode.season, episode: episode.episode),
                fraction: fraction, stillPath: episode.stillPath, resumeSeconds: seconds ?? 0,
                chosenStreamID: episode.chosenStreamID, updatedAt: episode.updatedAt,
                upcoming: episode.outOn.map { .out($0, service: nil) }))
        }
    }

    static let version = SavedShelfStore.version

    private let rows: SavedShelfStore
    private let profile: ProfileIdentity
    /// The atlas policy's `cacheIdentity` this store reads and writes under.
    private let policy: String
    /// The policy in force now: a write is dropped once it differs, since the rows may have been fetched under it.
    private let currentPolicy: @Sendable () -> String
    private let writeLease: SavedPresentationWriteAuthority.Lease?
    private let beforeContinueInstall: @Sendable () async -> Void
    private let continueFile: URL
    /// The bytes on disk as last read or written, so an unchanged row is never written again.
    private var storedContinue: Data?

    init(profile: ProfileIdentity, policy: String, currentPolicy: @escaping @Sendable () -> String,
         directory: URL = SavedShelfStore.directory, now: @escaping @Sendable () -> Date = { Date() },
         writeLease: SavedPresentationWriteAuthority.Lease? = nil,
         beforeContinueInstall: @escaping @Sendable () async -> Void = {}) {
        rows = SavedShelfStore(profile: profile.rawValue, policy: policy, currentPolicy: currentPolicy,
                               directory: directory, now: now, writeLease: writeLease)
        self.profile = profile
        self.policy = policy
        self.currentPolicy = currentPolicy
        self.writeLease = writeLease
        self.beforeContinueInstall = beforeContinueInstall
        continueFile = directory.appendingPathComponent("v\(Self.version)-continue-\(profile.rawValue.utf8.hexString).json")
    }

    /// This profile's saved rows, when they were built under this store's policy; nil otherwise.
    func load() async -> [MediaRow]? {
        await rows.load()?.map { MediaRow(id: $0.id, heading: $0.heading, items: $0.items) }
    }

    /// Keep `rows`, unless the policy has changed since this store opened or they are what is already kept.
    func save(_ rows: [MediaRow], heroRowID: String?) async {
        await self.rows.save(rows.map { DiscoveryShelf(id: $0.id, heading: $0.heading, items: $0.items) },
                             heroShelfID: heroRowID)
    }

    /// This profile's saved Continue Watching row, when it was kept under this store's policy; nil otherwise.
    func loadContinue() -> [ContinueItem]? {
        guard let data = try? Data(contentsOf: continueFile) else { return nil }
        storedContinue = data
        let snapshot: ContinueSnapshot
        do {
            snapshot = try JSONDecoder().decode(ContinueSnapshot.self, from: data)
        } catch {
            DenLog.shared.warning(.app, "home: saved Continue Watching unreadable: \(error)")
            return nil
        }
        guard snapshot.version == Self.version, snapshot.profile == profile.rawValue,
              snapshot.policy == policy else { return nil }
        return snapshot.items.map(\.item)
    }

    /// Keep `items` as the row the next launch opens on, unless the policy has changed since this store opened or
    /// they are what is already kept. An empty row replaces a kept one, and is never written where none was.
    func saveContinue(_ items: [ContinueItem]) async {
        guard currentPolicy() == policy else { return }
        let snapshot = ContinueSnapshot(version: Self.version, profile: profile.rawValue, policy: policy,
                                        items: items.prefix(SavedShelfStore.itemsPerRow).map(ContinueCard.init))
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(snapshot)
            if storedContinue == nil { storedContinue = try? Data(contentsOf: continueFile) }
            guard data != storedContinue, !(items.isEmpty && storedContinue == nil) else { return }
            try FileManager.default.createDirectory(at: continueFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if let writeLease {
                // Not named after the file, whose profile-derived name leaves no room for a UUID under 255 bytes.
                let staging = continueFile.deletingLastPathComponent()
                    .appendingPathComponent(".\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: staging) }
                try data.write(to: staging)
                await beforeContinueInstall()
                guard try writeLease.install(stagedFile: staging, at: continueFile) else { return }
            } else {
                try data.write(to: continueFile, options: .atomic)
            }
            storedContinue = data
        } catch {
            DenLog.shared.warning(.app, "home: Continue Watching not saved: \(error)")
        }
    }
}

/// A profile session's saved Home: its store, and the page being decoded from it since the session opened.
struct SavedHome: Sendable {
    let store: SavedHomeStore
    let page: Task<[MediaRow]?, Never>
    /// The Continue Watching row being decoded beside the page.
    let continuing: Task<[ContinueItem]?, Never>

    init(store: SavedHomeStore) {
        self.store = store
        page = Task.detached(priority: .userInitiated) { await store.load() }
        continuing = Task.detached(priority: .userInitiated) { await store.loadContinue() }
    }

    /// Start decoding `profile`'s saved Home under the policy now in force. Visitor keeps none: its identity lasts one
    /// stay, so a saved page could never be opened again.
    @MainActor
    static func open(for profile: ProfileSession, policy: AtlasPolicyScope) -> SavedHome? {
        guard profile.mode != .visitor else { return nil }
        let exact = profile.presentationCacheScope
        let identity = exact ?? policy.current.cacheIdentity
        let lease = exact == nil ? nil : profile.savedPresentationWrites.lease()
        let current: @Sendable () -> String
        if let lease {
            current = { lease.isCurrent ? identity : "retired" }
        } else {
            current = { policy.current.cacheIdentity }
        }
        return SavedHome(store: SavedHomeStore(
            profile: profile.identity, policy: identity,
            currentPolicy: current,
            writeLease: lease
        ))
    }
}

extension HomeModel {
    /// The rows `refilter` draws: the fetched ones, laid over the saved page until the first load settles.
    var drawnRows: [MediaRow] { savedRows.map { Self.overlaying(rawRows, onto: $0) } ?? rawRows }

    /// The saved rows with each row fetched so far drawn in its saved place. A fresh row the saved page lacks waits
    /// for the settled page, so nothing above the viewer moves until the whole refresh lands at once.
    static func overlaying(_ fresh: [MediaRow], onto saved: [MediaRow]) -> [MediaRow] {
        let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return saved.map { byID[$0.id] ?? $0 }
    }

    /// Draw the saved page the moment its off-main decode hands it over, unless the fetched spine got there first.
    /// `drawn` is told when it was drawn (the launch's `content` milestone).
    func drawSavedWhenDecoded(_ drawn: @escaping @MainActor () -> Void) {
        guard let savedHome, savedLoad == nil else { return }
        savedLoad = Task { [weak self] in
            // Both decodes run from the moment the session opened, so waiting on one then the other costs nothing.
            let continuing = await savedHome.continuing.value
            let page = await savedHome.page.value
            guard !Task.isCancelled, let self else { return }
            if !continueLanded { keptContinue = continuing }
            // A Kid's Home draws only the rows kept for it, so a page saved before it did is not put up again.
            guard let page, !hasLoaded, savedRows == nil, kidsAtlas == nil else { return }
            savedRows = page
            refilter()
            DenLog.shared.info(.perf, "launch: home saved rows on screen (\(page.count) rows) at \(Perf.sinceProcessStartText)")
            drawn()
        }
    }

    /// The first load has every row: the fresh page replaces the saved one whole, and is what the next launch opens on.
    func settle() {
        let replacedSaved = savedRows != nil
        savedRows = nil
        settled = true
        refilter()
        keepRows()
        if replacedSaved {
            DenLog.shared.info(.perf, "launch: home fresh rows replaced saved (\(rawRows.count) rows) at \(Perf.sinceProcessStartText)")
        }
    }

    /// Save the page for the next launch, once the first load has settled, off the main actor and in order. Only the
    /// network changes `rawRows`, so playback progress and library writes (which only `refilter`) never write it.
    func keepRows() {
        guard settled, let store = savedHome?.store else { return }
        let rows = rawRows
        let hero = HomeView.heroRow(from: rows)?.id
        let previous = saving
        saving = Task.detached(priority: .utility) {
            await previous?.value
            await store.save(rows, heroRowID: hero)
        }
    }

    /// Continue Watching items (AUD-03), rebuilt on every appearance so a title you just watched
    /// shows on return: started series as episode entries (resume episode), then in-progress movies. Built off
    /// the main thread; the row keeps what it shows until the new one lands, and an older answer never replaces a
    /// newer one.
    func refreshContinueItems() {
        // A new model (a TMDB key change, a profile's Home rebuilt) draws the row as last projected straight away.
        if continueItems.isEmpty { continueItems = projection.lastContinueItems() }
        // Before the first projection, the row this profile last saw: a launch draws it before the episode store opens.
        if continueItems.isEmpty, !continueLanded, let keptContinue { continueItems = keptContinue }
        continueGeneration &+= 1
        let generation = continueGeneration
        continueTask = Task { [weak self, projection] in
            let items = await projection.continueItems()
            guard let self, generation == continueGeneration, onScreen else { return }   // else asked on appearing
            (continueLanded, keptContinue) = (true, nil)
            // The same row again (every return to Home asks) is not saved to disk again.
            guard items != continueItems else { return }
            continueItems = items
            keepContinue(items)
        }
    }

    /// Keep the Continue Watching row the projection just drew for the next launch, off the main actor and in order.
    /// Called only when a projection lands on screen, which a progress save never causes: Home is covered by the
    /// player then, and its library-write re-filters wait for it to close (`LibraryRevisionGate`).
    func keepContinue(_ items: [ContinueItem]) {
        guard let store = savedHome?.store else { return }
        let previous = continueSaving
        continueSaving = Task.detached(priority: .utility) {
            await previous?.value
            await store.saveContinue(items)
        }
    }

    /// A failed first load leaves the saved page on screen rather than an error, except for a missing or rejected
    /// TMDB key, whose empty state is the way to fix it.
    func keepsSaved(after error: Error) -> Bool {
        guard savedRows != nil, !DenErrorCopy.indicatesMissingKey(error) else {
            // The error state stands; a saved page still decoding must not cover it.
            savedLoad?.cancel()
            savedRows = nil
            return false
        }
        DenLog.shared.warning(.app, "home: rows not refreshed, the saved page stays: \(error)")
        return true
    }
}
