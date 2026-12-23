import Foundation

/// A locale-neutral shelf heading that can cross Atlas, cache, and app boundaries.
/// `id` is the identity, `arguments` are verbatim content values, and `fallback` is canonical English for
/// older clients. Localized output is deliberately never persisted.
public struct ShelfHeading: Codable, Hashable, Sendable {
    public enum Argument: Codable, Hashable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
        case string(String)
        case integer(Int64)

        public init(stringLiteral value: String) { self = .string(value) }
        public init(integerLiteral value: Int64) { self = .integer(value) }
        public var text: String {
            switch self { case .string(let value): value; case .integer(let value): String(value) }
        }

        public init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { self = .string(string); return }
            self = .integer(try value.decode(Int64.self))
        }

        public func encode(to encoder: any Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self { case .string(let string): try value.encode(string); case .integer(let int): try value.encode(int) }
        }
    }

    public let id: String
    public let args: [String: Argument]
    public let fallback: String
    public var arguments: [String: String] { args.mapValues(\.text) }

    public init(id: String, arguments: [String: String] = [:], fallback: String) {
        self.id = id
        // `[:]` is one shared empty storage; `mapValues` allocates a new one per heading, even for no arguments. A
        // SwiftUI view holding a heading made in a parent's `body` (`.fixed(...)`) is compared field by field by
        // storage, so each fresh allocation read as a change and redrew the view — whenever the allocator happened
        // not to reuse the last heading's address, which made Home's rails redraw on unrelated writes at random.
        self.args = arguments.isEmpty ? [:] : arguments.mapValues(Argument.string)
        self.fallback = fallback
    }

    public init(id: String, args: [String: Argument], fallback: String) {
        self.id = id; self.args = args; self.fallback = fallback
    }

    private enum CodingKeys: String, CodingKey { case id, args, arguments, fallback }

    /// `CodingKeys` deliberately recognizes the rollout alias, but a container keyed by that enum hides unknown
    /// members. Inspect the untrusted object's complete key set first so native accepts the same exact shapes as the
    /// shared web/TV validator and cannot silently interpret a future wire version as v1.
    private struct WireKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: any Decoder) throws {
        if let legacy = try? decoder.singleValueContainer().decode(String.self) {
            guard !legacy.isEmpty, legacy.unicodeScalars.count <= 1024 else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "invalid legacy heading"))
            }
            id = "den.legacy"; args = [:]; fallback = legacy
            return
        }
        let wireKeys = try decoder.container(keyedBy: WireKey.self).allKeys
        let canonical = wireKeys.count == 3 && wireKeys.allSatisfy {
            $0.stringValue == CodingKeys.id.rawValue || $0.stringValue == CodingKeys.args.rawValue
                || $0.stringValue == CodingKeys.fallback.rawValue
        }
        let rollout = wireKeys.count == 3 && wireKeys.allSatisfy {
            $0.stringValue == CodingKeys.id.rawValue || $0.stringValue == CodingKeys.arguments.rawValue
                || $0.stringValue == CodingKeys.fallback.rawValue
        }
        guard canonical || rollout else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "invalid semantic heading fields"))
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        args = try values.decode([String: Argument].self, forKey: canonical ? .args : .arguments)
        fallback = try values.decode(String.self, forKey: .fallback)
        guard Self.validName(id, limit: 128), !fallback.isEmpty, fallback.unicodeScalars.count <= 1024,
              args.count <= 16,
              args.allSatisfy({ key, value in
                  Self.validName(key, limit: 64) && {
                      switch value {
                      case .string(let text): text.unicodeScalars.count <= 512
                      case .integer(let int): (-9_007_199_254_740_991...9_007_199_254_740_991).contains(int)
                      }
                  }()
              }) else { throw DecodingError.dataCorruptedError(forKey: .id, in: values,
                                                               debugDescription: "invalid semantic heading") }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(args, forKey: .args)
        try values.encode(fallback, forKey: .fallback)
    }

    public static func fixed(_ id: String, _ fallback: String) -> Self {
        Self(id: id, fallback: fallback)
    }

    public static func verbatim(_ value: String) -> Self {
        Self(id: "den.verbatim", arguments: ["value": value], fallback: value)
    }

    public static func becauseWatched(_ title: String) -> Self {
        Self(id: "recommendation.because_watched", arguments: ["title": title],
             fallback: "Because you watched \(title)")
    }

    public static func becauseWatchlisted(_ title: String) -> Self {
        Self(id: "recommendation.because_watchlisted", arguments: ["title": title],
             fallback: "Because you added \(title) to your Watchlist")
    }

    public static func becauseGenre(_ genre: String) -> Self {
        Self(id: "recommendation.because_genre", arguments: ["genre": genre],
             fallback: "Because you watch \(genre)")
    }

    public static func person(_ relation: String, name: String, watchedTitle: String? = nil) -> Self {
        var arguments = ["name": name]
        if let watchedTitle { arguments["watched_title"] = watchedTitle }
        let lead = switch relation {
        case "created_by": "Created by"
        case "written_by": "Written by"
        case "starring": "Starring"
        default: "More from"
        }
        let fallback = watchedTitle.map { "\(lead) \(name) — because you watched \($0)" } ?? "\(lead) \(name)"
        return Self(id: "person.\(relation)", arguments: arguments, fallback: fallback)
    }

    public static func category(_ kind: String, label: String, mediaType: MediaType,
                                value: String? = nil, namesMediaType: Bool = false,
                                fallback: String) -> Self {
        var arguments = ["label": label, "media_type": mediaType.rawValue]
        if let value { arguments["value"] = value }
        if namesMediaType { arguments["names_media_type"] = "true" }
        return Self(id: "category.\(kind)", arguments: arguments, fallback: fallback)
    }

    private static func validName(_ value: String, limit: Int) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= limit, (97...122).contains(bytes[0]) else { return false }
        var previousWasSeparator = false
        for byte in bytes {
            let isAlphaNumeric = (97...122).contains(byte) || (48...57).contains(byte)
            let isSeparator = byte == 46 || byte == 95 || byte == 45
            guard isAlphaNumeric || isSeparator, !(isSeparator && previousWasSeparator) else { return false }
            previousWasSeparator = isSeparator
        }
        return !previousWasSeparator
    }
}

public extension ShelfHeading {
    private static let mainLocalizedBundles: [String: Bundle] = Dictionary(
        uniqueKeysWithValues: ["es", "sv"].compactMap { language in
            Bundle.main.path(forResource: language, ofType: "lproj")
                .flatMap(Bundle.init(path:))
                .map { (language, $0) }
        }
    )

    /// Resolves through the host app's bundled catalog. English and unknown IDs return `fallback` without a
    /// bundle lookup; arguments are content values and are never translated.
    func localized(locale: Locale, bundle: Bundle = .main) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        guard language != "en" else { return fallback }
        let localizedBundle = bundle.bundleURL == Bundle.main.bundleURL
            ? Self.mainLocalizedBundles[language] ?? bundle
            : bundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        let text = ShelfHeadingLocalizer(heading: self, locale: locale, bundle: localizedBundle)
        if let key = Self.fixedLocalizationKeys[id] { return text.string(key) }
        if id.hasPrefix("atlas.taxonomy.") { return text.string(fallback) }
        return text.personal() ?? text.catalog() ?? fallback
    }

    private static let fixedLocalizationKeys = [
        "shelf.continue_watching": "Continue Watching", "shelf.watchlist": "Watchlist",
        "shelf.your_watchlist": "Your Watchlist", "shelf.trending_week": "Trending This Week",
        "shelf.trending_movies_week": "Trending Movies This Week",
        "shelf.trending_series_week": "Trending Series This Week", "shelf.new_releases": "New Releases",
        "shelf.top_rated_movies": "Top Rated Movies", "shelf.top_rated_series": "Top Rated Series",
        "shelf.upcoming": "Upcoming", "shelf.coming_soon": "Coming Soon",
        "shelf.you_might_also_like": "You Might Also Like", "shelf.other_versions": "Other Versions",
        "shelf.more_like_this": "More Like This", "shelf.more_in_this_world": "More in This World",
        "shelf.coming_up": "Coming Up", "shelf.from_follows": "From Titles You Follow",
    ]
}

/// Formats one heading against a language's bundle. `personal` covers the recommendation and person headings and
/// `catalog` the Atlas, external and category ones; each answers nil for an id it does not own.
private struct ShelfHeadingLocalizer {
    let heading: ShelfHeading
    let locale: Locale
    let bundle: Bundle

    var id: String { heading.id }
    var fallback: String { heading.fallback }

    func argument(_ key: String) -> String? { heading.args[key]?.text }

    func string(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    func format(_ key: String, _ values: any CVarArg...) -> String {
        String(format: string(key), locale: locale, arguments: values)
    }

    func withMediaType(_ value: String) -> String {
        guard argument("names_media_type") == "true", let mediaType = argument("media_type") else { return value }
        return format(mediaType == "tv" ? "%@ Series" : "%@ Movies", value)
    }

    /// A present, non-empty argument.
    func nonEmpty(_ key: String) -> String? {
        argument(key).flatMap { $0.isEmpty ? nil : $0 }
    }

    func personal() -> String? {
        switch id {
        case "recommendation.because_watched":
            return nonEmpty("title").map { format("Because you watched %@", $0) } ?? fallback
        case "recommendation.because_watchlisted":
            return nonEmpty("title").map { format("Because you added %@ to your Watchlist", $0) } ?? fallback
        case "recommendation.because_genre":
            return nonEmpty("genre").map { format("Because you watch %@", string($0)) } ?? fallback
        case "person.more_from", "person.starring": return moreFromOrStarring()
        case "person.created_by":
            return nonEmpty("name").map { format("Created by %@", $0) } ?? fallback
        case "person.written_by":
            return nonEmpty("name").map { format("Written by %@", $0) } ?? fallback
        default: return nil
        }
    }

    private func moreFromOrStarring() -> String {
        guard let name = nonEmpty("name") else { return fallback }
        let starring = id == "person.starring"
        guard let watched = nonEmpty("watched_title") else {
            return format(starring ? "Starring %@" : "More from %@", name)
        }
        return format(starring ? "Starring %@ — because you watched %@"
                      : "More from %@ — because you watched %@", name, watched)
    }

    func catalog() -> String? {
        switch id {
        case "external.with_media_type":
            guard let mediaType = argument("media_type"), let label = nonEmpty("label") else { return fallback }
            return format(mediaType == "tv" ? "%@ Series" : "%@ Movies", label)
        case "atlas.catalog.trending_everywhere": return withMediaType(string("Trending Everywhere"))
        case "atlas.catalog.leaving_soon": return withMediaType(string("Leaving Soon"))
        case "atlas.catalog.popular_on", "atlas.catalog.new_on", "atlas.catalog.coming_to": return serviceCatalog()
        default: return category()
        }
    }

    private func serviceCatalog() -> String {
        guard let service = nonEmpty("service") else { return fallback }
        let elided = argument("elides_service") == "true"
        switch id {
        case "atlas.catalog.popular_on":
            return withMediaType(elided ? midPhrase(string("Popular")) : format("Popular on %@", service))
        case "atlas.catalog.new_on":
            return withMediaType(elided ? midPhrase(string("New")) : format("New on %@", service))
        default:
            return withMediaType(elided ? midPhrase(string("Coming")) : format("Coming to %@", service))
        }
    }

    /// The catalog capitalizes these words for a standalone heading; Spanish continues "Películas de …" with them, so
    /// the composed form starts lower-case.
    private func midPhrase(_ value: String) -> String {
        guard locale.language.languageCode?.identifier == "es", argument("names_media_type") == "true" else {
            return value
        }
        return value.prefix(1).lowercased() + value.dropFirst()
    }

    private func category() -> String? {
        switch id {
        case "category.service_sort": return string(fallback)
        case "category.genre", "category.recipe": return genreOrRecipe()
        case "category.decade": return decade()
        case "category.country": return country()
        case "category.taxonomy", "category.plot", "category.acclaimed":
            return nonEmpty("label").map { string($0) } ?? fallback
        default: return nil
        }
    }

    private func genreOrRecipe() -> String {
        guard let rawLabel = nonEmpty("label") else { return fallback }
        let label = string(rawLabel)
        guard argument("names_media_type") == "true", let mediaType = argument("media_type") else { return label }
        return format(mediaType == "tv" ? "%@ Series" : "%@ Movies", label)
    }

    private func decade() -> String {
        guard let mediaType = argument("media_type"),
              let value = argument("value") ?? argument("label"), !value.isEmpty else { return fallback }
        return format(mediaType == "tv" ? "%@s Series" : "%@s Movies", value)
    }

    private func country() -> String {
        guard let mediaType = argument("media_type"), let code = nonEmpty("value") else { return fallback }
        let country = locale.localizedString(forRegionCode: code) ?? code
        return format(mediaType == "tv" ? "Series from %@" : "Movies from %@", country)
    }
}
