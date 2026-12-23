import Foundation

/// A card as kept between launches: the fields a poster or billboard draws before the title is fetched again.
public struct KeptSlide: Codable, Sendable {
    public let identifier: MediaIdentifier
    public let title: String
    public let overview: String
    public let posterPath: String?
    public let backdropPath: String?
    public let voteAverage: Double
    public let ratingSource: String?
    public let releaseDate: Date?
    public let genreIDs: [Int]
    public let originalLanguage: String?
    public let popularity: Double
    public let why: RecommendWhy?

    public init(_ item: MediaItem, why: RecommendWhy? = nil) {
        identifier = item.identifier
        title = item.title
        overview = item.overview
        posterPath = item.posterPath
        backdropPath = item.backdropPath
        // Billboard persistence is a presentation snapshot, not the six-month title metadata cache. Keep
        // JustWatch's allowed IMDb output, but leave TMDB scores and counts to that bounded cache.
        voteAverage = item.ratingSource == .tmdb ? 0 : item.voteAverage
        ratingSource = item.ratingSource.rawValue
        releaseDate = item.releaseDate
        genreIDs = item.genreIDs
        originalLanguage = item.originalLanguage
        popularity = item.popularity
        self.why = why
    }

    public var item: MediaItem {
        let source = ratingSource.flatMap(RatingSource.init(rawValue:)) ?? .tmdb
        return MediaItem(identifier: identifier, title: title, overview: overview, posterPath: posterPath,
                         backdropPath: backdropPath, voteAverage: source == .tmdb ? 0 : voteAverage,
                         releaseDate: releaseDate,
                         genreIDs: genreIDs, originalLanguage: originalLanguage, popularity: popularity,
                         ratingSource: source)
    }
}
/// Home's shelves as last drawn, kept per profile so the next launch draws them before any shelf has been fetched,
/// and refreshes them in place. Den Web does the same from its finished library views (den-edge
/// `finishedLibraryViews.ts`); the TV and the phone share this store.
///
/// One small JSON file per profile under `Caches/den/home`: rebuilt from the network whenever it is purged. A file
/// rather than UserDefaults, because the defaults domain is rewritten whole on every write. An actor, so the file is
/// read, decoded, encoded and written off the main actor; a screen only assigns the decoded shelves.
///
/// Isolation: the file is named for the profile, and it records the profile and the policy its shelves were
/// fetched under. A read that does not match both returns nothing, so one profile never sees another's shelves, and a
/// restricted profile never sees shelves built under a looser policy (its own, before the policy changed, included).
public actor SavedShelfStore {
    /// A finished discovery view. Each surface gets an independent snapshot so opening Movies or Series never has
    /// to decode Home, and one surface refreshing cannot rewrite the others.
    public enum Surface: String, Codable, Sendable {
        case home, homeAtlas = "home-atlas", movies, series, watchlist
    }

    struct Snapshot: Codable {
        let version: Int
        let profile: String
        let policy: String
        let rows: [Row]
    }

    struct Row: Codable {
        let id: String
        let title: String
        let heading: ShelfHeading?
        let items: [Item]
    }

    /// A card as drawn, and its TMDB score with the time this device first saw it. `KeptSlide` leaves TMDB scores
    /// out; this device may keep them for six months, so the badge is drawn with the card.
    struct Item: Codable {
        let card: KeptSlide
        let tmdbScore: Double?
        let scoredAt: Date?
    }

    // v2 persisted only rendered English titles. Drop it once so a non-English launch never paints stale English
    // before the network refresh replaces it with semantic headings.
    public static let version = 3
    /// Enough of a shelf to fill the screen and a scroll or two; the billboard's shelf keeps as many as it shows.
    public static let itemsPerRow = 20
    static let heroItems = 40
    /// How long a device may keep a TMDB score it fetched.
    static let scoreLifetime: TimeInterval = 180 * 86_400

    private let profile: String
    private let surface: Surface
    /// The policy identity this store reads and writes under.
    private let policy: String
    /// The policy in force now: a write is dropped once it differs, since the shelves may have been fetched under it.
    private let currentPolicy: @Sendable () -> String
    private let writeLease: SavedPresentationWriteAuthority.Lease?
    private let beforeInstall: @Sendable () async -> Void
    private let file: URL
    /// The bytes on disk as last read or written, so an unchanged Home is never written again.
    private var stored: Data?
    /// Each kept score and when it was first seen, so saving the same score again keeps its date (and its bytes).
    private var scored: [MediaIdentifier: (score: Double, at: Date)] = [:]
    private let now: @Sendable () -> Date

    public init(profile: String, surface: Surface = .home, policy: String,
                currentPolicy: @escaping @Sendable () -> String,
                directory: URL = SavedShelfStore.directory, now: @escaping @Sendable () -> Date = { Date() },
                writeLease: SavedPresentationWriteAuthority.Lease? = nil,
                beforeInstall: @escaping @Sendable () async -> Void = {}) {
        self.profile = profile
        self.surface = surface
        self.policy = policy
        self.currentPolicy = currentPolicy
        self.writeLease = writeLease
        self.beforeInstall = beforeInstall
        self.now = now
        let surfacePart = surface == .home ? "" : "-\(surface.rawValue)"
        file = directory.appendingPathComponent("v\(Self.version)\(surfacePart)-\(profile.utf8.hexString).json")
    }

    public static var directory: URL {
        testRunDirectory ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("den/home")
    }

    /// Hosted unit tests and `--uitesting` launches share the app's Caches on a simulator. A test run keeps its
    /// saved rows to its own process, so one test's saved Home can never paint at another launch's start.
    private static let testRunDirectory: URL? = TestRunEdgeGuard.isTestRun(
        arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment
    ) ? FileManager.default.temporaryDirectory
        .appendingPathComponent("den-saved-home-\(ProcessInfo.processInfo.globallyUniqueString)", isDirectory: true)
        : nil

    /// Removes every saved presentation surface for one exact viewer identity. Visitor retirement uses this before
    /// publishing another profile so no launch snapshot from the retired random visit can remain on disk.
    public static func remove(profile: String, directory: URL = SavedShelfStore.directory) throws {
        let suffix = "-\(profile.utf8.hexString).json"
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )
        } catch let error as NSError where
            (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileNoSuchFile.rawValue)
                || (error.domain == NSCocoaErrorDomain
                    && error.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
                || (error.domain == NSPOSIXErrorDomain && error.code == POSIXError.Code.ENOENT.rawValue) {
            return
        }
        for file in files where file.lastPathComponent.hasSuffix(suffix) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// This profile's saved shelves, when they were built under this store's policy; nil otherwise.
    public func load() -> [DiscoveryShelf]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            DenLog.shared.warning(.app, "\(surface.rawValue): saved rows unreadable: \(DenLog.errorClass(error))")
            return nil
        }
        stored = data
        guard snapshot.version == Self.version, snapshot.profile == profile,
              snapshot.policy == policy else { return nil }
        let today = now()
        return snapshot.rows.map { row in
            DiscoveryShelf(id: row.id, heading: row.heading ?? .verbatim(row.title), items: row.items.map { saved in
                let item = saved.card.item
                guard let score = saved.tmdbScore, let at = saved.scoredAt,
                      today.timeIntervalSince(at) < Self.scoreLifetime else { return item }
                scored[item.identifier] = (score, at)
                return item.withPosterMetadata(rating: score, votes: nil, source: .tmdb, poster: nil)
            })
        }
    }

    /// Keep `shelves`, unless the policy has changed since this store opened or they are what is already kept.
    public func save(_ shelves: [DiscoveryShelf], heroShelfID: String?) async {
        guard currentPolicy() == policy else { return }
        let today = now()
        let snapshot = Snapshot(version: Self.version, profile: profile, policy: policy, rows: shelves.map { row in
            let limit = row.id == heroShelfID ? Self.heroItems : Self.itemsPerRow
            return Row(id: row.id, title: row.title, heading: row.heading,
                       items: row.items.prefix(limit).map { item in
                guard item.ratingSource == .tmdb, item.voteAverage > 0 else {
                    return Item(card: KeptSlide(item), tmdbScore: nil, scoredAt: nil)
                }
                let known = scored[item.identifier]
                let at = known?.score == item.voteAverage ? known?.at ?? today : today
                scored[item.identifier] = (item.voteAverage, at)
                return Item(card: KeptSlide(item), tmdbScore: item.voteAverage, scoredAt: at)
            })
        })
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(snapshot)
            // The session's read may not have run yet; compare with the file itself then.
            if stored == nil { stored = try? Data(contentsOf: file) }
            guard data != stored else { return }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if let writeLease {
                // Not named after the file, whose profile-derived name leaves no room for a UUID under 255 bytes.
                let staging = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: staging) }
                try data.write(to: staging)
                await beforeInstall()
                guard try writeLease.install(stagedFile: staging, at: file) else { return }
            } else {
                try data.write(to: file, options: .atomic)
            }
            stored = data
        } catch {
            DenLog.shared.warning(.app, "\(surface.rawValue): rows not saved: \(DenLog.errorClass(error))")
        }
    }
}
