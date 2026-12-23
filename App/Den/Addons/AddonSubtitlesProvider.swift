import DenKit
import Foundation

/// The playing file's identity, so a ranking addon can pick the subtitle that fits *this* stream:
/// `url` (for computing the OSHash) and `filename` (the release title, for release-fit matching).
struct PlayingStream: Sendable {
    let url: URL?
    let filename: String?
    /// Stable release identity (info-hash, then filename, then URL), unlike a rotating scout ticket.
    let identity: String?
}

/// Resolves external subtitle tracks for a title across the user's configured addons
/// (e.g. OpenSubtitles). Mirrors `AddonSourcesProvider`; empty until an addon is added.
/// `season`/`episode` are required for a series: the addon protocol addresses an EPISODE, and
/// `MediaIdentifier` only carries the series. Omitting them resolved nothing at all — see `SubtitleResolver`.
protocol SubtitleProviding: Sendable {
    func subtitles(for id: MediaIdentifier, season: Int?, episode: Int?,
                   stream: PlayingStream?) async -> [AddonSubtitle]
}

struct EmptySubtitlesProvider: SubtitleProviding {
    func subtitles(for id: MediaIdentifier, season: Int?, episode: Int?,
                   stream: PlayingStream?) async -> [AddonSubtitle] { [] }
}

struct AddonSubtitlesProvider: SubtitleProviding {
    let store: AddonStore
    /// The subtitle-list queries go over its `subtitles` transport, cached (7d) — a search result is static enough.
    let clients: AddonClientFactory
    /// Raw (uncached) client for the OSHash range reads on the *stream* URL. Those are dynamic,
    /// time-limited debrid URLs and use `Range`/`206` — exactly what the URL-keyed cache must not touch
    /// (a cached partial would break the hash-match and pin a stream byte-range on disk). Pass the raw
    /// resilient client here, distinct from the cached subtitle-list transport.
    let hashHTTP: any HTTPClient
    let idSource: any ExternalIDSource
    let registry: AddonRegistry

    func subtitles(for id: MediaIdentifier, season: Int?, episode: Int?,
                   stream: PlayingStream?) async -> [AddonSubtitle] {
        // Only query addons that declare `subtitles` (Stremio routes by resource) — skip catalog/stream-only ones.
        let urls = await registry.urls(await store.manifestURLs, providing: "subtitles")
        guard !urls.isEmpty else {
            DenLog.shared.subtitle(.info, .lookupFailed(.noProvider))
            return []
        }

        // Best-effort OSHash of the playing file → the addon can hash-match (exact encode = in sync).
        // The filename (release title) lets it judge release fit when there's no hash match. Runs on the
        // RAW client — the stream URL is a volatile debrid link, never cache its byte-ranges.
        var videoHash: String?
        var videoSize: Int?
        if let streamURL = stream?.url, let (hash, size) = await OpenSubtitlesHash.compute(url: streamURL, http: hashHTTP) {
            videoHash = hash
            videoSize = size
        }

        let resolver = SubtitleResolver(addons: urls.map(clients.subtitles), idResolver: IDResolver(source: idSource))
        let subtitles = await resolver.resolve(id, season: season, episode: episode, videoHash: videoHash,
                                               videoSize: videoSize, filename: stream?.filename)
        // Logged whatever the count: an empty result is the failure that looks like "this release just has
        // no subtitles", and without a line for it there is nothing to tell those two apart afterwards.
        DenLog.shared.subtitle(.info, .lookupCompleted(
            subtitleCount: subtitles.count, addonCount: urls.count,
            hashMatchCount: subtitles.filter(\.hashMatch).count, hadVideoHash: videoHash != nil))
        return subtitles
    }
}
