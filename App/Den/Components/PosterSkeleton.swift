import SwiftUI

/// A poster-shaped placeholder shown while a row/grid loads (Home + Search skeletons). The grid/row
/// layout around it intentionally differs; this is just the shared cell.
struct PosterSkeleton: View {
    var width: CGFloat
    var height: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.07)).frame(width: width, height: height)
    }
}
