import Foundation

/// Resolves a title to **external subtitle tracks** from configured addons (e.g.
/// OpenSubtitles): IMDb-bridge the id (IDResolver) → fan out `/subtitles` across addons
/// → gather. Mirrors `AddonResolver`. Returns `[]` for `noIMDb` / a series without an
/// episode. A failing addon contributes nothing rather than failing resolution.
public struct SubtitleResolver: Sendable {
    private let addons: [AddonClient]
    private let idResolver: IDResolver

    public init(addons: [AddonClient], idResolver: IDResolver) {
        self.addons = addons
        self.idResolver = idResolver
    }

    /// `videoHash`/`videoSize`/`filename` describe the playing file so a ranking addon can hash-match
    /// and judge release fit; all optional (a title browsed before playback has none).
    public func resolve(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                        videoHash: String? = nil, videoSize: Int? = nil,
                        filename: String? = nil) async -> [AddonSubtitle] {
        let resolution: IDResolution
        if id.mediaType == .movie {
            resolution = (try? await idResolver.resolveMovie(id)) ?? .noIMDb
        } else if let season, let episode {
            resolution = (try? await idResolver.resolveEpisode(seriesID: id, season: season, episode: episode)) ?? .noIMDb
        } else {
            // A series with no episode cannot be addressed: the addon protocol asks for `tt…:S:E`. Said out
            // loud because a silent empty here is indistinguishable from "this episode has no subtitles",
            // and that is exactly how every episode went subtitle-less without a single line in the log.
            DenLog.shared.subtitle(.warning, .lookupFailed(.missingEpisodeCoordinates))
            return []
        }
        guard case .resolved(let streamID) = resolution else {
            DenLog.shared.subtitle(.info, .lookupFailed(.identifierUnavailable))
            return []
        }

        // In the order the addons are installed, not the order they happen to answer: the player takes the
        // first match in the viewer's language, so arrival order made the pick change from play to play.
        // The same file offered twice (two addons, or one addon listing it twice) is kept once.
        let byAddon = await withTaskGroup(of: (Int, [AddonSubtitle]).self) { group in
            for (index, addon) in addons.enumerated() {
                group.addTask {
                    do {
                        return (index, try await addon.subtitles(type: streamID.mediaType, id: streamID.stremioID,
                                                                 videoHash: videoHash, videoSize: videoSize,
                                                                 filename: filename))
                    } catch {
                        // One addon failing must not fail the lookup — but it must not vanish either.
                        DenLog.shared.subtitle(.warning, .lookupFailed(.addonFailed))
                        return (index, [])
                    }
                }
            }
            var collected: [Int: [AddonSubtitle]] = [:]
            for await (index, subs) in group { collected[index] = subs }
            return collected
        }
        var seen = Set<URL>()
        return addons.indices.flatMap { byAddon[$0] ?? [] }.filter { seen.insert($0.url).inserted }
    }
}
