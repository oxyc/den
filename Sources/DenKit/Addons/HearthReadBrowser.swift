import Foundation

/// Browsing configured add-on catalogs through Hearth `read-resources-v1`, the same for Apple TV and iPhone: which
/// add-ons each base offers, the shelves their catalogs open on, a catalog page, a title's metadata, and a video's
/// sources. The apps keep their own state and presentation; this is the reading.
public struct HearthReadBrowser: Sendable {
    /// One catalog's opening page.
    public struct Shelf: Sendable, Equatable {
        public let id: String
        public let baseURL: URL
        public let addon: HearthReadAddon
        public let catalog: HearthReadCatalog
        public let arguments: [String: HearthReadArgumentValue]
        public let items: [HearthReadCatalogItem]
    }

    /// What `discover` found across every base.
    public struct Discovery: Sendable {
        public let addons: [(baseURL: URL, addon: HearthReadAddon)]
        public let shelves: [Shelf]
        /// Some base refused this client as too old.
        public let updateRequired: Bool
    }

    public let product: HearthPlaybackProduct
    public let http: any HTTPClient
    public let context: HearthReadProjectionContext

    public init(product: HearthPlaybackProduct, http: any HTTPClient, context: HearthReadProjectionContext) {
        self.product = product
        self.http = http
        self.context = context
    }

    private func client(_ baseURL: URL) -> HearthReadClient {
        HearthReadClient(http: http, baseURL: baseURL, product: product, context: context)
    }

    /// Every base's add-ons, and a shelf for each catalog that opens without a required extra and has items. Bases
    /// and catalogs are asked at once; the answer keeps base, add-on and catalog order. A base that fails is left out.
    public func discover(bases: [URL]) async -> Discovery {
        let perBase = await addons(bases: bases)
        var addons: [(baseURL: URL, addon: HearthReadAddon)] = []
        var work: [CatalogWork] = []
        for base in perBase {
            for addon in base.addons {
                addons.append((baseURL: base.baseURL, addon: addon))
                for catalog in addon.catalogs where !catalog.hasMissingRequiredExtras(in: catalog.initialArguments) {
                    work.append(CatalogWork(baseURL: base.baseURL, addon: addon, catalog: catalog))
                }
            }
        }
        return Discovery(addons: addons, shelves: await shelves(work),
                         updateRequired: perBase.contains(where: \.updateRequired))
    }

    private struct BaseAddons: Sendable {
        let index: Int
        let baseURL: URL
        let addons: [HearthReadAddon]
        let updateRequired: Bool
    }

    private struct CatalogWork: Sendable {
        let baseURL: URL
        let addon: HearthReadAddon
        let catalog: HearthReadCatalog
    }

    private func addons(bases: [URL]) async -> [BaseAddons] {
        await withTaskGroup(of: BaseAddons.self) { group in
            for (index, baseURL) in bases.enumerated() {
                group.addTask {
                    do {
                        let found = try await client(baseURL).addons()
                        return BaseAddons(index: index, baseURL: baseURL, addons: found, updateRequired: false)
                    } catch HearthReadClientError.updateRequired {
                        return BaseAddons(index: index, baseURL: baseURL, addons: [], updateRequired: true)
                    } catch {
                        return BaseAddons(index: index, baseURL: baseURL, addons: [], updateRequired: false)
                    }
                }
            }
            var collected: [BaseAddons] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.index < $1.index }
        }
    }

    private func shelves(_ work: [CatalogWork]) async -> [Shelf] {
        await withTaskGroup(of: (Int, Shelf?).self) { group in
            for (index, entry) in work.enumerated() {
                group.addTask {
                    let arguments = entry.catalog.initialArguments
                    let items = (try? await client(entry.baseURL).catalog(
                        authority: entry.addon.authority, catalog: entry.catalog, arguments: arguments
                    )) ?? []
                    guard !items.isEmpty else { return (index, nil) }
                    return (index, Shelf(
                        id: "\(entry.baseURL.absoluteString):\(entry.addon.authority):\(entry.catalog.id)",
                        baseURL: entry.baseURL, addon: entry.addon, catalog: entry.catalog,
                        arguments: arguments, items: items
                    ))
                }
            }
            var collected: [(Int, Shelf)] = []
            for await (index, shelf) in group {
                if let shelf { collected.append((index, shelf)) }
            }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    public func catalog(
        baseURL: URL, addon: HearthReadAddon, catalog: HearthReadCatalog,
        arguments: [String: HearthReadArgumentValue]
    ) async throws -> [HearthReadCatalogItem] {
        try await client(baseURL).catalog(authority: addon.authority, catalog: catalog, arguments: arguments)
    }

    public func metadata(baseURL: URL, identity: AddonContentIdentity) async throws -> HearthReadMetadata {
        try await client(baseURL).metadata(identity: identity)
    }

    /// A video's sources and subtitles, asked together. The answer from `/sources` wins when it offers anything;
    /// otherwise the sources the video's own metadata carried.
    public func playback(
        baseURL: URL, video: HearthReadVideo
    ) async -> (answer: HearthReadSourceAnswer?, subtitles: [HearthReadSubtitleTrack]) {
        let client = client(baseURL)
        async let fetchedSources = try? client.sources(video: video.identity)
        async let fetchedSubtitles = try? client.subtitles(video: video.identity)
        let (sources, subtitles) = await (fetchedSources, fetchedSubtitles)
        let inline: HearthReadSourceAnswer? = video.sources.map {
            HearthReadSourceAnswer(sources: $0, externalActions: video.externalActions, contentRef: video.contentRef)
        }
        let resolved: HearthReadSourceAnswer?
        if let sources, !sources.sources.isEmpty || !sources.externalActions.isEmpty {
            resolved = sources
        } else {
            resolved = inline
        }
        return (resolved, subtitles ?? [])
    }
}
