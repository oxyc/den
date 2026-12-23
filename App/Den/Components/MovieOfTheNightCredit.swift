/// The Movie of the Night source credit. den-atlas builds each service's Top 10, "New on", "Leaving" and "Coming to"
/// rows from Movie of the Night's Streaming Availability API, and ranks the billboard with those charts.
///
/// Its terms (github.com/movieofthenight/streaming-availability-api, TERMS.md §4) require an app showing the data to
/// state that *"the streaming availability information is provided by Streaming Availability API by Movie of the
/// Night"* with a link to movieofthenight.com/about/api, on a page its users can see. A TV can't follow a link, so
/// the address is spelled out in the text.
///
/// `Self.text` is that full statement. About and Terms show it through `SourceCredits` — den-atlas's own
/// `denAttribution`, or the same wording as atlas's fallback while its manifest isn't loaded. Surfaces showing the data
/// carry the shorter caption through `JustWatchCredit(withMovieOfTheNight: true)`, so the styling stays in one view.
enum MovieOfTheNightCredit {
    /// The required statement, without trailing punctuation, so callers can place it in a list or alone.
    static let text = "Streaming availability information is provided by Streaming Availability API by "
        + "Movie of the Night (movieofthenight.com/about/api)"
}
