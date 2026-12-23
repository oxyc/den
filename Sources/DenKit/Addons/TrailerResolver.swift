import Foundation

/// A resolved trailer (T3): a direct URL plays **inline** (App-Store-safe); a YouTube id
/// hands off to **Open-in-YouTube** (the floor).
public enum ResolvedTrailer: Sendable, Equatable {
    /// One or more direct trailer URLs, **best first**. The player plays the first and falls back to the
    /// next on a playback failure (den-reel returns alternates so a broken trailer isn't a dead end).
    case inline([URL])
    case youtube(String)
    /// Every provider that answered had no trailer for this title — a real, stable "no trailer".
    case none
    /// Nothing playable was found AND discovery did not finish (the id bridge failed, or a meta addon was
    /// unreachable), so the title may well have a trailer. Not "no trailer": surfaces offer a retry, and the
    /// answer is never cached.
    case unreachable
}

/// The failure categories a trailer surface can show — bounded, so no URL, host, signature or raw media error
/// reaches the UI, an accessibility label or a log through it.
public enum TrailerFailure: Sendable, Equatable {
    /// Discovery could not complete (see `ResolvedTrailer.unreachable`).
    case discovery
    /// A provider supplied candidates but none played on this device.
    case delivery
    /// The external YouTube hand-off could not be opened.
    case handoff
}

/// What a trailer surface shows for one title: nothing, a recoverable failure, or the trailer.
public enum TrailerSurfaceState: Sendable, Equatable {
    case none
    case failed(TrailerFailure)
    case ready

    /// One decision for every client. `resolved == nil` means discovery has not answered yet: the action stays
    /// as it is rather than flashing a failure (or vanishing) before the answer lands.
    public static func classify(resolved: ResolvedTrailer?, deliveryFailed: Bool, handoffFailed: Bool) -> Self {
        if resolved == .unreachable { return .failed(.discovery) }
        if deliveryFailed { return .failed(.delivery) }
        if handoffFailed { return .failed(.handoff) }
        if resolved == ResolvedTrailer.none { return .none }
        return .ready
    }
}

/// Resolves a title's trailer (T3), in precedence order:
/// 1. a **direct-URL** trailer from a user-added addon's `/meta` (Fusion
///    `links[].trailers`) → inline;
/// 2. an addon **ytId** (Stremio `trailers[].source`) → Open-in-YouTube;
/// 3. the **TMDB `/videos`** key (the floor) → Open-in-YouTube.
/// No addons + no key → `.none`.
public struct TrailerResolver: Sendable {
    private let addons: [AddonClient]
    private let idResolver: IDResolver
    private let routes: OriginRoutes

    /// `routes` places each direct URL at the address its service answers on from here. AVPlayer fetches a
    /// trailer itself, outside `RoutedHTTPClient`, and den-reel's link resolves against the install URL — a
    /// public name — so without this a trailer at home would go out to the public relay.
    public init(addons: [AddonClient], idResolver: IDResolver, routes: OriginRoutes = .shared) {
        self.addons = addons
        self.idResolver = idResolver
        self.routes = routes
    }

    public func resolve(_ id: MediaIdentifier, tmdbTrailerKey: String? = nil) async -> ResolvedTrailer {
        await answer(id, tmdbTrailerKey: tmdbTrailerKey).trailer
    }

    /// `resolve`, plus the YouTube id an inline answer falls back to when none of its candidates plays: the
    /// add-on's own id, else the TMDB key.
    public func answer(_ id: MediaIdentifier, tmdbTrailerKey: String? = nil) async -> TrailerAnswer {
        let tag = "\(id.mediaType.rawValue) tmdb:\(id.id.rawValue)"
        let bridge = await imdbID(id)
        var incomplete = bridge.failed
        if let imdb = bridge.id {
            let (metas, unanswered) = await gatherMeta(id: id, imdbID: imdb)
            incomplete = incomplete || unanswered > 0
            // All direct URLs, best-first, de-duplicated — the player falls back through them on failure.
            var seenURLs = Set<URL>()
            let directs = metas.flatMap(\.directTrailerURLs).map(routes.local).filter { seenURLs.insert($0).inserted }
            let addonYouTube = metas.flatMap(\.youtubeIDs).first
            if !directs.isEmpty {
                return TrailerAnswer(.inline(directs), youtubeFallback: addonYouTube ?? tmdbTrailerKey)
            }
            if let youtube = addonYouTube { return TrailerAnswer(.youtube(youtube)) }
            // imdb resolved + addon(s) reachable, but no trailer link for this title. Log the actual counts at
            // a persisted level (.warning) so a stale-cache / empty-response case is visible, not swallowed.
            DenLog.shared.warning(.addon,
                "trailer \(tag): imdb \(imdb.rawValue) ok, \(metas.count)/\(addons.count) meta(s) answered → "
                + "direct=\(metas.flatMap(\.directTrailerURLs).count) yt=\(metas.flatMap(\.youtubeIDs).count) → "
                + (tmdbTrailerKey == nil ? "none" : "TMDB YouTube fallback"))
        } else if tmdbTrailerKey == nil {
            DenLog.shared.warning(.addon, "trailer \(tag): no imdb id resolved and no TMDB trailer key → none")
        }
        if let key = tmdbTrailerKey { return TrailerAnswer(.youtube(key)) }
        return TrailerAnswer(incomplete ? .unreachable : .none)
    }

    /// `failed` is true only when the bridge threw: an id that simply does not resolve is a definite answer.
    private func imdbID(_ id: MediaIdentifier) async -> (id: IMDbID?, failed: Bool) {
        let resolution: IDResolution?
        do {
            if id.mediaType == .movie {
                resolution = try await idResolver.resolveMovie(id)
            } else {
                // Series-level meta uses the show's imdb id; season/episode are irrelevant for trailers.
                resolution = try await idResolver.resolveEpisode(seriesID: id, season: 1, episode: 1)
            }
        } catch {
            // Never swallow — a failed tmdb→imdb bridge (no key, TMDB error, circuit open) must be visible,
            // not silently reported as "no trailer".
            DenLog.shared.warning(.addon,
                "trailer id-bridge \(id.mediaType.rawValue) tmdb:\(id.id.rawValue): external_ids failed — \(DenLog.errorClass(error))")
            return (nil, true)
        }
        guard case .resolved(let streamID)? = resolution else { return (nil, false) }
        switch streamID {
        case .movie(let imdb): return (imdb, false)
        case .episode(let imdb, _, _): return (imdb, false)
        }
    }

    /// The metas that answered, and how many addons did not (unreachable, timed out, or an error other than a
    /// plain "I don't have this title" 404).
    private func gatherMeta(id: MediaIdentifier, imdbID: IMDbID) async -> (metas: [AddonMeta], unanswered: Int) {
        await withTaskGroup(of: (AddonMeta?, failed: Bool).self) { group in
            for addon in addons {
                group.addTask {
                    do {
                        let prepared = try await addon.preparedTrailerURLs(
                            type: id.mediaType, tmdbID: id.id, imdbID: imdbID
                        )
                        if !prepared.isEmpty {
                            return (AddonMeta(directTrailerURLs: prepared, youtubeIDs: []), false)
                        }
                        return (try await addon.meta(type: id.mediaType, tmdbID: id.id, imdbID: imdbID), false)
                    } catch AddonError.http(404) {
                        // Generic Stremio addons do not implement Reel's `/prepare`; retain their ordinary
                        // IMDb-only Stremio `/meta` route as the compatibility path.
                        do {
                            return (try await addon.meta(type: id.mediaType, id: imdbID.rawValue), false)
                        } catch AddonError.http(404) {
                            // Both routes say they do not know the title: a definite "no trailer here".
                            return (nil, false)
                        } catch {
                            DenLog.shared.warning(.addon,
                                "trailer meta \(id.mediaType.rawValue) tmdb:\(id.id.rawValue) + "
                                + "\(imdbID.rawValue): addon current + legacy /meta failed — \(DenLog.errorClass(error))")
                            return (nil, true)
                        }
                    } catch {
                        // Surface it — a swallowed addon-meta error (unreachable / timeout) is exactly what
                        // made a den-reel outage indistinguishable from "this title has no trailer".
                        DenLog.shared.warning(.addon,
                            "trailer meta \(id.mediaType.rawValue) tmdb:\(id.id.rawValue) + "
                            + "\(imdbID.rawValue): addon /meta failed — \(DenLog.errorClass(error))")
                        return (nil, true)
                    }
                }
            }
            var result: [AddonMeta] = []
            var unanswered = 0
            for await (meta, failed) in group {
                if let meta { result.append(meta) }
                if failed { unanswered += 1 }
            }
            return (result, unanswered)
        }
    }
}
