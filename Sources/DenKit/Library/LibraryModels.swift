import Foundation

/// Where a title sits in the user's library (the M4-01 state machine).
public enum WatchStatus: String, Codable, Sendable, CaseIterable {
    case none          // not in the library
    case watchlist     // saved to watch
    case inProgress    // partially watched (Continue Watching)
    case watched       // ≥95% → auto-clears from Continue Watching
}

/// The single taste-capture control surfaced everywhere (IDEAS #2; merges V2-14
/// "not interested" = `dislike` + V2-15 ratings = `like`/`love`). Logged from day one.
public enum Reaction: String, Codable, Sendable, CaseIterable {
    case seen, dislike, like, love
}

/// A value with a last-write timestamp — the unit of **field-wise LWW** (CC-13).
public struct Stamped<Value: Sendable & Equatable & Codable>: Sendable, Equatable, Codable {
    public var value: Value
    public var at: Date
    public init(_ value: Value, at: Date) {
        self.value = value
        self.at = at
    }
}

/// One library record, keyed on the typed `(tmdbId, mediaType)` identity. Mutable
/// fields carry their own timestamps for field-LWW; `progress` reconciles by
/// **max-progress-wins**; `isDeleted` is a tombstone (an absence must never resurrect).
public struct LibraryRecord: Sendable, Equatable, Identifiable, Codable {
    public let id: MediaIdentifier
    public var status: Stamped<WatchStatus>
    public var progress: Stamped<Double>       // 0…1 resume fraction (max-progress-wins)
    /// Absolute resume position (seconds), paired with `progress` — mirrors the episode mark so a movie
    /// computes "time left" identically. Optional (nil = pre-existing/never-timed record, decodes old blobs).
    public var timeSeconds: Double?
    /// Whether the player was advancing at this resume write. Nil for rows from older clients.
    public var playing: Bool?
    /// Which viewing `progress`/`timeSeconds` belong to. Un-watching or replaying a finished title starts a new
    /// viewing, and the reconciler compares resume points only within one — so a reset to 0 isn't outvoted by
    /// the previous viewing's 100%. nil = the first viewing (records written before this field).
    public var viewing: Int?
    public var reaction: Stamped<Reaction?>
    public var isDeleted: Stamped<Bool>         // tombstone
    /// The earliest add any device saw (the reconciler keeps the minimum).
    public internal(set) var addedAt: Date
    public var watchedAt: Date?
    public var schemaVersion: Int

    // Denormalized display cache (serve the watchlist offline; SPEC). Not authoritative
    // — refreshed from TMDB when available.
    public var title: String
    public var posterPath: String?
    public var year: Int?
    public var genreIDs: [Int]
    /// TMDB vote average for the display cache, so a My List / Watchlist / Continue Watching card shows its
    /// star badge offline like a browsed card does. Optional so records saved before this field decode (nil).
    public var voteAverage: Double?
    /// When display hydration last looked this record up and TMDB left it incomplete — an unreleased film has no
    /// rating yet. Local only, like the rest of the display cache; nil for every record it has not happened to.
    public var displayCheckedAt: Date?

    /// The ≥95% auto-watched threshold (SPEC).
    public static let watchedThreshold = 0.95

    public init(id: MediaIdentifier, status: WatchStatus = .none, progress: Double = 0,
                timeSeconds: Double? = nil, playing: Bool? = nil, reaction: Reaction? = nil,
                isDeleted: Bool = false, addedAt: Date,
                watchedAt: Date? = nil, schemaVersion: Int = 1,
                title: String = "", posterPath: String? = nil, year: Int? = nil,
                genreIDs: [Int] = [], voteAverage: Double? = nil, at: Date) {
        self.title = title
        self.posterPath = posterPath
        self.year = year
        self.genreIDs = genreIDs
        self.voteAverage = voteAverage
        self.id = id
        self.timeSeconds = timeSeconds
        self.playing = playing
        self.status = Stamped(status, at: at)
        self.progress = Stamped(progress, at: at)
        self.reaction = Stamped(reaction, at: at)
        self.isDeleted = Stamped(isDeleted, at: at)
        self.addedAt = addedAt
        self.watchedAt = watchedAt
        self.schemaVersion = schemaVersion
    }

    public var isActive: Bool { !isDeleted.value }

    /// When a listed title went on the watchlist: its status stamp, which only a move onto the watchlist sets while it
    /// stays there, or `addedAt` when that is later. `addedAt` alone is the first time the title entered the library, so
    /// a finished title listed again would sort as if listed years ago. den-core orders its watchlists the same way
    /// (`TitleFacts::listed_at`).
    public var listedAt: Date { max(addedAt, status.at) }

    /// Render the record from its display cache (offline-capable).
    public var displayItem: MediaItem {
        let date = year.flatMap {
            Calendar(identifier: .gregorian).date(from: DateComponents(year: $0, month: 1, day: 1))
        }
        return MediaItem(identifier: id, title: title, overview: "", posterPath: posterPath,
                         backdropPath: nil, voteAverage: voteAverage ?? 0, releaseDate: date, genreIDs: genreIDs)
    }

    /// The display cache is missing a field a card renders, so it should be re-hydrated from TMDB. Extend this
    /// (not the hydration call site) when a new display field is added, so "what counts as incomplete" lives in
    /// one place. `nil` here means "added before this field existed", not "known-absent" — a re-fetch fills it.
    public var needsDisplayRefresh: Bool {
        posterPath == nil || voteAverage == nil
    }

    /// How long a lookup that left the display incomplete is trusted. A film's first votes arrive within a day or two
    /// of its release, so its rating badge appears at most a day after that; before, a lookup a day is the cost.
    public static let incompleteDisplayRecheck: TimeInterval = 86_400

    /// Whether display hydration should look this record up `now`: a nameless record always, one TMDB left
    /// incomplete once `incompleteDisplayRecheck` has passed since it did. Looking up every launch an unreleased
    /// film whose answer could not have changed was a detail request each on every phone launch.
    public func needsDisplayLookup(at now: Date) -> Bool {
        guard needsDisplayRefresh else { return false }
        guard !title.isEmpty, let checked = displayCheckedAt else { return true }
        return now.timeIntervalSince(checked) >= Self.incompleteDisplayRecheck || now < checked
    }
}
