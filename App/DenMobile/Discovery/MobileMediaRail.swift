import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

/// One poster on a rail and what the rail shows on it, in rail order. Built when the rail's source changes, not in
/// `body`: a rail handed the same cells compares equal, so SwiftUI skips it while its screen redraws for something
/// else. A series' size stays a count until the card words it.
struct MobileRailCell: Identifiable, Equatable {
    let item: MediaItem
    /// Its place on the rail, which the hydration window and paging count in.
    let index: Int
    var progress: Double?
    var caption: String?
    var seriesSize: PosterSeriesSize?
    /// The episode a Continue Watching series resumes at, which its menu's Play starts.
    var resume: EpisodeCoord?
    var id: MediaIdentifier { item.identifier }

    /// Plain posters, each captioned from `captions` or with its year.
    static func cells(_ items: [MediaItem], captions: [MediaIdentifier: String] = [:]) -> [MobileRailCell] {
        items.enumerated().map { MobileRailCell(item: $1, index: $0, caption: captions[$1.id]) }
    }

    /// The library's own rows: Continue Watching (`showsProgress`) or a saved list.
    static func cells(records: [LibraryRecord], showsProgress: Bool, captions: [MediaIdentifier: String] = [:],
                      sizes: [MediaIdentifier: PosterSeriesSize],
                      resume: [MediaIdentifier: EpisodeCoord] = [:]) -> [MobileRailCell] {
        records.enumerated().map { index, record in
            MobileRailCell(item: record.displayItem, index: index,
                           progress: showsProgress ? record.progress.value : nil, caption: captions[record.id],
                           seriesSize: sizes[record.id], resume: resume[record.id])
        }
    }
}

struct MobileMediaRail: View {
    let title: MobileShelfTitle
    let cells: [MobileRailCell]
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    var remoteActivity: [PairedLibrarySession.RemotePlayback] = []
    /// The Continue Watching row: each card's menu offers its removal and resumes its series' episode.
    var continueWatching = false
    /// The Coming up row: each card's menu offers its removal, the same dismissal as Continue Watching's.
    var comingUp = false
    /// Main-actor isolated, which makes it `Sendable`: the nonisolated `==` below may then look at it.
    var loadMore: (@MainActor () -> Void)?
    var showsTitle = true
    @MainActor
    private final class RailScrollBookkeeping {
        var posterPrefetchAnchor = Int.min
        var visiblePosterIndices = Set<Int>()
        var hydrationGeneration = 0
        var retirementGeneration = 0
    }

    @State private var posterAdmissionOwner = UUID()
    @State private var scrollBookkeeping = RailScrollBookkeeping()
    @State private var hydratedPosterIndices = MobileHydratedIndices()
    @State private var cardAdmissionOwner = MobileCardAdmissionOwner()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    @Environment(\.renderOwner) private var renderOwner
    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }

    static func headingText(_ title: MobileShelfTitle, locale: Locale) -> String {
        MobileLocalization.shelfTitle(title, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if showsTitle {
                Text(Self.headingText(title, locale: locale))
                    .font(.title3.bold())
                    .padding(.horizontal, inset)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityLabel(Self.headingText(title, locale: locale))
            }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(cells, id: \.id) { cell in
                        MobileHydratedSlot(cell: hydratedPosterIndices.cell(cell.index), always: voiceOverEnabled) {
                            MobilePosterCard(
                                state: state, library: library, item: cell.item,
                                allowsDiscovery: allowsDiscovery, context: context,
                                progress: cell.progress, caption: cell.caption, seriesSize: cell.seriesSize,
                                // Rarely more than one entry, so a scan rather than a lookup built per redraw.
                                remotePlayback: remoteActivity.first { $0.identifier == cell.id && $0.isLive() },
                                width: cardWidth, continueWatching: continueWatching, comingUp: comingUp,
                                resume: cell.resume
                            )
                        } placeholder: {
                            // Preserve geometry without retaining off-window image/navigation/observation graphs.
                            posterPlaceholder(cell)
                        }
                        .onScrollVisibilityChange(threshold: 0.01) { visible in
                            updatePosterVisibility(index: cell.index, visible: visible)
                        }
                        .onAppear {
                            if cell.index >= cells.count - 5 { loadMore?() }
                        }
                    }
                }
                .padding(.horizontal, inset)
            }
            .mobileScrollRestoration("rail:\(title)", initialEdge: .leading)
            // `ShelfHeading` is a structured value. Interpolating it exports Swift's debug description instead of
            // the prior visible-title contract. Its canonical fallback preserves the locale-independent identifier
            // used before headings became structured while localized copy remains presentation-only above.
            .accessibilityIdentifier("mobile_rail_\(title.fallback)")
            .scrollIndicators(.hidden)
        }
        .onAppear {
            hydrateInitialPosterWindow()
            prefetch(near: -1, force: true)
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            scrollBookkeeping.retirementGeneration &+= 1
            if visible {
                if hydratedPosterIndices.indices.isEmpty { hydrateInitialPosterWindow() }
            } else {
                // SwiftUI can report a speculative off-screen layout immediately before the row enters the
                // viewport. Retire only after that transition settles so a visible rail never flashes back to
                // geometry-only slots and loses its navigation/accessibility graph.
                let expected = scrollBookkeeping.retirementGeneration
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard expected == scrollBookkeeping.retirementGeneration, !Task.isCancelled else { return }
                    clearPosterHydration()
                }
            }
        }
        .onDisappear {
            clearPosterHydration()
        }
        .countsRenders("MobileMediaRail")
        // Which rail it was, so a render count can be traced to its row.
        .countsRenders(RenderCount.enabled ? "MobileMediaRail: \(title.fallback) [home \(renderOwner)]" : "")
    }

    private func hydrateInitialPosterWindow() {
        guard !voiceOverEnabled else { return }
        admitPosterIndices(Set(0..<min(6, cells.count)))
    }

    private func updatePosterVisibility(index: Int, visible: Bool) {
        guard !voiceOverEnabled else { return }
        if visible {
            scrollBookkeeping.visiblePosterIndices.insert(index)
        } else {
            scrollBookkeeping.visiblePosterIndices.remove(index)
        }
        let target = MobilePosterHydrationWindow.target(
            visible: scrollBookkeeping.visiblePosterIndices, itemCount: cells.count
        )
        // Per-cell callbacks arrive as a noisy batch during layout. The row-level visibility owner performs
        // retirement; clearing on the transient empty midpoint drops all first-frame cards from a visible rail.
        guard !target.isEmpty else { return }
        hydratedPosterIndices.formIntersection(target)
        let pending = target.subtracting(hydratedPosterIndices.indices).sorted()
        admitPosterIndices(Set(pending))
        prefetch(near: scrollBookkeeping.visiblePosterIndices.max() ?? -1)
    }

    private func admitPosterIndices(_ target: Set<Int>) {
        var pending = target.subtracting(hydratedPosterIndices.indices).sorted()
        guard !pending.isEmpty else { return }
        scrollBookkeeping.hydrationGeneration &+= 1
        let expected = scrollBookkeeping.hydrationGeneration
        MobileCardAdmissionClock.shared.cancel(cardAdmissionOwner)
        MobileCardAdmissionClock.shared.schedule(cardAdmissionOwner) {
            guard expected == scrollBookkeeping.hydrationGeneration, !pending.isEmpty else { return false }
            hydratedPosterIndices.insert(pending.removeFirst())
            return !pending.isEmpty
        }
    }

    private func clearPosterHydration() {
        scrollBookkeeping.hydrationGeneration &+= 1
        MobileCardAdmissionClock.shared.cancel(cardAdmissionOwner)
        scrollBookkeeping.visiblePosterIndices.removeAll()
        hydratedPosterIndices.removeAll()
        scrollBookkeeping.posterPrefetchAnchor = Int.min
        MobileHomePosterAdmission.remove(owner: posterAdmissionOwner)
    }

    private func posterPlaceholder(_ cell: MobileRailCell) -> some View {
        let caption = MobilePosterMetadata.caption(
            for: cell.item, explicit: cell.caption, seriesSize: cell.seriesSize, locale: locale
        )
        return VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(cell.item.title.isEmpty ? "Untitled" : cell.item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                Text(caption ?? " ")
                    .font(.caption)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }
            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
            .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : 38, alignment: .top)
        }
        .frame(width: cardWidth)
        .hidden()
        .accessibilityHidden(true)
    }

    /// Chrome materializes poster art about 1250px ahead of the viewport. SwiftUI's LazyHStack has a much
    /// shorter look-ahead, so warm roughly two phone screens through the same original URL each card uses.
    private func prefetch(near index: Int, force: Bool = false) {
        // Treat the window like UICollectionView prefetching: update it only after the viewport advances a few
        // cards, not once for every speculative LazyHStack appearance callback. Moving backwards still refreshes
        // immediately once it crosses the same threshold.
        guard force || scrollBookkeeping.posterPrefetchAnchor == Int.min
            || abs(index - scrollBookkeeping.posterPrefetchAnchor) >= 3 else { return }
        scrollBookkeeping.posterPrefetchAnchor = index
        let start = max(0, index + 1)
        guard start < cells.count else { return }
        MobileHomePosterAdmission.admit(
            cells.dropFirst(start).prefix(12).compactMap {
                MobilePosterCard.posterRequest($0.item, width: cardWidth, displayScale: displayScale)
            },
            owner: posterAdmissionOwner
        )
    }
}

extension MobileMediaRail: Equatable {
    /// Its screen redraws for a library write, a sync or an episode arrival that changed nothing on this rail: the
    /// same cells then compare equal, and SwiftUI leaves the rail and every card on it alone. A rail that pages
    /// (`loadMore`) never compares equal, so a fresh closure always replaces a stale one.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.loadMore == nil && rhs.loadMore == nil
            && lhs.title == rhs.title && lhs.cells == rhs.cells
            && lhs.state === rhs.state && lhs.library === rhs.library
            && lhs.allowsDiscovery == rhs.allowsDiscovery && lhs.context == rhs.context
            && lhs.cardWidth == rhs.cardWidth && lhs.remoteActivity == rhs.remoteActivity
            && lhs.continueWatching == rhs.continueWatching && lhs.comingUp == rhs.comingUp
            && lhs.showsTitle == rhs.showsTitle
    }
}

extension MobileMediaRail {
    /// A rail of plain posters, such as a discovery shelf: each card shows its title, and its year or caption.
    init(title: MobileShelfTitle, items: [MediaItem], state: MobileAppState, library: LibraryModel,
         allowsDiscovery: Bool, context: MobileContentContext, cardWidth: CGFloat,
         loadMore: (@MainActor () -> Void)? = nil, showsTitle: Bool = true,
         captions: [MediaIdentifier: String] = [:]) {
        self.init(title: title, cells: MobileRailCell.cells(items, captions: captions), state: state, library: library,
                  allowsDiscovery: allowsDiscovery, context: context, cardWidth: cardWidth, loadMore: loadMore,
                  showsTitle: showsTitle)
    }
}

struct MobileShelfSkeleton: View {
    let cardWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            RoundedRectangle(cornerRadius: 8)
                .fill(MobileTheme.line)
                .frame(width: 160, height: 22)
                .padding(.horizontal, inset)
            ScrollView(.horizontal) {
                HStack(spacing: 14) {
                    ForEach(0..<4, id: \.self) { _ in
                        MobileArtworkSkeleton()
                            .frame(width: cardWidth, height: cardWidth * 1.5)
                            .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
                    }
                }
                .padding(.horizontal, inset)
            }
            .scrollDisabled(true)
            .scrollIndicators(.hidden)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading recommendations")
    }
}

struct MobileContinueWatchingPlaceholder: View {
    let cardWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var inset: CGFloat { MobileHomeGeometry.horizontalInset(horizontalSizeClass) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Continue Watching")
                .font(.title3.bold())
                .padding(.horizontal, inset)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            MobileArtworkSkeleton()
                                .frame(width: cardWidth, height: cardWidth * 1.5)
                                .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
                            VStack(alignment: .leading, spacing: 2) {
                                RoundedRectangle(cornerRadius: 4).fill(MobileTheme.line)
                                    .frame(width: cardWidth * 0.82, height: 14)
                                RoundedRectangle(cornerRadius: 4).fill(MobileTheme.line)
                                    .frame(width: cardWidth * 0.56, height: 12)
                            }
                            // Exactly MobilePosterCard's title + caption reservation, so loading the episode
                            // projection cannot move the following row and needs no oversized rail frame.
                            .frame(height: 38, alignment: .top)
                        }
                        .frame(width: cardWidth, alignment: .leading)
                    }
                }
                .padding(.horizontal, inset)
            }
            .scrollDisabled(true)
            .scrollIndicators(.hidden)
        }
        .accessibilityIdentifier("mobile_continue_watching_loading")
        .accessibilityLabel("Loading Continue Watching")
    }
}
