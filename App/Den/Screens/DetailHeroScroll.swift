import SwiftUI

/// The detail hero's live vertical scroll offset. @Observable so the `SlidingBackdrop` re-renders on scroll
/// in isolation — the ScrollView that writes it never reads `.y`, so scrolling doesn't re-render the page.
@Observable final class HeroScrollModel {
    var y: CGFloat = 0
}

/// Holds the hero backdrop/trailer BEHIND the ScrollView and offsets it by the live scroll position, so it
/// slides up with the hero (the old in-scroll feel) while staying out of the scroll's focus path — a playing
/// trailer inside the ScrollView otherwise re-seats focus and scrolls the page down on landing.
struct SlidingBackdrop<Content: View>: View {
    let scroll: HeroScrollModel
    @ViewBuilder var content: Content
    var body: some View {
        content.offset(y: -scroll.y)
    }
}
