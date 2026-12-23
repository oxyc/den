import SwiftUI

/// A thin, always-visible progress bar (the system `ProgressView` reads too faint over artwork). Shared by
/// the season episode rows and the Continue Watching cards, which each drew this same capsule pair.
struct ProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white).frame(width: geo.size.width * min(1, max(0, value)))
            }
        }
    }
}
