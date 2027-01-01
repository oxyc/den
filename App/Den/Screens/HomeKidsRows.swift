import DenKit
import SwiftUI

/// One reviewed row as a Kid's Home draws it, with the loader it pages through. The loader is made once: a filter row's
/// keeps its place between pages.
struct HomeKidsShelf: Identifiable {
    let row: KidsHomeRow
    let pages: @Sendable (Int) async throws -> [MediaItem]
    var id: String { row.id }
}

/// A Kid profile's Home: the reviewed rows den-atlas keeps for children, as Den Web draws them, in place of every
/// general discovery row. atlas applies the Kid's age limit and approvals to each row it answers.
extension HomeModel {
    /// Read the reviewed list. Where atlas keeps none, Home is the Kid's own rows alone; where it can't be reached the
    /// page says so and offers Retry. Neither is ever filled with general shelves.
    func loadKidsHome(_ atlas: () async -> AtlasIndex?) async {
        state = .loading
        drawSavedWhenDecoded {}   // Continue Watching only
        async let libraryRefresh: Void = library.refresh()
        do {
            guard let atlas = await atlas() else { throw AtlasPresentationError.unavailable }
            let rows = try await atlas.kidsHome()
            await libraryRefresh   // its titles order the rows
            kidsShelves = KidsHomeRow.ranked(rows, for: personalizationRecords())
                .map { HomeKidsShelf(row: $0, pages: $0.pages(from: atlas)) }
            hasLoaded = true
            settle()
            reportLaunch(.content)
            await continueTask?.value
            reportLaunch(.settled)
        } catch {
            DenLog.shared.warning(.addon, "kids home failed: \(DenLog.errorClass(error))")
            state = .failed(DenErrorCopy.listPageMessage(for: AtlasPresentationError.unavailable))
        }
    }

    /// The billboard's titles: the leading rows' own, never the shared ranking.
    func kidsBillboard() async throws -> [MediaItem] {
        guard let atlas = await kidsAtlas?() else { throw AtlasPresentationError.unavailable }
        return try await KidsHomeRow.billboard(kidsShelves.map(\.row), atlas: atlas,
                                               owned: Set(personalizationRecords().map(\.id)))
    }
}

/// The billboard over a Kid's reviewed rows.
struct HomeKidsHero: View {
    let model: HomeModel
    @Environment(AppModel.self) private var app

    var body: some View {
        FeaturedHero(images: app.images, load: { try await model.kidsBillboard() }, surfaceKey: "home-kids",
                     maxItems: 40, newEpisode: app.newEpisodes.first)
            .equatable()
            .task { app.releaseFeaturedSurfaces(prefix: "home", keeping: "home-kids") }
    }
}
