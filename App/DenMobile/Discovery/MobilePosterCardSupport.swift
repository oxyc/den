import DenKit
import DenLibraryClient
import Nuke
import SwiftUI

/// Acquires exact-title state only once SwiftUI mounts this local subtree, shares its one record with every card
/// affordance, and retires it with that mounted generation rather than retaining browsing history in the model.
struct MobileMountedTitleRecord<Content: View>: View {
    let identifier: MediaIdentifier
    let library: LibraryModel
    @ViewBuilder let content: (LibraryRecord?) -> Content
    @State private var observer = LibraryTitleObserver()

    var body: some View {
        content(observer.record(for: identifier, in: library))
            .onDisappear { observer.retire() }
    }
}

extension MobilePosterCard {
    static func posterURL(_ item: MediaItem, width: CGFloat?, displayScale: CGFloat) -> URL? {
        let size = width.map {
            DenImagePipeline.railPosterSize(displayWidth: $0, displayScale: displayScale)
        } ?? DenImagePipeline.posterSize(displayWidth: nil, displayScale: displayScale)
        return TMDBImage().poster(item.posterPath, size)
    }

    static func posterRequest(_ item: MediaItem, width: CGFloat?, displayScale: CGFloat) -> ImageRequest? {
        guard let url = posterURL(item, width: width, displayScale: displayScale) else { return nil }
        // The TMDB rendition was already selected like `srcset` for this exact rendered pixel width. Running it
        // through CoreGraphics again saves little or no memory (w500 -> ~468 px on a 3x phone) but the measured
        // resize bursts consumed 70+ ms and produced the trace's worst 133 ms hitch. Let the compositor perform
        // that small final scale, exactly as the browser does, and keep prefetch/view requests byte-identical.
        return ImageRequest(url: url)
    }
}
