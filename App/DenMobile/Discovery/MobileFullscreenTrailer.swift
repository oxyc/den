import AVKit
import SwiftUI

/// Keeps Den's dismiss affordance in the same transient fullscreen chrome as AVKit's controls. It lives on the
/// opposite edge from AVKit's audio/subtitle controls and follows their idle behavior instead of remaining as a
/// permanent floating button over the video.
struct MobileFullscreenTrailer: View {
    let trailer: MobileTrailerCandidatePlayer
    let onClose: () -> Void
    let onDismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chromeVisible = true
    @State private var hideChromeTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: trailer.player)
                .ignoresSafeArea()
                .simultaneousGesture(TapGesture().onEnded { revealChrome() })
            if chromeVisible {
                LinearGradient(
                    colors: [.black.opacity(0.58), .clear], startPoint: .top, endPoint: .bottom
                )
                .frame(height: 110)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .bold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.denGlassCircle)
                .padding(.leading, 18)
                .padding(.top, 12)
                .accessibilityLabel("Close trailer")
                .accessibilityIdentifier("mobile_trailer_close")
                .transition(.opacity)
            }
        }
        .onAppear { revealChrome() }
        .onDisappear {
            hideChromeTask?.cancel()
            onDismiss()
        }
    }

    private func revealChrome() {
        hideChromeTask?.cancel()
        if !chromeVisible {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { chromeVisible = true }
        }
        hideChromeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { chromeVisible = false }
        }
    }
}
