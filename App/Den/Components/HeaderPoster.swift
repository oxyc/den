import DenKit
import SwiftUI

/// The large showcase poster in a Detail / Person header (UI-04). One definition of the size +
/// corner radius, so the two headers can't drift (they were 280×420 vs 260×390 by hand). Height
/// follows `width / aspect`.
struct HeaderPoster: View {
    let url: URL?
    let title: String
    var width: CGFloat = 280
    var aspect: CGFloat = 2.0 / 3.0

    var body: some View {
        PosterImage(url: url, title: title, aspect: aspect, cornerRadius: 16)
            .frame(width: width, height: width / aspect)
            // Always shown beside the title or name it depicts, which VoiceOver already reads.
            .accessibilityHidden(true)
    }
}
