import DenKit
import NukeUI
import SwiftUI

/// The detail hero's text block: poster on the left, title/meta/categories/overview on the right, shadowed
/// so it reads over the trailer or backdrop. Extracted from DetailView so that screen stays within its size
/// limits; the genre line is passed in already resolved (index-led primary genre).
struct DetailHeader: View {
    let detail: MediaDetail
    let posterURL: URL?
    let imdbRating: Double?
    var imdbVotes: Int?
    var rottenTomatoes: Int?
    var metacritic: Int?
    /// OMDb awards summary, shown as a quiet line under the facts when present.
    var awards: String?
    /// Which rating sources to show (Settings → Ratings). The star headline is the highest-priority
    /// enabled + available /10 source; the rest render as secondary chips.
    var enabledRatings: Set<RatingSource> = Set(RatingSource.allCases)
    /// Resolved streams for the title — drives the best-quality badge on the poster (movies; a series has
    /// no title-level streams, so it stays empty and per-episode quality shows on the episode stills).
    var streams: [RankedStream]?
    /// The viewer's audio-language preference, for the badge's dub demotion. The title's own language
    /// comes from `detail`; only this half has to be handed in. Without it the badge could advertise a 4K
    /// dub while the Download button beside it — which does pass both — fetched the 1080p original, the
    /// exact badge/action divergence `QualityBadge.bestStream` exists to prevent.
    var preferredAudioLanguage: String?
    let genreLine: String
    /// Builds the watch-provider logo URLs (TMDB image base).
    var images = TMDBImage()
    /// The title's iconic studios under atlas's names. A film's TMDB company names give way to them in the facts
    /// line; empty ⇒ the line is as it always was. Named only: the links to their pages sit below the fold, so
    /// nothing focusable sits above Play.
    var studios: [AtlasStudio] = []
    /// Original public-authority labels. Normalized ages are deliberately not rendered: those are a
    /// conservative filtering input, while viewers should see what each authority actually assigned.
    var maturityRatings: [AtlasMaturityRating] = []
    /// A series' standing from den-atlas's schedule: leads the facts row as "Ended" or "Returning".
    var airingStanding: SeriesAiring.Standing?
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .top, spacing: 40) {
            HeaderPoster(url: posterURL, title: detail.title, width: 280)
                .overlay(alignment: .bottomTrailing) {
                    QualityBadge(metadata: QualityBadge.best(streams,
                                                            original: detail.originalLanguage,
                                                            preferred: preferredAudioLanguage))
                        .padding(10)
                }
            VStack(alignment: .leading, spacing: 16) {
                Text(detail.title)
                    .font(.largeTitle.bold())
                    .accessibilityIdentifier("detail_title")
                    .accessibilityAddTraits(.isHeader)
                // Ratings on their own row (primary), then a quieter facts row, then genres — so the
                // ratings and the year/runtime facts read as separate bands instead of one crowded line.
                VStack(alignment: .leading, spacing: 8) {
                    // Ratings row: the ★ headline glued to its vote count, a wider gap, then the pills.
                    HStack(spacing: 14) {
                        if let score = starScore {
                            HStack(spacing: 8) {
                                // Highest-priority enabled + available /10 source (IMDb, else TMDB),
                                // lifted to primary so it's the one rating that pops.
                                RatingBadge(score: score, plain: true)
                                    .foregroundStyle(.primary)
                                    .accessibilityIdentifier("detail_rating")
                                    // The badge now speaks the score itself, so the value names only the
                                    // source — repeating the number here read it out twice.
                                    .accessibilityValue(starIsIMDb ? "IMDb" : "TMDB")
                                if let votes = ratingVotes {
                                    Text("(\(Self.compactCount(votes)))")
                                        .foregroundStyle(.tertiary)
                                        .accessibilityLabel("\(votes) votes")
                                }
                            }
                        }
                        // Every other enabled + available source as a small neutral pill.
                        ForEach(extraRatings, id: \.source) { rating in
                            RatingChip(source: rating.source, value: rating.value)
                        }
                    }
                    .font(.callout)
                    // Facts row (quieter): year · runtime · type · cert. Guard the leading dot so the row
                    // never starts with a stray separator.
                    HStack(spacing: 6) {
                        // Status leads only when it adds something (upcoming films / unaired series); a
                        // series' year range already conveys ended-vs-ongoing, a released movie's year
                        // conveys "released".
                        let parts = [statusLabel, yearText,
                                     detail.runtime.map { "\($0) min" },
                                     detail.identifier.mediaType.displayName].compactMap { $0 }
                        ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                            // No separator after an open-ended range ("2024–"); the trailing dash already
                            // reads as "onward", so a following bullet ("2024– · Series") looks off.
                            // Separators are visual only; VoiceOver would read each as "middle dot".
                            if index > 0, !parts[index - 1].hasSuffix("–") { Text("·").accessibilityHidden(true) }
                            Text(part)
                        }
                        // Age certification as a small outlined chip — a content fact, not a corner banner.
                        if let cert = detail.certification, !cert.isEmpty {
                            Text("·").accessibilityHidden(true)
                            Text(cert)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(lineWidth: 1).opacity(0.5))
                                .accessibilityLabel("Rated \(cert)")
                        }
                        // Where it streams in your region (TMDB / JustWatch) — small logos inline on the facts
                        // row, after the cert, so "on Netflix" reads at a glance without a whole extra band.
                        if !detail.watchProviders.isEmpty {
                            Text("·").accessibilityHidden(true)
                            ForEach(detail.watchProviders) { provider in
                                // Through Nuke (like every other image), so logos share the app's cache/prefetch.
                                LazyImage(url: images.logo(provider.logoPath, .w92)) { state in
                                    if let image = state.image {
                                        image.resizable().scaledToFit()
                                    } else {
                                        Text(provider.name).font(.caption2)
                                    }
                                }
                                .frame(width: 26, height: 26)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .accessibilityLabel("Streaming on \(provider.name)")
                            }
                            // Availability is JustWatch data (surfaced via TMDB), and TMDB's terms require it
                            // to be attributed to JustWatch on each item that shows it — not once in About.
                            Text("JustWatch")
                                .font(.caption2)
                                .accessibilityLabel("Availability data by JustWatch")
                        }
                    }
                    .font(.subheadline)
                    if !detail.genres.isEmpty {
                        Text(genreLine).font(.subheadline)
                    }
                }
                .foregroundStyle(.secondary)
                // Summary in the right column, with extra breathing room above it.
                if !detail.overview.isEmpty {
                    Text(detail.overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 1000, alignment: .leading)
                        // Wrap to as many lines as needed instead of compressing to one truncated line.
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                        .accessibilityIdentifier("detail_overview")
                }
                // Secondary facts (language · country · box office · studio) as one quiet, dimmed,
                // wrapping line — present but not prominent. Certification is the meta-row chip.
                if !factsLine.isEmpty {
                    Text(factsLine)
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 12)
                        .accessibilityIdentifier("detail_facts")
                }
                if !maturityRatings.isEmpty {
                    Label(AppLocalization.maturityLine(maturityRatings, locale: locale), systemImage: "shield.checkered")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                        .accessibilityIdentifier("detail_maturity_ratings")
                        .accessibilityLabel(AppLocalization.maturitySpoken(maturityRatings, locale: locale))
                }
                // Awards (OMDb) as a quiet trophy line, only when the title has any.
                if let awards, !awards.isEmpty {
                    Label(awards, systemImage: "trophy")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                        .accessibilityIdentifier("detail_awards")
                }
            }
            // Legibility comes from the hero scrim darkening the area behind the text; this is just a
            // whisper of edge definition for the brightest frames — not a heavy drop shadow.
            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
            Spacer()
        }
    }

    /// The year (movie) or year range (series): "2013–2016" when ended, "2024–" while still airing, a single
    /// "2013" for a one-year run — or, for a series that hasn't premièred yet, the exact "Airs 24 Sep 2026"
    /// rather than a bare open-ended year. nil when there's no start year at all (unannounced).
    private var yearText: String? {
        guard let start = detail.year else { return nil }
        guard detail.mediaType == .tv else { return String(start) }
        if let première = detail.releaseDate, première > Date() {   // not aired yet → the exact date
            return "Airs " + première.formatted(.dateTime.month(.abbreviated).day().year())
        }
        if !["Ended", "Canceled"].contains(detail.status ?? "") { return "\(start)–" }   // ongoing/returning
        if let end = detail.endYear, end != start { return "\(start)–\(end)" }
        return String(start)
    }

    /// Production status worth a word: an upcoming movie (In Production / Post-Production), or an unaired
    /// series (no year range yet). For an aired series the year range already shows ended-vs-ongoing, so
    /// nil there; a released movie's status is redundant with its year.
    private var statusLabel: String? {
        // TVmaze's word on a series, which the schedule comes from, says plainly whether more is coming.
        if detail.mediaType == .tv, let airingStanding {
            switch airingStanding {
            case .ended: return AppLocalization.string("Ended", locale: locale)
            case .returning: return AppLocalization.string("Returning", locale: locale)
            }
        }
        guard let status = detail.status, !status.isEmpty else { return nil }
        let friendly: String
        switch status {
        case "Post Production": friendly = "Post-Production"
        case "Returning Series": friendly = "Returning"
        default: friendly = status   // "In Production", "Ended", "Planned", "Canceled", …
        }
        if detail.mediaType == .movie { return status == "Released" ? nil : friendly }
        return yearText == nil ? friendly : nil   // series: only when unaired (no range)
    }

    /// IMDb is the headline when it's enabled and resolved; otherwise TMDB (when enabled + rated).
    private var starIsIMDb: Bool { enabledRatings.contains(.imdb) && imdbRating != nil }
    private var starIsTMDB: Bool { !starIsIMDb && enabledRatings.contains(.tmdb) && detail.voteAverage > 0 }

    /// The /10 score shown with the gold star, or nil when neither /10 source is enabled + available
    /// (then only RT/MC chips, if any, render).
    private var starScore: Double? {
        if starIsIMDb { return imdbRating }
        if starIsTMDB { return detail.voteAverage }
        return nil
    }

    /// The vote count matching the headline score: IMDb votes / TMDB count. nil when neither (no "(0)").
    private var ratingVotes: Int? {
        if starIsIMDb { return imdbVotes }
        if starIsTMDB { return detail.voteCount > 0 ? detail.voteCount : nil }
        return nil
    }

    /// A secondary rating pill's data.
    private struct ExtraRating: Hashable {
        let source: RatingSource
        let value: String
    }

    /// Secondary rating chips: everything enabled + available that isn't the headline — TMDB (when IMDb
    /// is the headline), Rotten Tomatoes (%), Metacritic (metascore). In priority order.
    private var extraRatings: [ExtraRating] {
        var out: [ExtraRating] = []
        if starIsIMDb, enabledRatings.contains(.tmdb), detail.voteAverage > 0 {
            out.append(ExtraRating(source: .tmdb, value: String(format: "%.1f", detail.voteAverage)))
        }
        if enabledRatings.contains(.rottenTomatoes), let rottenTomatoes {
            out.append(ExtraRating(source: .rottenTomatoes, value: "\(rottenTomatoes)%"))
        }
        if enabledRatings.contains(.metacritic), let metacritic {
            out.append(ExtraRating(source: .metacritic, value: "\(metacritic)"))
        }
        return out
    }

    /// Labeled facts shown below the overview — only what's known and non-duplicated (spoken languages
    /// only when they add to the original; network only for TV; budget/revenue only for movies).
    /// One dimmed, dot-separated line: language(s) · country · box office. Studio/network + certification
    /// live elsewhere (above Cast & Crew / the top-right badge), so this stays short.
    private var factsLine: String {
        var parts: [String] = []
        let original = detail.originalLanguage.flatMap { LanguageCatalog.name($0) }
        var langs: [String] = []
        if let original { langs.append(original) }
        for l in detail.spokenLanguages where !langs.contains(l) { langs.append(l) }
        if !langs.isEmpty { parts.append(langs.prefix(3).joined(separator: ", ")) }
        let countries = detail.productionCountries
            .map { $0 == "United States of America" ? "United States" : $0 }.prefix(2)
        if !countries.isEmpty { parts.append(countries.joined(separator: ", ")) }
        if let revenue = detail.revenue {
            parts.append("\(Self.money(revenue)) box office")
        } else if let budget = detail.budget {
            parts.append("\(Self.money(budget)) budget")
        }
        // Studio (movie) / network (TV) trails the money — production context in the same quiet line.
        if detail.mediaType == .tv, !detail.networks.isEmpty {
            parts.append(detail.networks.prefix(2).joined(separator: ", "))
        } else if !studios.isEmpty {
            parts.append(studios.prefix(2).map(\.name).joined(separator: ", "))
        } else if !detail.productionCompanies.isEmpty {
            parts.append(detail.productionCompanies.prefix(2).joined(separator: ", "))
        }
        return parts.joined(separator: "  ·  ")
    }

    /// 150_000_000 → "$150M", 2_800_000_000 → "$2.8B".
    static func money(_ n: Int) -> String {
        switch n {
        case 1_000_000_000...: return String(format: "$%.1fB", Double(n) / 1_000_000_000)
        case 1_000_000...: return "$\(n / 1_000_000)M"
        case 1_000...: return "$\(n / 1_000)K"
        default: return "$\(n)"
        }
    }

    /// 1_234_567 → "1.2M", 12_345 → "12K", 900 → "900".
    static func compactCount(_ n: Int) -> String {
        switch n {
        case 1_000_000...: return String(format: "%.1fM", Double(n) / 1_000_000)
        case 1_000...: return "\(n / 1_000)K"
        default: return "\(n)"
        }
    }
}
