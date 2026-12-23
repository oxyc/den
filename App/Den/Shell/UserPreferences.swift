import DenKit
import DenLibraryClient
import Foundation
import Observation

/// The active profile's preferences on this Apple TV, kept in the profile's `UserDefaults`, one member per key.
/// Reading and writing them is the shared DenLibraryClient model the iPhone uses (`PairedPlaybackPreferences` and
/// its `Change` encodings, `ProfilePreferenceStorage` for the stored form); this type adds the TV-only parts: the
/// set-shaped properties the screens read, the region readers for off-main closures, and the household seed.
@MainActor
@Observable
final class UserPreferences {
    private let defaults: UserDefaults
    var storageDefaults: UserDefaults { defaults }
    private typealias Change = PairedPlaybackPreferences.Change
    nonisolated private static let interfaceLanguageKey = InterfaceLanguageContract.key
    // nonisolated: read by `effectiveWatchRegion` off the main actor (the TMDB region closure).
    private nonisolated static let watchRegionKey = "den.watchRegion"
    /// Pre-SVC-2: bare provider ids, implicitly "in whatever region I was in". Read once to migrate, then
    /// left alone — an older build on another device still reads it, and rewriting it would fight that.
    private nonisolated static let myServiceIDsKey = "den.myServiceIDs"
    /// SVC-2: picks as "<id>@<CC>", so the same provider can be picked in more than one country.
    private static let myServicePicksKey = "den.myServicePicks"
    /// TMDB tags anime + Western cartoons alike as "Animation"; anime = Animation + Japanese.
    static let animationGenreID = 16

    typealias SyncedType = ProfilePreferenceStorage.ValueType
    /// The stored type of each preference the settings log carries: the profile preferences, plus the two household
    /// members a pre-profile library still syncs (the maturity ceiling and the pre-SVC-2 service ids).
    nonisolated static let syncedDefaultsTypes: [String: SyncedType] = ProfilePreferenceStorage.types.merging([
        myServiceIDsKey: .intArray,
        ParentalControls.ceilingKey: .string,
    ]) { profile, _ in profile }

    private(set) var excludedGenreIDs: Set<Int>
    /// Profile-scoped UI, TMDB presentation, and automatic-subtitle language.
    private(set) var interfaceLanguage: InterfaceLanguage
    private(set) var excludedLanguages: Set<String>
    /// Hide anime specifically (Animation genre + original language Japanese) without hiding
    /// all animation. The most reliable heuristic without per-title keyword lookups.
    private(set) var hideAnime: Bool
    /// Hide already-watched titles from the discovery grids (V2-35). Off by default.
    private(set) var hideWatched: Bool
    /// Recency floor for discovery (nil = show all years). Titles released before this year are hidden from
    /// Home/Movies/Series + browse + More Like This — but NOT from an explicit title search or the user's own
    /// lists, and decade rows entirely below the floor are dropped. Off by default.
    private(set) var minReleaseYear: Int?
    /// ISO-3166 region for streaming-service availability (`watch_region`). nil = follow the device region.
    /// Service catalogs are licensed per country, so this decides *which* services exist and what's on them.
    private(set) var watchRegion: String?
    /// The shelves the viewer wants, each a provider IN A COUNTRY (SVC-2). Empty = none picked, so the
    /// service surfaces stay hidden rather than guessing. Netflix FI and Netflix US are two picks: atlas
    /// serves genuinely different catalogs for them.
    private(set) var myServicePicks: Set<ServicePick>
    /// Just the provider ids, for callers that only ask "is this service picked anywhere" (a badge on a
    /// title, say). Country-blind on purpose — use `myServicePicks` when the shelf matters.
    var myServiceIDs: Set<Int> { Set(myServicePicks.map(\.serviceID)) }
    /// Preferred subtitle language (ISO 639-1, e.g. "en"); nil = off. Auto-applied in the
    /// player when an addon offers a matching track.
    private(set) var preferredSubtitleLanguage: String?
    /// Distinguishes an explicit Off from a fresh install. A missing preference lets the player choose
    /// the viewer's language for foreign audio; an explicit Off must never be overridden.
    private(set) var hasExplicitSubtitlePreference: Bool
    /// Preferred audio language (ISO 639-1, e.g. "en"); nil = the title's original language.
    /// The player auto-selects a matching audio track when the file has one.
    private(set) var preferredAudioLanguage: String?
    @ObservationIgnored private var preferredAudioLanguageObservers: [UUID: (String?) -> Void] = [:]
    @ObservationIgnored private var reloadObservers: [UUID: () -> Void] = [:]
    /// Allow-list of subtitle languages to surface in the player (canonical codes, e.g. "en").
    /// Empty = show every language the file/addons offer. Lets the user cut a 25-language menu
    /// down to the few they read.
    private(set) var shownSubtitleLanguages: Set<String>
    /// How many subtitle options to show per language in the player picker (best-ranked first).
    /// 0 = show all. Default 3 — enough to fall back if the top pick is off, without the overload.
    private(set) var maxSubtitlesPerLanguage: Int
    /// When on, the player skips intros/recaps/credits automatically as the playhead reaches them
    /// (SkipDB segments). Off by default — a manual Skip button always shows when a segment is known.
    private(set) var autoSkipSegments: Bool
    /// When on, a title's trailer plays muted behind the detail hero (ambient motion). On by default.
    private(set) var autoplayTrailers: Bool
    /// Which rating sources the UI shows (detail page shows all enabled + available; cards show the
    /// highest-priority enabled source they have data for). All four on by default; the three OMDb
    /// sources only actually render once an OMDb key is set.
    private(set) var enabledRatingSources: Set<RatingSource>
    /// doesthedogdie categories to SHOW as warnings on the detail page (CW-01). Empty = show all
    /// confirmed warnings; pick some to narrow to just those. Names match `ContentWarningCatalog`.
    private(set) var shownWarningCategories: Set<String>
    /// What this profile follows, key → since (den-spec follows-v1): apart from the Watchlist.
    private(set) var follows: [String: Int64] = [:]
    /// The profile's read and dismissed updates, by event id.
    private(set) var updateMarks: [String: UpdateMark] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Placeholder inits so the real reads factor into `readAll()` (shared with `reload()`).
        excludedGenreIDs = []
        interfaceLanguage = .english
        excludedLanguages = []
        preferredSubtitleLanguage = nil
        hasExplicitSubtitlePreference = false
        shownSubtitleLanguages = []
        maxSubtitlesPerLanguage = 3
        preferredAudioLanguage = nil
        autoSkipSegments = false
        autoplayTrailers = true
        hideAnime = false
        hideWatched = false
        minReleaseYear = nil
        enabledRatingSources = Set(RatingSource.allCases)
        shownWarningCategories = []
        watchRegion = nil
        myServicePicks = []
        readAll()
    }

    /// Re-read every stored preference from `defaults`. Called on init and after the record log applies
    /// another device's change, so an edit on another device updates this screen live (`@Observable`
    /// republishes the changed properties).
    func reload() {
        readAll()
        for observer in reloadObservers.values { observer() }
    }

    @discardableResult
    func observeReload(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        reloadObservers[id] = observer
        return id
    }

    @discardableResult
    func observePreferredAudioLanguage(_ observer: @escaping (String?) -> Void) -> UUID {
        let id = UUID()
        preferredAudioLanguageObservers[id] = observer
        return id
    }

    func removePreferredAudioLanguageObserver(_ id: UUID) {
        preferredAudioLanguageObservers[id] = nil
    }

    func isFollowing(_ key: String) -> Bool { follows[key] != nil }

    /// Follow or unfollow; the record log carries it to the profile's other devices.
    func setFollow(_ key: String, _ follow: Bool) {
        FollowDefaults.setFollow(key, follow, in: defaults)
        readAll()
    }

    func markUpdates(_ ids: [String], _ mark: UpdateMark) {
        FollowDefaults.mark(ids, mark, in: defaults)
        readAll()
    }

    private func readAll() {
        let previousAudioLanguage = preferredAudioLanguage
        Self.migrateLegacyServiceIDs(defaults)
        let stored = ProfilePreferenceStorage.preferences(in: defaults)
        follows = stored.follows
        updateMarks = stored.updateMarks
        interfaceLanguage = stored.interfaceLanguage
        excludedGenreIDs = Set(stored.excludedGenreIDs)
        excludedLanguages = Set(stored.excludedLanguages)
        switch stored.subtitlePreference {
        case .automatic: (preferredSubtitleLanguage, hasExplicitSubtitlePreference) = (nil, false)
        case .off: (preferredSubtitleLanguage, hasExplicitSubtitlePreference) = (nil, true)
        case .language(let language): (preferredSubtitleLanguage, hasExplicitSubtitlePreference) = (language, true)
        }
        shownSubtitleLanguages = Set(stored.shownSubtitleLanguages)
        maxSubtitlesPerLanguage = stored.maxSubtitlesPerLanguage
        preferredAudioLanguage = stored.preferredAudioLanguage
        if preferredAudioLanguage != previousAudioLanguage {
            preferredAudioLanguageObservers.values.forEach { $0(previousAudioLanguage) }
        }
        autoSkipSegments = stored.autoSkipSegments
        // Force OFF under --uitesting: the ambient trailer is a live AVPlayer surface, and a playing
        // video breaks XCUITest's accessibility snapshot (FBSSceneSnapshotError → element queries on
        // Home/Detail intermittently find nothing). UI tests must be deterministic + video-free; the
        // explicit Trailer-button flow still resolves + plays (it doesn't depend on the ambient player).
        autoplayTrailers = ProcessInfo.processInfo.arguments.contains("--uitesting") ? false : stored.autoplayTrailers
        hideAnime = stored.hideAnime
        hideWatched = stored.hideWatched
        minReleaseYear = stored.minimumReleaseYear
        watchRegion = stored.watchRegion
        myServicePicks = Set(stored.servicePicks)
        enabledRatingSources = Set(stored.enabledRatingSources)
        shownWarningCategories = Set(stored.shownWarningCategories)
    }

    /// Write one shared edit to this profile's defaults and re-read, so every property follows the stored value.
    private func save(_ changes: [String: ConfigValue?]) {
        ProfilePreferenceStorage.apply(changes, to: defaults)
        readAll()
    }

    func isShownWarningCategory(_ name: String) -> Bool { shownWarningCategories.contains(name) }
    func setShownWarningCategory(_ name: String, on: Bool) {
        var updated = shownWarningCategories
        if on { updated.insert(name) } else { updated.remove(name) }
        save(Change.shownWarningCategories(updated))
    }

    func isRatingSourceEnabled(_ source: RatingSource) -> Bool { enabledRatingSources.contains(source) }

    func setRatingSource(_ source: RatingSource, enabled: Bool) {
        var updated = enabledRatingSources
        if enabled { updated.insert(source) } else { updated.remove(source) }
        save(Change.enabledRatingSources(updated))
    }

    func setHideAnime(_ enabled: Bool) { save(Change.hideAnime(enabled)) }

    func setHideWatched(_ enabled: Bool) { save(Change.hideWatched(enabled)) }

    /// The effective availability region, read straight from defaults so a `@Sendable` client closure can call
    /// it without capturing this `@Observable` (non-Sendable) object. Falls back to the device region, which is
    /// what every region-scoped TMDB request used before the setting existed.
    /// `nonisolated` because it touches only `UserDefaults` (thread-safe) — the TMDB client's `@Sendable` region
    /// closure and the addon catalog fan-out both run off the main actor.
    /// With no `defaults` given, the region is the active profile's own (profiles-v1 §6): every profile keeps its own
    /// region, so a Kid's requests name the Kid's and the Owner's name the Owner's.
    nonisolated static func effectiveWatchRegion(_ defaults: UserDefaults? = nil) -> String? {
        (defaults ?? activeDefaults).string(forKey: watchRegionKey) ?? Locale.current.region?.identifier
    }

    nonisolated static func effectiveInterfaceLanguage(_ defaults: UserDefaults? = nil) -> InterfaceLanguage {
        (defaults ?? activeDefaults).string(forKey: interfaceLanguageKey)
            .flatMap(InterfaceLanguage.init(rawValue:)) ?? .english
    }

    private nonisolated static let activeLock = NSLock()
    private nonisolated(unsafe) static var activeStore: UserDefaults = .standard

    /// The active profile's defaults, which the region closures read off the main actor.
    nonisolated static var activeDefaults: UserDefaults { activeLock.withLock { activeStore } }

    /// Make `preferences` the active profile's. Called on every profile activation.
    static func activate(_ preferences: UserPreferences) {
        activeLock.withLock { activeStore = preferences.defaults }
    }

    /// The preferences a profile that syncs its own library is seeded from (the Owner's, as above), set once by the
    /// household model. Read when that profile's first pull has finished.
    nonisolated(unsafe) static weak var householdSeed: UserPreferences?

    /// Set once in a profile's own defaults, so the seed below is applied to a profile exactly once.
    private static let seededKey = "den.profile.preferencesSeeded.v1"
    private static let languageSeededKey = "den.profile.interfaceLanguageSeeded.v1"

    /// profiles-v1 §6.3 on this Apple TV: a profile starts from the household's preferences it has not decided, once.
    /// The household's values are the Owner's defaults here (what this TV held before every preference became the
    /// profile's), and a value the profile already holds is a decision that is never overwritten. After this the
    /// profile's list is its own: later changes to either side do not reach the other.
    ///
    /// `held` names the settings the profile's own library already holds a member for (a cleared one included): those
    /// are its decisions and are left out. A profile that syncs seeds only after a pull has read its library.
    func seedUndecided(from household: UserPreferences, holding held: Set<String> = []) {
        if defaults.object(forKey: Self.seededKey) == nil {
            for key in ProfilePreferenceSchema.keys where key != Self.interfaceLanguageKey {
                guard !held.contains(key), defaults.object(forKey: key) == nil,
                      let value = household.defaults.object(forKey: key) else { continue }
                defaults.set(value, forKey: key)
            }
            defaults.set(true, forKey: Self.seededKey)
        }
        // Existing Kids may already carry the generic seed marker. Resolve this new undecided member only after
        // the authenticated heads supplied `held`, and always materialize English so later Owner changes cannot
        // retroactively change the Kid's inheritance decision.
        if defaults.object(forKey: Self.languageSeededKey) == nil {
            if !held.contains(Self.interfaceLanguageKey), defaults.object(forKey: Self.interfaceLanguageKey) == nil {
                defaults.set(household.interfaceLanguage.rawValue, forKey: Self.interfaceLanguageKey)
            }
            defaults.set(true, forKey: Self.languageSeededKey)
        }
        readAll()
    }

    /// Set the availability region (nil = follow the device).
    ///
    /// The picked services are deliberately **kept**: `ServiceCatalog.resolve` already drops ids that don't
    /// exist in the active region, so a foreign id is inert rather than harmful — and keeping them means
    /// switching region and back restores the user's picks instead of silently wiping them.
    func setWatchRegion(_ region: String?) {
        guard region?.uppercased() != watchRegion else { return }
        save(Change.watchRegion(region))
    }

    /// Migrate pre-SVC-2 bare ids on first run after the upgrade, by writing them as picks.
    ///
    /// The legacy ids carried no country — they meant "in whatever region I was in" — so they are re-keyed
    /// to the *effective* region, device fallback included. Reading `watchRegionKey` directly would drop every
    /// pick made by the majority who never opened Settings › Region, since the key is only written when the
    /// setting is changed away from the device default. With no region at all there is nothing to key them to,
    /// and a pick with no country cannot be served (the addon catalogs require one), so those are dropped
    /// rather than written as shelves that could never load.
    private static func migrateLegacyServiceIDs(_ defaults: UserDefaults) {
        guard defaults.object(forKey: myServicePicksKey) == nil else { return }
        let legacy = defaults.array(forKey: myServiceIDsKey) as? [Int] ?? []
        guard !legacy.isEmpty, let region = effectiveWatchRegion(defaults) else { return }
        let migrated = ServicePick.migrating(legacyIDs: legacy, region: region)
        ProfilePreferenceStorage.apply(Change.servicePicks(migrated), to: defaults)
    }

    func toggleService(_ pick: ServicePick) {
        var updated = myServicePicks
        if updated.contains(pick) { updated.remove(pick) } else { updated.insert(pick) }
        setMyServicePicks(updated)
    }

    func setMyServicePicks(_ picks: Set<ServicePick>) { save(Change.servicePicks(picks)) }

    func isMyService(_ pick: ServicePick) -> Bool { myServicePicks.contains(pick) }

    /// Whether this provider is picked in ANY country — for country-blind callers such as a badge on a
    /// title. A shelf question must use the pick, not this.
    func isMyService(anyCountry serviceID: Int) -> Bool {
        myServicePicks.contains { $0.serviceID == serviceID }
    }

    /// Picks made outside `region` — what "Add from another country" has actually added.
    func foreignPicks(region: String?) -> Set<ServicePick> {
        guard let region, !region.isEmpty else { return myServicePicks }
        return myServicePicks.filter { $0.country != region }
    }

    /// Set the recency floor (nil = any year). Persisted; removing the key restores "show all years".
    func setMinReleaseYear(_ year: Int?) { save(Change.minimumReleaseYear(year)) }

    func setPreferredSubtitleLanguage(_ code: String?) {
        applySubtitlePreference(code.map(SubtitlePreferenceChoice.language) ?? .off)
    }

    func setInterfaceLanguage(_ language: InterfaceLanguage) {
        guard let changes = try? Change.interfaceLanguage(language) else { return }
        save(changes)
    }

    func resetPreferredSubtitleLanguage() {
        applySubtitlePreference(.automatic)
    }

    private func applySubtitlePreference(_ choice: SubtitlePreferenceChoice) {
        guard let changes = try? Change.subtitlePreference(choice) else { return }
        save(changes)
    }

    func setMaxSubtitlesPerLanguage(_ count: Int) { save(Change.maxSubtitlesPerLanguage(max(0, count))) }

    func setPreferredAudioLanguage(_ code: String?) {
        guard preferredAudioLanguage != code else { return }
        save(Change.preferredAudioLanguage(code))
    }

    func toggleShownSubtitleLanguage(_ code: String) {
        var updated = shownSubtitleLanguages
        if updated.contains(code) { updated.remove(code) } else { updated.insert(code) }
        save(Change.shownSubtitleLanguages(updated))
    }

    func isShownSubtitleLanguage(_ code: String) -> Bool { shownSubtitleLanguages.contains(code) }

    /// Whether a track's language passes the subtitle-language filter. Empty allow-list = all.
    func subtitleLanguageAllowed(_ rawCode: String) -> Bool {
        shownSubtitleLanguages.isEmpty || shownSubtitleLanguages.contains(LanguageCatalog.canonical(rawCode))
    }

    func setAutoSkipSegments(_ enabled: Bool) { save(Change.autoSkipSegments(enabled)) }

    func setAutoplayTrailers(_ enabled: Bool) { save(Change.autoplayTrailers(enabled)) }

    func isExcluded(_ genreID: Int) -> Bool { excludedGenreIDs.contains(genreID) }
    func isExcludedLanguage(_ code: String) -> Bool { excludedLanguages.contains(code) }

    func toggleGenre(_ genreID: Int) {
        var updated = excludedGenreIDs
        if updated.contains(genreID) { updated.remove(genreID) } else { updated.insert(genreID) }
        save(Change.excludedGenreIDs(updated))
    }

    func toggleLanguage(_ code: String) {
        var updated = excludedLanguages
        if updated.contains(code) { updated.remove(code) } else { updated.insert(code) }
        save(Change.excludedLanguages(updated))
    }

    /// A title is hidden if an excluded genre/language matches. A movie confirmed to have no stream is NOT
    /// hidden: availability is for discovery, so its card fades instead (see `PosterCard`) and results never empty out.
    /// `ignoringMissingPoster` keeps a title whose poster has not been fetched yet — search shows its results
    /// before the posters arrive, and applies the rule once they have.
    func isHidden(_ item: MediaItem, ignoringYearFloor: Bool = false,
                  ignoringMissingPoster: Bool = false) -> Bool {
        // Adult, no-poster, genre, language, anime and the recency floor are the shared DenKit rules; the person/
        // filmography page is the one place that shows everything and so doesn't filter.
        let content = ContentDiscoveryPreferences(
            excludedGenreIDs: excludedGenreIDs, excludedLanguages: excludedLanguages,
            hideAnime: hideAnime, minimumReleaseYear: minReleaseYear
        )
        return content.hides(item, ignoringYearFloor: ignoringYearFloor, ignoringMissingPoster: ignoringMissingPoster)
    }

    /// A genre, language or anime filter is on, so a title whose genres and language are not yet known cannot
    /// be judged.
    var filtersByContent: Bool { !excludedGenreIDs.isEmpty || !excludedLanguages.isEmpty || hideAnime }

    /// Drop hidden titles from a list (used by every discovery surface — Home, Browse,
    /// Search, and a detail's related rows). The person page deliberately doesn't call this.
    /// `ignoringYearFloor` keeps older titles — a title's own franchise/collection is shown whole, not holed
    /// by the recency floor.
    func visible(_ items: [MediaItem], ignoringYearFloor: Bool = false) -> [MediaItem] {
        items.filter { !isHidden($0, ignoringYearFloor: ignoringYearFloor) }
    }
}
