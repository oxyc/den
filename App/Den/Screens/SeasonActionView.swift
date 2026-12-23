import DenKit
import SwiftUI

/// What a season picker was opened to do.
enum SeasonAction: String, Identifiable {
    case markSeen, download
    var id: String { rawValue }
}

/// Pick a season to mark watched, or to download.
///
/// These were two buttons beside the season tabs, and on tvOS that was unusable: selection follows focus
/// across the tab strip, so moving right to reach either button re-opened a different season on the way — and
/// the buttons acted on whichever season was open. You could not aim them. Asking here makes the target an
/// explicit choice instead of a side effect of how focus travelled.
///
/// A full-screen cover rather than a `.sheet`, for the reason `StreamSelectionView` already documents: a sheet
/// is a rounded card that clips the row highlights.
struct SeasonActionView: View {
    let action: SeasonAction
    /// Regular seasons, in display order. Specials are excluded by the caller — every count in the app skips
    /// season 0, so marking it could never be reflected, and downloading it is not what "a season" means here.
    let seasons: [Season]
    /// Seasons whose aired episodes are all watched, so Seen shows what is already done rather than asking blind.
    let watched: Set<Int>
    /// The chosen season, or nil for "All seasons" (Seen only).
    let onPick: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Int?

    /// The id "All seasons" focuses on. Not a season number, and never one: seasons here are all > 0.
    private static let all = -1

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            ScrollView {
                // Eager, not lazy: `defaultFocus` has to land on a row that may sit below the fold, and a lazy
                // container would not have realized it yet.
                VStack(spacing: 8) {
                    Text(action == .markSeen ? "Mark watched" : "Download")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 8)
                    if action == .markSeen {
                        // "Whole series" rather than "All seasons": the distinction being drawn is the show
                        // versus one of its seasons, and it reads more clearly against "Season 1" below it.
                        row(label: "Whole series", season: nil,
                            done: !seasons.isEmpty && seasons.allSatisfy { watched.contains($0.seasonNumber) })
                    }
                    ForEach(seasons) { season in
                        row(label: season.name, season: season.seasonNumber,
                            done: action == .markSeen && watched.contains(season.seasonNumber))
                    }
                }
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
            }
        }
        .defaultFocus($focused, action == .markSeen ? Self.all : (seasons.first?.seasonNumber ?? Self.all))
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("season_action_view")
    }

    @ViewBuilder
    private func row(label: String, season: Int?, done: Bool) -> some View {
        Button {
            onPick(season)
            dismiss()
        } label: {
            HStack {
                Text(label)
                Spacer()
                // `.isSelected` already announces it; the glyph is decoration. `.primary` so it inverts with
                // the row text on the focus highlight rather than washing out.
                if done { Image(systemName: "checkmark").foregroundStyle(.primary).accessibilityHidden(true) }
            }
        }
        .buttonStyle(.bordered)
        .focused($focused, equals: season ?? Self.all)
        .accessibilityAddTraits(done ? [.isSelected] : [])
        .accessibilityIdentifier("season_action_\(season.map(String.init) ?? "all")")
    }
}
