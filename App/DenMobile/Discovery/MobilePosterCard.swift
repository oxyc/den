import DenKit
import DenLibraryClient
import SwiftUI

@MainActor private func recordingPosterPlaybackTick(at date: Date) -> Date {
#if DEBUG
    MobilePresentationWorkAudit.record(.tick, surface: "poster-playback")
#endif
    return date
}

// swiftlint:disable:next type_body_length
struct MobilePosterCard: View {
    let state: MobileAppState
    let library: LibraryModel
    let item: MediaItem
    let allowsDiscovery: Bool
    let context: MobileContentContext
    var progress: Double?
    var caption: String?
    var seriesSize: PosterSeriesSize?
    var remotePlayback: PairedLibrarySession.RemotePlayback?
    var width: CGFloat?
    /// False where the caller draws its own per-card controls (the Library page), as the web's `menu={false}`.
    var menu = true
    /// On the Continue Watching row: its menu offers "Remove from Continue Watching".
    var continueWatching = false
    /// On the Coming up row: its menu offers "Remove from Coming Up".
    var comingUp = false
    /// The episode a series resumes at, which its menu's Play starts.
    var resume: EpisodeCoord?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.renderOwner) private var renderOwner
    @State private var hydratedPosterPath: String?
    /// Every source confirmed it has nothing to play: the card fades, as on Apple TV. Unknown, still checking and
    /// available all draw the same card, so only this is kept and a verdict that leaves it as it was redraws nothing.
    @State private var noStream = false
    @State private var requestGate = MobilePresentationRequestGate()
    @State private var frozenRemotePlaybackAt = Date()

    init(state: MobileAppState, library: LibraryModel, item: MediaItem, allowsDiscovery: Bool,
         context: MobileContentContext, progress: Double? = nil, caption: String? = nil,
         seriesSize: PosterSeriesSize? = nil,
         remotePlayback: PairedLibrarySession.RemotePlayback? = nil, width: CGFloat?,
         menu: Bool = true, continueWatching: Bool = false, comingUp: Bool = false, resume: EpisodeCoord? = nil) {
        self.state = state
        self.library = library
        self.item = item
        self.allowsDiscovery = allowsDiscovery
        self.context = context
        self.progress = progress
        self.caption = caption
        self.seriesSize = seriesSize
        self.remotePlayback = remotePlayback
        self.width = width
        self.menu = menu
        self.continueWatching = continueWatching
        self.comingUp = comingUp
        self.resume = resume
    }

    var body: some View {
        MobileMountedTitleRecord(identifier: item.identifier, library: library) { record in
            card(record: record)
        }
    }

    @ViewBuilder private func card(record: LibraryRecord?) -> some View {
        if menu {
            linkedCard(record: record).modifier(MobileTitleMenuModifier(
                state: state, library: library, item: item, context: context, allowsDiscovery: allowsDiscovery,
                posterPath: hydratedPosterPath ?? item.posterPath, continueWatching: continueWatching,
                comingUp: comingUp, resume: resume, record: record
            ))
        } else {
            linkedCard(record: record)
        }
    }

    private func linkedCard(record: LibraryRecord?) -> some View {
        navigationLink(record: record)
            .task(id: PosterHydrationKey(id: item.identifier, active: presentationActivity.allowsWork)) {
                let key = "\(context.authority):\(item.identifier):\(item.posterPath ?? "missing")"
                guard requestGate.admit(lane: "poster", key: key, activity: presentationActivity) else { return }
                var didComplete = false
                defer { if !didComplete { requestGate.abandon(lane: "poster", key: key) } }
                guard await hydrateMissingPoster(), presentationActivity.allowsWork else { return }
                requestGate.complete(lane: "poster", key: key)
                didComplete = true
            }
            // Asked again when the series gains a new episode, which it then asks about.
            .task(id: AvailabilityKey(
                id: item.identifier, newEpisode: newEpisode, active: presentationActivity.allowsWork
            ), priority: .background) {
                let key = AvailabilityRequestKey(
                    authority: context.authority, id: item.identifier, newEpisode: newEpisode
                )
                guard requestGate.admit(lane: "availability", key: key, activity: presentationActivity) else { return }
                var didComplete = false
                defer { if !didComplete { requestGate.abandon(lane: "availability", key: key) } }
                guard await checkAvailability(), presentationActivity.allowsWork else { return }
                requestGate.complete(lane: "availability", key: key)
                didComplete = true
            }
            .onChange(of: presentationActivity.allowsWork) { _, active in
                if !active {
                    frozenRemotePlaybackAt = Date()
                    suspendRequests()
                }
            }
            .onDisappear { suspendRequests() }
            .countsRenders("MobilePosterCard")
            .countsRenders(RenderCount.enabled ? "MobilePosterCard [home \(renderOwner)]" : "")
    }

    private func navigationLink(record: LibraryRecord?) -> some View {
        NavigationLink {
            MobileDetailView(
                state: state, library: library, item: item,
                allowsDiscovery: allowsDiscovery, context: context
            )
            .mobilePresentationRoute()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                artwork(record: record)
                metadata
            }
            .frame(width: width, alignment: .leading)
            .contentShape(.rect)
            // Apple TV's fade: the whole card, when every source confirmed it has nothing to play.
            .opacity(noStream ? 0.5 : 1)
            .animation(.easeInOut, value: noStream)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel(record: record))
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Opens details")
        .accessibilityIdentifier("mobile_title_\(item.mediaType.rawValue)_\(item.tmdbID.rawValue)")
    }

    private struct AvailabilityKey: Hashable {
        let id: MediaIdentifier
        let newEpisode: EpisodeCoord?
        let active: Bool
    }

    private struct AvailabilityRequestKey: Hashable {
        let authority: String
        let id: MediaIdentifier
        let newEpisode: EpisodeCoord?
    }

    private struct PosterHydrationKey: Hashable {
        let id: MediaIdentifier
        let active: Bool
    }

    private var newEpisode: EpisodeCoord? {
        guard item.mediaType == .tv else { return nil }
        return state.newEpisodeMarks.coord(for: item.identifier)
    }

    private func checkAvailability() async -> Bool {
        guard presentationActivity.allowsWork, !Task.isCancelled,
              context.isCurrent(in: state, library: library) else { return false }
        let ask = await state.availabilityAsk(item, library: library)
        guard !Task.isCancelled,
              presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library) else { return false }
        guard let ask else {
            showNoStream(false)
            return true
        }
        let availability = state.availability
        showNoStream(availability.cachedVerdict(item.identifier, episode: ask) == false)
        let verdict = await availability.isAvailable(item.identifier, episode: ask)
        guard !Task.isCancelled, presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library) else { return false }
        showNoStream(verdict == false)
        return true
    }

    private func showNoStream(_ value: Bool) {
        if noStream != value { noStream = value }
    }

    private func suspendRequests() {
        requestGate.suspend(
            lane: "poster", key: "\(context.authority):\(item.identifier):\(item.posterPath ?? "missing")"
        )
        requestGate.suspend(
            lane: "availability",
            key: AvailabilityRequestKey(
                authority: context.authority, id: item.identifier, newEpisode: newEpisode
            )
        )
    }

    private func artwork(record: LibraryRecord?) -> some View {
        let artworkItem = hydratedPosterPath.map { path in
            MediaItem(
                identifier: item.identifier, title: item.title, overview: item.overview,
                posterPath: path, backdropPath: item.backdropPath, voteAverage: item.voteAverage,
                releaseDate: item.releaseDate, genreIDs: item.genreIDs,
                originalLanguage: item.originalLanguage, popularity: item.popularity, adult: item.adult,
                arrivesAt: item.arrivesAt, ratingSource: item.ratingSource, voteCount: item.voteCount,
                primaryGenre: item.primaryGenre
            )
        } ?? item
        return MobileArtwork(url: Self.posterURL(artworkItem, width: width, displayScale: displayScale), title: item.title)
            .aspectRatio(2 / 3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
            .overlay(alignment: .bottom) { progressBar }
            .overlay(alignment: .bottomTrailing) { liveBadge }
            .overlay(alignment: .topLeading) { ratingBadge }
            .overlay(alignment: .topTrailing) { releaseBadge }
            .overlay(alignment: .bottomTrailing) { standingBadge(record: record) }
    }

    private func hydrateMissingPoster() async -> Bool {
        guard item.posterPath == nil else { return true }
        guard hydratedPosterPath == nil else { return true }
        guard presentationActivity.allowsWork, !Task.isCancelled,
              context.isCurrent(in: state, library: library) else { return false }
        do {
            let full = try await state.discoveryClient.item(item.identifier)
            guard !Task.isCancelled, presentationActivity.allowsWork,
                  context.isCurrent(in: state, library: library) else { return false }
            hydratedPosterPath = full.posterPath
            return true
        } catch {
            return false
        }
    }

    @ViewBuilder private var progressBar: some View {
        if let displayProgress, displayProgress > 0 {
            GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.3))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white)
                            .frame(width: geometry.size.width * min(max(displayProgress, 0), 1))
                    }
            }
            .frame(height: 4)
            .padding(.horizontal, 8).padding(.bottom, 8)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var ratingBadge: some View {
        if let score = cardScore {
            Text(ratingText(score))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(8)
        }
    }

    @ViewBuilder private var releaseBadge: some View {
        if let releaseText {
            Text(releaseText)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(8)
        }
    }

    @ViewBuilder private func standingBadge(record: LibraryRecord?) -> some View {
        if let resolvedStanding = resolvedStanding(record: record) {
            Image(systemName: resolvedStanding.symbol)
                .font(.caption.weight(.bold))
                .frame(width: 24, height: 24)
                .background(.black.opacity(0.72), in: Circle())
                .padding(8)
                .padding(.bottom, displayProgress == nil ? 0 : 10)
        }
    }

    @ViewBuilder private var metadata: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                titleText.fixedSize(horizontal: false, vertical: true)
                captionText.fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                titleText.lineLimit(1)
                captionText.lineLimit(1)
            }
            .frame(height: 38, alignment: .top)
        }
    }

    private var titleText: some View {
        Text(displayTitle)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MobileTheme.foreground)
    }

    private var captionText: some View {
        Text(displayCaption ?? " ")
            .font(.caption)
            .foregroundStyle(MobileTheme.muted)
    }

    private func accessibilityLabel(record: LibraryRecord?) -> String {
        var parts = [displayTitle, displayCaption].compactMap { $0 }
        if let score = cardScore {
            parts.append(MobileLocalization.format(
                "%@ rated %@", locale: locale, score.source.displayName,
                score.value.formatted(.number.precision(.fractionLength(1)).locale(locale))
            ))
        }
        if let releaseText {
            parts.append(MobileLocalization.format(
                item.mediaType == .tv ? "Airs %@" : "Releases %@", locale: locale, releaseText
            ))
        }
        if let resolvedStanding = resolvedStanding(record: record) {
            parts.append(MobileLocalization.string(resolvedStanding.label, locale: locale))
        }
        if noStream {
            parts.append(MobileLocalization.string("No sources available", locale: locale))
        }
        return parts.joined(separator: ", ")
    }

    private var accessibilityValue: Text {
        guard let displayProgress else { return Text("") }
        return Text(MobileLocalization.format(
            "%@ watched", locale: locale,
            displayProgress.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        ))
    }

    @ViewBuilder private var liveBadge: some View {
        if let remotePlayback {
            if presentationActivity.allowsWork {
                TimelineView(.periodic(
                    from: .now, by: MobileRemotePlaybackPresentation.tickInterval
                )) { timeline in
                    remotePlaybackBadge(
                        remotePlayback,
                        now: recordingPosterPlaybackTick(at: timeline.date)
                    )
                }
            } else {
                remotePlaybackBadge(remotePlayback, now: frozenRemotePlaybackAt)
            }
        }
    }

    @ViewBuilder private func remotePlaybackBadge(
        _ remotePlayback: PairedLibrarySession.RemotePlayback, now: Date
    ) -> some View {
        if remotePlayback.isPlaying(now: now),
           let seconds = remotePlayback.estimatedSeconds(now: now) {
            Label(Timecode.string(seconds), systemImage: "play.fill")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(.black.opacity(0.78), in: Capsule())
                .padding(8)
                .padding(.bottom, displayProgress == nil ? 0 : 10)
                .accessibilityLabel(MobileLocalization.format(
                    "Playing on %@", locale: locale,
                    MobilePlaybackModel.name(for: remotePlayback.target)
                ))
                .accessibilityValue(Timecode.string(seconds))
        }
    }

    private var displayProgress: Double? { remotePlayback?.fraction ?? progress }

    private var displayTitle: String {
        item.title.isEmpty ? "\(item.mediaType.displayName) #\(item.tmdbID.rawValue)" : item.title
    }

    private var displayCaption: String? {
        MobilePosterMetadata.caption(for: item, explicit: caption, seriesSize: seriesSize, locale: locale)
    }

    /// Which score the card shows, from the profile's enabled sources: none when they exclude the card's own.
    /// This phone keeps no per-title IMDb cache, so only the catalog's own score is ever a candidate.
    private var cardScore: RatingSource.CardScore? {
        RatingSource.cardScore(item: item, enabled: state.enabledRatingSources, cachedIMDb: nil)
    }

    private func ratingText(_ score: RatingSource.CardScore) -> String {
        let prefix = score.source == .imdb ? "IMDb " : "★ "
        return prefix + String(format: "%.1f", score.value)
    }

    private var releaseText: String? {
        PosterReleaseBadge.of(item, locale: locale)?.text
    }

    /// Web's standing is global to every poster, not something each shelf has to remember to pass.
    private func resolvedStanding(record: LibraryRecord?) -> TitleStanding? {
        MobilePosterStanding.resolve(
            item.identifier, record: record,
            marks: state.seriesMarks
        )
    }
}
