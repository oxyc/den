import DenKit
import SwiftUI

/// The season selector + inline episodes, isolated as its own view so switching season re-renders
/// only this section — not the whole detail (header/actions/cast), which caused a visible blink.
struct SeasonsSection: View {
    let detail: MediaDetail
    /// The series' library watched flag — so "Mark Seen" reflects in the header even before any
    /// episode is individually watched (AUD-02).
    var libraryWatched = false
    /// The host screen's notice. Passed down so the episode list's "no source" reaches the detail page's
    /// toast, which sits OUTSIDE its ScrollView — overlaid on the list it scrolled away with the content.
    @Binding var notice: String?
    @Environment(AppModel.self) private var app
    /// The committed selected season — a non-optional `@State` seeded once in `init` so it always
    /// matches one segment of the Picker (select-on-focus moves it as focus crosses the segments).
    @State private var selectedSeason: Int

    init(detail: MediaDetail, libraryWatched: Bool = false, defaultSeason: Int? = nil,
         notice: Binding<String?>) {
        self.detail = detail
        self.libraryWatched = libraryWatched
        _notice = notice
        // Open on the season you last watched (Continue Watching), else the first.
        _selectedSeason = State(initialValue: defaultSeason ?? Self.ordered(detail.seasons).first?.seasonNumber ?? 1)
    }

    /// Specials (season 0) sort to the end, not the front.
    private static func ordered(_ seasons: [Season]) -> [Season] {
        seasons.sorted {
            ($0.seasonNumber == 0 ? Int.max : $0.seasonNumber) < ($1.seasonNumber == 0 ? Int.max : $1.seasonNumber)
        }
    }

    /// The seasons-header watched label (AUD-02): "All watched" when the library flag is set (a
    /// manual "Mark Seen") OR every episode is watched; the running count when partway; nil when
    /// nothing's watched.
    static func watchedLabel(_ state: SeriesWatchState, libraryWatched: Bool) -> String? {
        if libraryWatched || state.isComplete { return "All watched" }
        guard state.watchedCount > 0 else { return nil }
        return "\(state.watchedCount) of \(state.totalCount) watched"
    }

    /// Eyebrow above the Episodes heading — REAL season + episode totals. Excludes Season 0 (Specials):
    /// TMDB folds dozens of featurettes/recaps into a "Specials" season that otherwise inflates both counts
    /// (House of the Dragon read "4 seasons · 99 episodes" — it's 3 seasons of regular episodes).
    static func totalsLine(_ ordered: [Season]) -> String {
        let real = ordered.filter { $0.seasonNumber != 0 && $0.episodeCount > 0 }
        let s = real.count, e = real.reduce(0) { $0 + $1.episodeCount }
        return "\(s) season\(s == 1 ? "" : "s") · \(e) episode\(e == 1 ? "" : "s")"
    }

    var body: some View {
        let ordered = Self.ordered(detail.seasons)
        let state = SeriesProgress.state(seasons: detail.seasons, lastAired: detail.lastEpisodeToAir) { season, episode in
            app.episodeProgress.isWatched(series: detail.identifier, season: season, episode: episode)
        }
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                // Eyebrow: season + episode totals, above the heading.
                Text(Self.totalsLine(ordered))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("series_totals")
                HStack(alignment: .firstTextBaseline) {
                    Text("Episodes").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    if let label = Self.watchedLabel(state, libraryWatched: libraryWatched) {
                        Text(label)
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("series_watched_count")
                    }
                }
            }
            // Tabs alone. Download and Mark Watched moved to the actions row at the top of the page: selection
            // follows focus across this strip, so reaching a button beside it re-opened a different season on
            // the way, and those buttons acted on whichever season was open. They could not be aimed.
            seasonTabs(ordered)

            SeasonEpisodeList(seriesID: detail.identifier, season: selectedSeason,
                              seriesItem: detail.asItem, notice: $notice)
        }
        .frame(maxWidth: 1100, alignment: .leading)
    }

    @ViewBuilder
    private func seasonTabs(_ ordered: [Season]) -> some View {
        if ordered.count <= 6 {
            // Native segmented (Liquid Glass) for a handful of seasons — `.fixedSize()` makes it content-sized
            // so it doesn't stretch into giant segments, and it sits left-aligned with the heading.
            Picker("Season", selection: $selectedSeason) {
                ForEach(ordered) { season in Text(season.name).tag(season.seasonNumber) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("season_tabs")
        } else {
            // Many seasons → a horizontal pill strip that scrolls (a segmented control would overflow). Also
            // left-aligned (no leading inset) to line up with the heading.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(ordered) { season in
                        SeasonTab(name: season.name, selected: season.seasonNumber == selectedSeason,
                                  onFocus: { selectedSeason = season.seasonNumber },
                                  action: { selectedSeason = season.seasonNumber })
                    }
                }
                .padding(.vertical, 10)
            }
            .accessibilityIdentifier("season_tabs")
        }
    }

}

/// One season tab in the overflow strip. Selected = solid fill; selection follows focus (move onto a
/// tab → its season loads), matching the segmented feel without the fixed-width squeeze.
private struct SeasonTab: View {
    let name: String
    let selected: Bool
    let onFocus: () -> Void
    let action: () -> Void

    var body: some View {
        Button(name, action: action)
            .buttonStyle(SeasonTabStyle(selected: selected, onFocus: onFocus))
            .focusEffectDisabled()
            // The open season is shown by a fill alone; say it too.
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SeasonTabStyle: ButtonStyle {
    let selected: Bool
    let onFocus: () -> Void
    func makeBody(configuration: Configuration) -> some View {
        TabLabel(configuration: configuration, selected: selected, onFocus: onFocus)
    }

    private struct TabLabel: View {
        let configuration: Configuration
        let selected: Bool
        let onFocus: () -> Void
        @Environment(\.isFocused) private var focused: Bool

        private var fill: Color {
            if selected { return .white }
            return .white.opacity(focused ? 0.4 : 0.1)
        }

        var body: some View {
            // `\.isFocused` (reliable, unlike @FocusState in a horizontal ScrollView) styles the tab +
            // drives select-on-focus. No scale lift — it clipped at the ScrollView edges.
            configuration.label
                .font(.headline)
                .padding(.horizontal, 24).padding(.vertical, 12)
                .background(Capsule().fill(fill))
                .foregroundStyle(selected ? .black : .white)
                .animation(.easeOut(duration: 0.15), value: focused)
                .onChange(of: focused) { _, isFocused in if isFocused { onFocus() } }
        }
    }
}

/// "Continue Watching" hero — a resume button with a tiny progress bar. No card plate;
/// focus is the same scale lift used elsewhere.
struct ContinueHero: View {
    let title: String
    let subtitle: String
    let progress: Double
    let busy: Bool
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: "play.fill").font(.title3)
                    .accessibilityHidden(true)   // the title says what the button does
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(title).font(.headline)
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if progress > 0.001 {
                        ProgressBar(value: progress).frame(width: 260, height: 5)
                            .accessibilityIdentifier("continue_progress")
                            .accessibilityValue("\(Int(min(1, max(0, progress)) * 100)) percent")
                    }
                }
                if busy { ProgressView().accessibilityLabel("Loading") }
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            // A card background that appears on focus (instead of the system .card plate).
            .background(focused ? AnyShapeStyle(.white.opacity(0.16)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(BareButtonStyle())
        .focusEffectDisabled()
        .focused($focused)
        // Takes initial focus on the detail page. This hero only renders for a title you are part-way
        // through, and for those resuming is the action you came for — so Continue Watching lands here
        // rather than on Play, and watching is one more press.
        .defaultFocus($focused, true)
        .scaleEffect(focused ? 1.03 : 1)
        .animation(.easeOut(duration: 0.15), value: focused)
        .busyDimmed(busy)
        .accessibilityIdentifier("continue_hero")
    }
}
