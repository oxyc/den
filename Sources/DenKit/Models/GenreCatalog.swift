import Foundation

/// The fixed TMDB genre id→name maps (TMDB's `/genre/{movie,tv}/list`, which almost
/// never changes), bundled so genre names + the Explore chips work offline and without
/// an extra request. Used to label personalized "Because you watch …" rows and the
/// Explore category chips.
public enum GenreCatalog {
    public static let movie: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime",
        99: "Documentary", 18: "Drama", 10751: "Family", 14: "Fantasy", 36: "History",
        27: "Horror", 10402: "Music", 9648: "Mystery", 10749: "Romance",
        878: "Science Fiction", 10770: "TV Movie", 53: "Thriller", 10752: "War", 37: "Western",
    ]
    public static let tv: [Int: String] = [
        10759: "Action & Adventure", 16: "Animation", 35: "Comedy", 80: "Crime",
        99: "Documentary", 18: "Drama", 10751: "Family", 10762: "Kids", 9648: "Mystery",
        10763: "News", 10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap",
        10767: "Talk", 10768: "War & Politics", 37: "Western",
    ]

    /// Genre name for an id within a media type (nil for `.person`/unknown).
    public static func name(_ id: Int, _ mediaType: MediaType) -> String? {
        switch mediaType {
        case .movie: return movie[id]
        case .tv: return tv[id]
        case .person: return nil
        }
    }

    /// The tmdb genre id for a genre name within a media type — the reverse of `name(_:_:)`. Used to map the
    /// taxonomy index's primary-genre *label* (a string, e.g. "Crime") back to a tmdb id (DT-E). nil if unknown.
    public static func id(named name: String, _ mediaType: MediaType) -> Int? {
        let table: [Int: String]
        switch mediaType {
        case .movie: table = movie
        case .tv: table = tv
        case .person: return nil
        }
        return table.first(where: { $0.value == name })?.key
    }

    /// Curated Explore chips per media type (id + name), in a sensible browse order.
    public static func exploreChips(_ mediaType: MediaType) -> [Genre] {
        let order: [Int]
        switch mediaType {
        case .movie: order = [28, 35, 18, 27, 878, 10749, 53, 12, 16, 80, 14, 9648, 99]
        case .tv: order = [10759, 35, 18, 80, 10765, 16, 9648, 99, 10764, 10751]
        case .person: order = []
        }
        return order.compactMap { id in name(id, mediaType).map { Genre(id: id, name: $0) } }
    }

    // Closest cross-type genre matches for genres that have NO shared id between movie & TV (TMDB splits some
    // differently: movie Action/Adventure ↔ TV "Action & Adventure"; movie Sci-Fi + Fantasy + Horror ↔ TV
    // "Sci-Fi & Fantasy"). Shared ids (Comedy, Drama, Crime, Animation, Family, Mystery, Documentary, Western)
    // are handled directly by `equivalent` and aren't listed here.
    private static let movieToTV: [Int: Int] = [
        28: 10759,    // Action → Action & Adventure
        12: 10759,    // Adventure → Action & Adventure
        14: 10765,    // Fantasy → Sci-Fi & Fantasy
        878: 10765,   // Science Fiction → Sci-Fi & Fantasy
        27: 10765,    // Horror → Sci-Fi & Fantasy (no TV horror genre; supernatural lives here)
        53: 9648,     // Thriller → Mystery
        36: 99,       // History → Documentary
        10749: 18,    // Romance → Drama
        10402: 10764, // Music → Reality
        10752: 10768, // War → War & Politics
        10770: 18,    // TV Movie → Drama
    ]
    private static let tvToMovie: [Int: Int] = [
        10759: 28,    // Action & Adventure → Action
        10762: 10751, // Kids → Family
        10763: 99,    // News → Documentary
        10764: 99,    // Reality → Documentary
        10765: 878,   // Sci-Fi & Fantasy → Science Fiction
        10766: 10749, // Soap → Romance
        10767: 99,    // Talk → Documentary
        10768: 10752, // War & Politics → War
    ]

    /// The closest genre id in `to` for a genre `id` from `to`'s opposite type — so toggling Movies⇄Series keeps
    /// you on a related category instead of dropping to 0 results. Shared ids pass through; otherwise the curated
    /// map above applies; `nil` when there's genuinely no sensible match.
    public static func equivalent(_ id: Int, from: MediaType, to: MediaType) -> Int? {
        guard from != to else { return id }
        let target = (to == .tv) ? tv : (to == .movie ? movie : [:])
        if target[id] != nil { return id }   // shared id (Comedy/Drama/Crime/Animation/Family/Mystery/Doc/Western)
        switch (from, to) {
        case (.movie, .tv): return movieToTV[id]
        case (.tv, .movie): return tvToMovie[id]
        default: return nil
        }
    }
}
