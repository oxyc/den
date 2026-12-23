import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

/// Whether a billboard is in its scroll view's viewport, as `onScrollVisibilityChange` last said.
@MainActor
private final class MobileBillboardViewport {
    var visible = true
}

struct MobileBillboard: View {
    let state: MobileAppState
    let library: LibraryModel
    let items: [MediaItem]
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let retentionAuthority: String
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    private let images = TMDBImage()
    @State private var selection = 0
    @State private var shownItems: [MediaItem]
    @State private var stagedItems: [MediaItem]?
    /// Whether the billboard is in Home's viewport; a plain reference, so scrolling past it redraws nothing.
    @State private var viewport = MobileBillboardViewport()
    /// A followed series' new episode: its slide says "New episode · S2E1" and carries Play.
    let newEpisode: NewEpisode?
    @Environment(\.locale) private var locale

    init(state: MobileAppState, library: LibraryModel, items: [MediaItem], allowsDiscovery: Bool,
         context: MobileContentContext, newEpisode: NewEpisode? = nil,
         retentionAuthority: String? = nil) {
        self.state = state; self.library = library; self.items = items
        self.allowsDiscovery = allowsDiscovery; self.context = context; self.newEpisode = newEpisode
        self.retentionAuthority = retentionAuthority ?? context.authority
        _shownItems = State(initialValue: items)
    }

    /// The new episode, while its slide is the one shown.
    private var shownNewEpisode: NewEpisode? {
        guard let newEpisode, shownItems.indices.contains(selection),
              shownItems[selection].identifier == newEpisode.identifier else { return nil }
        return newEpisode
    }

    /// Match Apple TV's compact, moving page-control window. The billboard may keep its full recommendation
    /// depth, but the pager never turns into a row of dozens of capsules.
    private var visiblePagerIndices: Range<Int> {
        let window = 9
        guard shownItems.count > window else { return 0..<shownItems.count }
        let start = min(max(selection - window / 2, 0), shownItems.count - window)
        return start..<(start + window)
    }

    var body: some View {
        ZStack {
            // Web uses one continuous picture behind a rail of sliding words: the artwork dissolves instead of
            // dragging a hard join between two photographs across the screen. Keep the same two-layer effect
            // here while the native pager supplies the touch physics for the copy.
            ZStack {
                if !dynamicTypeSize.isAccessibilitySize, shownItems.indices.contains(selection) {
                    billboardBackdrop(shownItems[selection])
                        .id(shownItems[selection].identifier)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: selection)
            if !dynamicTypeSize.isAccessibilitySize {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.3), MobileTheme.background],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            TabView(selection: $selection) {
                ForEach(Array(shownItems.enumerated()), id: \.element.identifier) { index, item in
                    NavigationLink {
                        MobileDetailView(
                            state: state, library: library, item: item,
                            allowsDiscovery: allowsDiscovery, context: context
                        )
                        .mobilePresentationRoute()
                    } label: {
                        if dynamicTypeSize.isAccessibilitySize {
                            accessibilityLayout(item)
                        } else {
                            billboardCopyPage(item)
                        }
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                    .accessibilityHint("Opens details")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .frame(height: MobileHomeGeometry.billboardHeight(
            horizontalSizeClass, dynamicType: dynamicTypeSize
        ))
        .task(id: MobilePresentationTaskKey(
            value: "\(shownItems.map(\.identifier))-\(reduceMotion)-\(autoplayTrailers)",
            active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork, shownItems.count > 1, !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                // Scrolled away to the rows: no trailer lookup, no page change behind the viewer's back.
                guard viewport.visible else { continue }
                let next = (selection + 1) % shownItems.count
                let target = shownItems[next]
                if autoplayTrailers {
                    MobilePresentationWorkAudit.record(.resolve, surface: "home-warm")
                    _ = await state.trailer(for: target.identifier, tmdbKey: nil)
                }
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, shownItems.indices.contains(next) else { return }
                guard viewport.visible else { continue }
                withAnimation(.easeInOut(duration: 0.4)) { selection = next }
            }
        }
        .onScrollVisibilityChange(threshold: 0.2) { visible in viewport.visible = visible }
        .onChange(of: MobileBillboardInputIdentity(
            authority: retentionAuthority, items: items.map(\.identifier)
        )) { old, _ in
            apply(items, authorityChanged: old.authority != retentionAuthority)
        }
        .onChange(of: selection) { old, new in
            guard old != new, stagedItems != nil, shownItems.indices.contains(new) else { return }
            let target = shownItems[new].identifier
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                guard shownItems.indices.contains(selection), shownItems[selection].identifier == target else { return }
                acceptStaged(afterLandingOn: target)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if shownItems.count > 1 {
                HStack(spacing: 6) {
                    ForEach(visiblePagerIndices, id: \.self) { index in
                        let isEdge = (index == visiblePagerIndices.lowerBound && visiblePagerIndices.lowerBound > 0)
                            || (index == visiblePagerIndices.upperBound - 1
                                && visiblePagerIndices.upperBound < shownItems.count)
                        Capsule()
                            .fill(index == selection ? MobileTheme.foreground : MobileTheme.muted.opacity(0.55))
                            .frame(width: index == selection ? 18 : (isEdge ? 4 : 6),
                                   height: isEdge ? 4 : 6)
                    }
                }
                .animation(.easeInOut(duration: 0.25), value: selection)
                .padding(.leading, horizontalSizeClass == .regular ? 28 : 16)
                .padding(.bottom, 18)
                .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Outside the slide's NavigationLink, so Play plays rather than opening the title.
            if let new = shownNewEpisode, !dynamicTypeSize.isAccessibilitySize {
                Button {
                    let item = shownItems[selection]
                    Task {
                        await state.nativePlayback.begin(
                            item: item, episode: new.coord, runtimeMinutes: nil, state: state,
                            library: library, context: context, automaticallyChoose: true
                        )
                    }
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .padding(.trailing, horizontalSizeClass == .regular ? 28 : 16)
                .padding(.bottom, 12)
                .accessibilityIdentifier("mobile_billboard_play_new_episode")
            }
        }
        .accessibilityIdentifier("mobile_billboard")
        .accessibilityValue(
            shownItems.indices.contains(selection) ? shownItems[selection].title : ""
        )
    }

    /// Match Web: a refreshed personal ranking is installed behind the title already painted, never in its place.
    private func apply(_ refreshed: [MediaItem], authorityChanged: Bool) {
        let update = MobileBillboardAuthorityUpdate.applying(
            refreshed, to: shownItems, selection: selection, authorityChanged: authorityChanged
        )
        shownItems = update.shown
        selection = update.selection
        stagedItems = update.staged
    }

    /// Once the viewer moves into the refreshed ranking, discard the retained lead and rebase invisibly at zero.
    private func acceptStaged(afterLandingOn target: MediaIdentifier) {
        guard let stagedItems, let at = stagedItems.firstIndex(where: { $0.identifier == target }) else { return }
        shownItems = Array(stagedItems[at...]) + Array(stagedItems[..<at])
        selection = 0
        self.stagedItems = nil
    }

    private func billboardBackdrop(_ item: MediaItem) -> some View {
        MobileBillboardBackdrop(
            state: state,
            item: item,
            artworkURL: images.backdrop(item.backdropPath, .w1280) ?? images.poster(item.posterPath, .w500),
            isActive: presentationActivity.allowsWork,
            autoplay: !reduceMotion && autoplayTrailers
        )
        .equatable()
        .frame(height: MobileHomeGeometry.billboardHeight(
            horizontalSizeClass, dynamicType: dynamicTypeSize
        ))
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var autoplayTrailers: Bool {
        state.pairedLibrarySession?.playbackPreferences?.autoplayTrailers ?? true
    }

    private func billboardCopyPage(_ item: MediaItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
            copy(item, lineLimit: horizontalSizeClass == .regular ? 3 : 2)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                .padding(.bottom, 48)
        }
        .frame(height: MobileHomeGeometry.billboardHeight(
            horizontalSizeClass, dynamicType: dynamicTypeSize
        ))
        .contentShape(Rectangle())
        .clipped()
        .accessibilityElement(children: .contain)
    }

    /// Accessibility text sizes keep every word and control in normal scroll flow instead of placing growing copy
    /// inside the fixed-height, clipped artwork used by the visual billboard.
    private func accessibilityLayout(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            artwork(item)
                .aspectRatio(16 / 9, contentMode: .fit)
            copy(item, lineLimit: nil)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
        }
        .accessibilityElement(children: .contain)
    }

    private func artwork(_ item: MediaItem) -> some View {
        MobileArtwork(
            url: images.backdrop(item.backdropPath, .w1280) ?? images.poster(item.posterPath, .w500),
            title: item.title
        )
        .accessibilityHidden(true)
    }

    private func copy(_ item: MediaItem, lineLimit: Int?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let newEpisode, newEpisode.identifier == item.identifier {
                Label(MobileLocalization.format("New episode · %@", locale: locale, newEpisode.code),
                      systemImage: "sparkles.tv")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("mobile_billboard_new_episode")
            }
            Text(item.title.isEmpty ? fallbackTitle(item) : item.title)
                .font(horizontalSizeClass == .regular ? .largeTitle.bold() : .title.bold())
                .lineLimit(lineLimit == nil ? nil : 2)
            if !facts(item).isEmpty {
                Text(facts(item))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            if !item.overview.isEmpty {
                Text(item.overview)
                    .font(.subheadline)
                    .lineLimit(lineLimit)
                    .foregroundStyle(MobileTheme.foreground.opacity(0.9))
                    .frame(maxWidth: 620, alignment: .leading)
            }
        }
    }

    private func fallbackTitle(_ item: MediaItem) -> String {
        "\(item.mediaType.displayName) #\(item.tmdbID.rawValue)"
    }
    private func facts(_ item: MediaItem) -> String {
        [item.year.map(String.init), item.voteAverage > 0 ? String(format: "%.1f ★", item.voteAverage) : nil]
            .compactMap { $0 }.joined(separator: "  •  ")
    }
}

private struct MobileBillboardInputIdentity: Equatable {
    let authority: String
    let items: [MediaIdentifier]
}

struct MobileBillboardAuthorityUpdate {
    let shown: [MediaItem]
    let selection: Int
    let staged: [MediaItem]?

    static func applying(
        _ refreshed: [MediaItem], to current: [MediaItem], selection: Int,
        authorityChanged: Bool
    ) -> Self {
        if authorityChanged {
            return Self(shown: refreshed, selection: 0, staged: nil)
        }
        guard !refreshed.isEmpty else {
            return Self(shown: current, selection: selection, staged: nil)
        }
        guard current.indices.contains(selection) else {
            return Self(shown: refreshed, selection: 0, staged: nil)
        }
        let visible = current[selection].identifier
        guard refreshed.first?.identifier != visible else {
            return Self(shown: refreshed, selection: 0, staged: nil)
        }
        return Self(
            shown: Array(BillboardTaste.swapAfter(current, visible: visible, next: refreshed).prefix(40)),
            selection: selection, staged: refreshed
        )
    }
}

struct MobileServiceHeroResult {
    let authority: String
    var items: [MediaItem]
    var completed: Bool
    var failure: MobileDiscoveryFailure?

    func owned(by currentAuthority: String) -> Self? {
        authority == currentAuthority ? self : nil
    }
}

enum MobileServiceHeroLoadingPresentation {
    static let key = "Loading featured titles on %@"

    static func accessibilityLabel(serviceName: String, locale: Locale) -> String {
        MobileLocalization.format(key, locale: locale, serviceName)
    }
}

struct MobileServiceHeroLoadingView: View {
    let serviceName: String
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale

    var body: some View {
        MobileArtworkSkeleton()
            .frame(height: MobileHomeGeometry.billboardHeight(
                horizontalSizeClass, dynamicType: dynamicTypeSize
            ))
            .accessibilityLabel(MobileServiceHeroLoadingPresentation.accessibilityLabel(
                serviceName: serviceName, locale: locale
            ))
    }
}

struct MobileServiceHeroAuthorityGate<Content: View>: View {
    let authority: String
    let result: MobileServiceHeroResult?
    let content: (MobileServiceHeroResult?) -> Content

    init(
        authority: String, result: MobileServiceHeroResult?,
        @ViewBuilder content: @escaping (MobileServiceHeroResult?) -> Content
    ) {
        self.authority = authority
        self.result = result
        self.content = content
    }

    var body: some View {
        content(result?.owned(by: authority))
    }
}

private struct MobileBillboardBackdrop: View, Equatable {
    let state: MobileAppState
    let item: MediaItem
    let artworkURL: URL?
    let isActive: Bool
    let autoplay: Bool
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var trailer: MobileTrailerCandidatePlayer?
    @State private var publicationFence = MobilePresentationPublicationFence()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item.identifier == rhs.item.identifier && lhs.artworkURL == rhs.artworkURL
            && lhs.isActive == rhs.isActive && lhs.autoplay == rhs.autoplay
    }

    var body: some View {
        ZStack {
            MobileArtwork(url: artworkURL, title: item.title)
            if let trailer, !trailer.failed {
                MobileTrailerSurface(player: trailer.player)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
        .task(id: MobilePresentationTaskKey(
            value: "\(item.identifier)-\(isActive)-\(autoplay)", active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork else {
                publicationFence.invalidate()
                trailer?.suspend()
                return
            }
            guard isActive, autoplay else {
                publicationFence.invalidate()
                trailer?.suspend()
                return
            }
            if let trailer {
                trailer.play()
                return
            }
            // Ambient billboards match Web and Apple TV: direct Reel/Hearth video or the still artwork.
            // YouTube is an explicit trailer handoff only; it is never embedded behind navigation chrome.
            guard let publication = publicationFence.begin(presentationActivity) else { return }
            MobilePresentationWorkAudit.record(.resolve, surface: "home")
            let resolved = await state.trailer(for: item.identifier, tmdbKey: nil)
            guard publicationFence.accepts(publication, activity: presentationActivity),
                  isActive, autoplay else { return }
            guard case .inline(let candidates) = resolved, !candidates.isEmpty else {
                trailer?.suspend()
                trailer = nil
                return
            }
            let ambient = MobileTrailerCandidatePlayer(
                candidates: candidates, repeats: true, auditSurface: "home"
            )
            trailer = ambient
            ambient.play()
        }
        .onChange(of: trailer?.failed) { _, failed in
            guard failed == true else { return }
            trailer?.suspend()
            trailer = nil
        }
        .onDisappear {
            publicationFence.invalidate()
            trailer?.suspend()
            trailer = nil
        }
    }
}
