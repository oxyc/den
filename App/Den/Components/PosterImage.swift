import Nuke
import NukeUI
import SwiftUI

/// A poster/backdrop image with a graceful placeholder, backed by **Nuke**
/// (off-main downsample + decode, shared memory/disk cache; CC-15 / V2-29).
/// Right-sizing happens at the call site via `TMDBImage` (w185/w342, never original).
struct PosterImage: View {
    /// Shared corner radius so portrait posters + landscape stills round identically.
    static let cornerRadius: CGFloat = 12

    let url: URL?
    var title: String = ""
    var aspect: CGFloat = 2.0 / 3.0   // poster ratio; e.g. 16/9 for a landscape still/backdrop
    var cornerRadius: CGFloat = PosterImage.cornerRadius
    /// Display width in points. Supplying it lets Nuke decode directly to the card's pixel dimensions instead of
    /// retaining TMDB's larger source bitmap.
    var targetWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let url {
                    LazyImage(request: request(url)) { state in
                        if let image = state.image {
                            image.resizable().scaledToFill()
                        } else {
                            placeholder(labelled: Self.labelsPlaceholder(hasArtwork: true, failed: state.error != nil))
                        }
                    }
                } else {
                    placeholder(labelled: Self.labelsPlaceholder(hasArtwork: false, failed: false))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    private func request(_ url: URL) -> ImageRequest {
        guard let targetWidth else { return ImageRequest(url: url) }
        return ImageRequest(url: url, processors: [ImageProcessors.Resize(width: targetWidth)])
    }

    /// Whether the placeholder names the title: only where there is no artwork to wait for (none, or it failed).
    /// A poster still loading shows the bare box. Its card prints the title underneath, so a labelled loading
    /// box showed every title twice until the images arrived, which read as duplicate titles on a slow row.
    static func labelsPlaceholder(hasArtwork: Bool, failed: Bool) -> Bool {
        !hasArtwork || failed
    }

    private func placeholder(labelled: Bool) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            // Purely a stand-in for missing artwork — "film" carries no information a VoiceOver user needs,
            // and the hosting card already speaks the title.
            Image(systemName: "film")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            if labelled, !title.isEmpty {
                Text(title)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }
}
