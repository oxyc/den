import Nuke
import NukeUI
import SwiftUI

/// Shared Nuke-backed artwork used by Home and detail. The parent fixes its frame so an image response can never
/// change layout after it arrives.
struct MobileArtwork: View {
    let url: URL?
    let title: String
    var contentMode: ContentMode = .fill
    var targetSize: CGSize?
    @Environment(\.mobilePresentationActivity) private var presentationActivity

    var body: some View {
        Rectangle()
            .fill(MobileTheme.card)
            .overlay {
                // An inactive scene (app switcher, Control Centre) still shows artwork already in memory; only new
                // downloads wait for the scene to become active again.
                if let url, case let request = Self.request(url, targetSize: targetSize, contentMode: contentMode),
                   presentationActivity.allowsWork
                    || ImagePipeline.shared.cache.containsCachedImage(for: request, caches: .memory) {
                    LazyImage(request: request) { state in
                        if let image = state.image {
                            image.resizable().aspectRatio(contentMode: contentMode)
                        } else if state.error != nil {
                            placeholder
                        } else {
                            MobileArtworkSkeleton()
                        }
                    }
                } else {
                    placeholder
                }
            }
            .clipped()
    }

    static func request(_ url: URL, targetSize: CGSize?, contentMode: ContentMode) -> ImageRequest {
        guard let targetSize else { return ImageRequest(url: url) }
        return ImageRequest(url: url, processors: [
            ImageProcessors.Resize(size: targetSize, contentMode: contentMode == .fill ? .aspectFill : .aspectFit)
        ])
    }

    private var placeholder: some View {
        ZStack {
            MobileTheme.card
            Image(systemName: "film")
                .font(.title)
                .foregroundStyle(MobileTheme.muted)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

struct MobileArtworkSkeleton: View {
    var body: some View {
        MobileTheme.card
            .overlay(MobileTheme.line.opacity(0.32))
            .accessibilityLabel("Loading artwork")
    }
}
