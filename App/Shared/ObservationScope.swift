import SwiftUI

/// Builds `content` in a `body` of its own, so the observable values it reads redraw that part alone. Read straight
/// in a page's `body`, a value that lands late (a rating, a related row) redraws the whole page, every section of it.
struct ObservationScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
