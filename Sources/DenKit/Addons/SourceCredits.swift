import Foundation

/// The credits a Den client shows in About and Terms (den-spec `wire/attribution-v1`): its own sources first, then
/// each installed addon's `denAttribution` in the order the addons are listed, a statement repeated by two sources
/// shown once.
public enum SourceCredits {
    /// TMDB's required notice, in the wording its terms give (no address spelled into it).
    public static let tmdb = Attribution(
        text: "This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.")
    /// The discovery dataset den-atlas serves is derived from Wikipedia article text, so this credit stands with no
    /// addon installed. Worded exactly as den-atlas words it, so atlas's copy collapses into this one.
    static let wikipedia = Attribution(
        text: "Discovery data (subgenres, moods, and \u{201C}more like this\u{201D}) is derived from Wikipedia article "
            + "text, used under CC BY-SA 4.0 and modified.",
        link: "CC BY-SA 4.0", url: "https://creativecommons.org/licenses/by-sa/4.0")
    /// The client reads TMDB's `watch/providers` itself, which is JustWatch data.
    static let justWatch = Attribution(text: "Streaming availability by JustWatch.",
                                       link: "JustWatch", url: "https://www.justwatch.com")
    /// den-atlas builds each service's Top 10, "New on", "Leaving" and "Coming to" rows from Movie of the Night's
    /// Streaming Availability API. Its terms (TERMS.md §4) require this statement with a link to
    /// movieofthenight.com/about/api on a page users can see; `Attribution.displayText` spells the address out.
    static let movieOfTheNight = Attribution(
        text: "Streaming availability information is provided by Streaming Availability API by Movie of the Night.",
        link: "Streaming Availability API by Movie of the Night", url: "https://www.movieofthenight.com/about/api")
    static let omdb = Attribution(text: "Ratings by OMDb, licensed CC BY-NC 4.0.", link: "OMDb", url: "https://www.omdbapi.com")
    /// doesthedogdie's API terms (§6) require this exact phrase wherever their data shows.
    static let doesTheDogDie = Attribution(text: "Content warnings: Powered by DoesTheDogDie.com",
                                           link: "Powered by DoesTheDogDie.com", url: "https://www.doesthedogdie.com")
    /// Intro/recap/outro skip segments come from SkipDB, whose data is ODbL 1.0 and asks for attribution
    /// (https://skipdb.tv/license).
    static let skipDB = Attribution(text: "Skip segments from SkipDB (ODbL 1.0)",
                                    link: "SkipDB (ODbL 1.0)", url: "https://skipdb.tv/license")
    /// The episode release dates den-atlas answers `/airing` with are TVmaze's schedule, licensed CC BY-SA 4.0,
    /// whose attribution names TVmaze with a link wherever the data is credited.
    public static let tvmaze = Attribution(text: "TV schedule data from TVmaze.", link: "TVmaze",
                                           url: "https://www.tvmaze.com")

    /// What den-atlas credits, standing in for it while its manifest hasn't loaded, can't be reached, or carries no
    /// `denAttribution` (an atlas from before the field). A manifest is atlas when it supports `.dataset`.
    static let atlasFallback = [wikipedia, movieOfTheNight, justWatch]

    /// - Parameter addons: every installed addon in list order — its manifest, or nil while it hasn't loaded or
    ///   couldn't be reached. An unloaded addon may be den-atlas, so it stands in with atlas's credits rather than
    ///   none: the list never drops a required credit while manifests load or an addon is down.
    ///
    /// OMDb and DoesTheDogDie are credited whatever the keys: den-edge shows the ratings and warnings it keeps to
    /// every device, and the skip segments it keeps come from SkipDB. TVmaze is credited by the client because the
    /// client shows its dates, whichever atlas build answered.
    public static func list(addons: [AddonManifest?]) -> [Attribution] {
        var credits = [tmdb, wikipedia, justWatch, omdb, doesTheDogDie, skipDB, tvmaze]
        for addon in addons {
            guard let addon else {
                credits += atlasFallback
                continue
            }
            credits += addon.attributions.isEmpty && addon.supports(.dataset) ? atlasFallback : addon.attributions
        }
        var seen = Set<String>()
        return credits.filter { seen.insert($0.text).inserted }
    }
}
