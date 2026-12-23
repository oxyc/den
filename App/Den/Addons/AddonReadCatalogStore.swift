import DenKit
import Foundation
import Observation

struct AddonCatalogRoute: Hashable {
    let baseURL: URL
    let addon: HearthReadAddon
    let catalog: HearthReadCatalog
    var initialArguments: [String: HearthReadArgumentValue] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.baseURL == rhs.baseURL && lhs.addon.authority == rhs.addon.authority
            && lhs.catalog == rhs.catalog && lhs.initialArguments == rhs.initialArguments
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(baseURL)
        hasher.combine(addon.authority)
        hasher.combine(catalog)
        hasher.combine(initialArguments)
    }
}

struct AddonItemRoute: Hashable {
    let baseURL: URL
    let identity: AddonContentIdentity
    var requestedVideoID: String?
}

/// Discovers and browses provider-neutral configured addon catalogs via Hearth `read-resources-v1`.
@MainActor
@Observable
final class AddonReadCatalogStore {
    struct Shelf: Identifiable, Equatable {
        let id: String
        let baseURL: URL
        let addon: HearthReadAddon
        let catalog: HearthReadCatalog
        var arguments: [String: HearthReadArgumentValue]
        var items: [HearthReadCatalogItem]
        var isLoading: Bool
        var errorMessage: String?
    }

    private(set) var addons: [(baseURL: URL, addon: HearthReadAddon)] = []
    private(set) var shelves: [Shelf] = []
    private(set) var updateRequired = false
    private(set) var isLoading = false

    func refresh(
        bases: [URL],
        context: HearthReadProjectionContext,
        http: any HTTPClient
    ) async {
        guard !bases.isEmpty else {
            addons = []
            shelves = []
            updateRequired = false
            isLoading = false
            return
        }
        isLoading = true
        updateRequired = false
        let found = await HearthReadBrowser(product: .appleTV, http: http, context: context).discover(bases: bases)
        updateRequired = found.updateRequired
        addons = found.addons
        shelves = found.shelves.map {
            Shelf(id: $0.id, baseURL: $0.baseURL, addon: $0.addon, catalog: $0.catalog,
                  arguments: $0.arguments, items: $0.items, isLoading: false, errorMessage: nil)
        }
        isLoading = false
    }

    func fetchCatalog(
        route: AddonCatalogRoute,
        arguments: [String: HearthReadArgumentValue],
        context: HearthReadProjectionContext,
        http: any HTTPClient
    ) async throws -> [HearthReadCatalogItem] {
        try await HearthReadBrowser(product: .appleTV, http: http, context: context)
            .catalog(baseURL: route.baseURL, addon: route.addon, catalog: route.catalog, arguments: arguments)
    }

    func fetchMetadata(
        baseURL: URL,
        identity: AddonContentIdentity,
        context: HearthReadProjectionContext,
        http: any HTTPClient
    ) async throws -> HearthReadMetadata {
        try await HearthReadBrowser(product: .appleTV, http: http, context: context)
            .metadata(baseURL: baseURL, identity: identity)
    }

    func fetchPlayback(
        baseURL: URL,
        video: HearthReadVideo,
        context: HearthReadProjectionContext,
        http: any HTTPClient
    ) async -> (answer: HearthReadSourceAnswer?, subtitles: [HearthReadSubtitleTrack]) {
        await HearthReadBrowser(product: .appleTV, http: http, context: context)
            .playback(baseURL: baseURL, video: video)
    }

    /// Builds a tvOS `PlayRoute` for a non-TMDB addon video.
    ///
    /// Leaves `mediaID == nil` so tracker scrobblers never fire for non-TMDB identities,
    /// and carries `addonVideo` + `addonIsLive` for namespaced progress and receipt persistence.
    static func playRoute(
        baseURL: URL,
        metadata: HearthReadMetadata,
        video: HearthReadVideo,
        answer: HearthReadSourceAnswer,
        subtitles: [HearthReadSubtitleTrack] = [],
        selectedOptionID: String? = nil,
        resumeSeconds: TimeInterval = 0
    ) -> PlayRoute? {
        var playable = answer.playableSources(baseURL: baseURL)
        if let selectedOptionID,
           let index = playable.firstIndex(where: { $0.option.sourceOptionID == selectedOptionID }),
           index > 0 {
            let chosen = playable.remove(at: index)
            playable.insert(chosen, at: 0)
        }
        guard !playable.isEmpty else { return nil }
        var candidates: [URL] = []
        var sources: [URL: HearthPlaybackSource] = [:]
        var readiness: [URL: SourceListReadiness] = [:]
        var labels: [URL: String] = [:]
        for (offset, entry) in playable.enumerated() {
            guard let syntheticURL = URL(string: "https://addon.local/source/\(offset)") else { continue }
            candidates.append(syntheticURL)
            sources[syntheticURL] = entry.source
            readiness[syntheticURL] = entry.option.readiness
            labels[syntheticURL] = entry.option.displayTitle
        }
        guard !candidates.isEmpty else { return nil }
        let isLive = video.isLive || metadata.behavior.isLive
        let startAt = isLive ? 0 : max(0, resumeSeconds)
        var seenSubtitles = Set<String>()
        let combinedSubtitles = (subtitles + (playable.first?.option.subtitles ?? [])).filter { track in
            track.deliveryURL != nil && seenSubtitles.insert("\(track.id):\(track.deliveryURL!.absoluteString)").inserted
        }
        return PlayRoute(
            candidates: candidates,
            startAt: startAt,
            title: metadata.name,
            mediaID: nil,
            episodeTitle: video.title,
            episodeOverview: video.overview,
            streamLabels: labels,
            hearthPlaybackSources: sources,
            hearthPlaybackReadiness: readiness,
            hearthContinuityID: playable.first?.option.bingeGroup,
            addonVideo: video.identity,
            addonExternalIdentities: metadata.external,
            addonIsLive: isLive,
            addonSubtitles: combinedSubtitles
        )
    }
}
