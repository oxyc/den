import DenKit
import SwiftUI

/// Home's chrome: which row the billboard is drawn from, and the skeleton shown while the spine loads. Split
/// out of `HomeView.swift` to keep that file under the length limit; both are self-contained and touch nothing
/// on the view but their arguments.
extension HomeView {
    /// The row the billboard consumes (and which is therefore not repeated as a shelf below).
    ///
    /// Chosen by ID with an explicit fallback, never by position. It used to be `rows.first`, which is a
    /// personalized row for anyone with taste data and `trending` only at cold start — so the comment
    /// claiming "the first row (Trending) becomes the featured hero" was true for new users only, and
    /// Trending quietly became an ordinary shelf for everyone else. A positional hero re-breaks every time
    /// the row list changes; this states the intent instead.
    static func heroRow(from rows: [MediaRow]) -> MediaRow? {
        // A personalized row is the best hero when one exists — it's the most specific thing Den knows.
        if let personalized = rows.first(where: { $0.id.hasPrefix("byw-") || $0.id == "you-might-also-like" }) {
            return personalized
        }
        return rows.first { $0.id == "trending" } ?? rows.first { $0.id == "new-releases" } ?? rows.first
    }

    /// Row skeleton while Home's core rows load — the eventual layout (titled poster strips), so the tab
    /// reads as "content loading" with its chrome up rather than a bare spinner.
    var homeSkeleton: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 40) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(.white.opacity(0.08)).frame(width: 260, height: 26).padding(.leading, 8)
                        HStack(spacing: 40) {
                            ForEach(0..<6, id: \.self) { _ in
                                PosterSkeleton(width: 220, height: 330)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
            .padding(.vertical, 40)
        }
        .accessibilityHidden(true)
    }
}
