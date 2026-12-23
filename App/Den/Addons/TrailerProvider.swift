import DenKit
import Foundation

/// Production lookup, wrapped by DenKit's `TrailerCache`: fan out to the user's addons' `/meta` for a direct-URL
/// trailer, falling back to any addon ytId, then the TMDB key (Open-in-YouTube).
struct AddonTrailerProvider {
    let store: AddonStore
    let clients: AddonClientFactory
    let idSource: any ExternalIDSource
    let registry: AddonRegistry

    func answer(_ id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer {
        // Only addons that declare `meta` carry trailers — skip catalog/stream-only ones (Stremio model).
        let urls = await registry.trailerBaseURLs(await store.manifestURLs)
        let addons = urls.map { clients.trailers(base: $0) }
        let resolver = TrailerResolver(addons: addons, idResolver: IDResolver(source: idSource))
        let tag = "\(id.mediaType.rawValue) tmdb:\(id.id.rawValue)"
        let result = await resolver.answer(id, tmdbTrailerKey: tmdbKey)
        switch result.trailer {
        case .inline(let urls):
            DenLog.shared.info(.addon, "trailer \(tag) → inline (\(urls.count) candidate(s))")
        case .youtube:
            DenLog.shared.warning(.addon, "trailer \(tag) → youtube — NO inline from \(addons.count) meta addon(s)")
        case .none:
            // The precise reason (id-bridge failure / addon /meta failure / genuinely no trailer) is logged
            // by TrailerResolver at the point it happens — don't restate a guessed cause here.
            DenLog.shared.warning(.addon, "trailer \(tag) → NONE (\(addons.count) meta addon(s); see reason above)")
        case .unreachable:
            DenLog.shared.warning(.addon,
                "trailer \(tag) → UNREACHABLE (\(addons.count) meta addon(s); discovery incomplete, not cached)")
        }
        return result
    }
}

/// No-addons floor: just the TMDB key → Open-in-YouTube (or none).
struct FloorTrailerProvider: TrailerProviding {
    func resolve(_ id: MediaIdentifier, tmdbKey: String?) async -> ResolvedTrailer {
        tmdbKey.map(ResolvedTrailer.youtube) ?? .none
    }
}

/// `--uitesting`: returns an inline direct-URL (the bundled sample) so the inline-trailer path is
/// exercised deterministically without an external app — EXCEPT for `noTrailerID`, which resolves to
/// `.none` so a UI test can assert the Trailer button hides when a title has no trailer.
struct MockTrailerProvider: TrailerProviding {
    /// Deep-link `den://media/movie/404` gets no trailer; every other id gets the bundled sample.
    static let noTrailerID = 404
    func resolve(_ id: MediaIdentifier, tmdbKey: String?) async -> ResolvedTrailer {
        if id.id.rawValue == Self.noTrailerID { return .none }
        return SampleMedia.mp4.map { ResolvedTrailer.inline([$0]) } ?? .none
    }
}
