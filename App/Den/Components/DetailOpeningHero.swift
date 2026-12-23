import DenKit
import SwiftUI

/// A title page while its detail loads, drawn from the card it was opened from: the backdrop, poster and name the
/// loaded page will show in the same places, so opening a title goes artwork to artwork rather than through a
/// bare spinner. Nothing here can be acted on; Play and the rest arrive with the loaded page.
struct DetailOpeningHero: View {
    let item: MediaItem
    let images: TMDBImage
    @Environment(\.displayScale) private var displayScale
    @FocusState private var holdsFocus: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZStack {
                // The same requests the loaded hero makes, so the image is already in the cache when it takes over.
                let backdrop = images.backdrop(item.backdropPath,
                                               DenImagePipeline.heroBackdropSize(displayScale: displayScale))
                DetailBackdrop(url: backdrop ?? images.poster(item.posterPath, .w500),
                               isPortraitFallback: backdrop == nil, hero: true,
                               placeholder: backdrop != nil ? images.backdrop(item.backdropPath, .w1280) : nil)
                HeroScrim()
            }
            .ignoresSafeArea()
            HStack(alignment: .top, spacing: 40) {
                HeaderPoster(url: images.poster(item.posterPath, .w342), title: item.title, width: 280)
                VStack(alignment: .leading, spacing: 16) {
                    Text(item.title)
                        .font(.largeTitle.bold())
                    if let year = item.year {
                        Text(String(year))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ProgressView()
                }
                .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                Spacer()
            }
            .padding(.horizontal, 60)
            .padding(.bottom, 60)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .ignoresSafeArea()
        }
        // Holds focus while the page loads, so Menu pops back to the row instead of reaching the tab bar.
        .focusable()
        .focused($holdsFocus)
        .defaultFocus($holdsFocus, true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading \(item.title)")
    }
}

extension DetailView {
    /// The loading placeholder for a page opened from a card; nil shows the plain spinner.
    var openingHero: AnyView? {
        router.openedCard(for: identifier).map { AnyView(DetailOpeningHero(item: $0, images: app.images)) }
    }
}
