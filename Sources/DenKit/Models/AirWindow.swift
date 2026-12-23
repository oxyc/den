import Foundation

/// Whether an episode is worth asking the source addons for, judged from its TMDB air date.
///
/// TMDB's air date is the broadcaster's slot, and a streaming service often releases the same episode a
/// few days earlier — so releases exist while TMDB still says "airs Sunday". An episode up to
/// `nearDays` calendar days ahead is therefore treated as possibly out: it resolves like an aired one,
/// and only an empty answer falls back to "Airs <date>". Further out, nothing is asked at all.
public enum AirWindow: Equatable, Sendable {
    /// Aired (today or earlier), or no air date known.
    case aired
    /// Due within `nearDays` days: resolve, and say when it airs only if nothing is found.
    case near(Date)
    /// Further out than that: don't ask the addons.
    case upcoming(Date)

    /// How far ahead, in calendar days, an air date still counts as possibly released.
    public static let nearDays = 7

    /// Days are counted between calendar dates, not as 24-hour spans: the air date is a date-only TMDB
    /// value parsed at midnight UTC, so its day is read in UTC, while "today" is the viewer's own date.
    /// An hour-based comparison would move the boundary by the viewer's UTC offset.
    public static func of(airDate: Date?, now: Date = Date(), timeZone: TimeZone = .current) -> AirWindow {
        guard let airDate else { return .aired }
        let days = daysUntil(airDate, now: now, timeZone: timeZone)
        if days <= 0 { return .aired }
        return days <= nearDays ? .near(airDate) : .upcoming(airDate)
    }

    /// Whether a title's release day is still ahead of the viewer's own calendar day: the "not out yet" test
    /// behind the poster's release badge and the decision not to ask the addons about an unreleased film. The
    /// same day count as `of(airDate:)`, with no near-air grace.
    public static func isFutureRelease(_ releaseDate: Date, now: Date = Date(),
                                       timeZone: TimeZone = .current) -> Bool {
        daysUntil(releaseDate, now: now, timeZone: timeZone) > 0
    }

    /// Whether the addons are asked for this episode's sources.
    public var resolves: Bool {
        if case .upcoming = self { return false }
        return true
    }

    /// The air date to tell the viewer about when nothing is found; nil once aired.
    public var airsOn: Date? {
        switch self {
        case .aired: nil
        case .near(let date), .upcoming(let date): date
        }
    }

    /// "Airs Nov 1, 2026" — what a not-yet-aired episode says in place of a source, in the viewer's language.
    public static func airsNotice(_ date: Date) -> String {
        ReleaseNotice.airs(date).text()
    }

    static func daysUntil(_ airDate: Date, now: Date, timeZone: TimeZone) -> Int {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        var local = utc
        local.timeZone = timeZone
        let airDay = utc.dateComponents([.year, .month, .day], from: airDate)
        let today = local.dateComponents([.year, .month, .day], from: now)
        guard let air = utc.date(from: airDay), let start = utc.date(from: today) else { return 0 }
        return utc.dateComponents([.day], from: start, to: air).day ?? 0
    }
}

public extension Episode {
    /// This episode's place relative to its air date — the one rule every play/resolve/download path uses. The
    /// date is den-atlas's where the episode came through `SeriesAiring.applied`, else TMDB's.
    func airWindow(now: Date = Date(), timeZone: TimeZone = .current) -> AirWindow {
        AirWindow.of(airDate: airDate, now: now, timeZone: timeZone)
    }

    /// What the episode list says of an episode not out yet; nil once it is.
    func releaseNotice(now: Date = Date(), timeZone: TimeZone = .current) -> ReleaseNotice? {
        guard let airDate, AirWindow.daysUntil(airDate, now: now, timeZone: timeZone) > 0 else { return nil }
        if let release { return .out(airDate, service: release.service) }
        return .airs(airDate)
    }
}

/// The rows of one season's episode list.
public enum EpisodeListing {
    /// The episodes the viewer's library knows in `season` (aired, or synced from another device), then every listed
    /// episode of it not out yet, in order. The library only knows aired episodes, so the episode that says
    /// "Out Fri 6 Nov on Paramount+" has to come from the listing.
    public static func coords(season: Int, known: [EpisodeCoord], listed: [Episode], now: Date = Date(),
                              timeZone: TimeZone = .current) -> [EpisodeCoord] {
        let upcoming = listed
            .filter { $0.seasonNumber == season && $0.releaseNotice(now: now, timeZone: timeZone) != nil }
            .map { EpisodeCoord(season: $0.seasonNumber, episode: $0.episodeNumber) }
        let coords = Set(known.filter { $0.season == season } + upcoming)
        return coords.sorted { $0.episode < $1.episode }
    }
}

/// When an episode not out yet comes out.
public enum ReleaseNotice: Equatable, Sendable {
    /// den-atlas's date, the day the service releases it: "Out Fri 6 Nov on Paramount+".
    case out(Date, service: String?)
    /// TMDB's broadcast date only: "Airs Nov 1, 2026".
    case airs(Date)

    /// "Fri 6 Nov" in `locale`'s order. The date is a calendar day at midnight UTC, so it is read in UTC: in the
    /// viewer's zone a viewer west of Greenwich would see the day before.
    public static func day(_ date: Date, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar,
                                     timeZone: .gmt)
        return date.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
    }

    /// "Out Fri 6 Nov on Paramount+", "Out Fri 6 Nov", or "Airs Nov 1, 2026", in `locale`'s language from the host
    /// app's catalog (as `ShelfHeading` resolves its headings).
    public func text(locale: Locale = .current, bundle: Bundle = .main) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        let localized = language == "en" ? nil
            : bundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:))
        func format(_ key: String, _ values: any CVarArg...) -> String {
            let template = localized?.localizedString(forKey: key, value: key, table: "Localizable") ?? key
            return String(format: template, locale: locale, arguments: values)
        }
        switch self {
        case .out(let date, let service?):
            return format("Out %@ on %@", Self.day(date, locale: locale), service)
        case .out(let date, nil):
            return format("Out %@", Self.day(date, locale: locale))
        case .airs(let date):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar,
                                         timeZone: .gmt)
            return format("Airs %@", date.formatted(style.month(.abbreviated).day().year()))
        }
    }
}
