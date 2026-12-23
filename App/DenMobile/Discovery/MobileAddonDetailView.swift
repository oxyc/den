import DenKit
import DenLibraryClient
import NukeUI
import SwiftUI

/// Mobile detail view for a non-TMDB addon item with saved state, videos, live/non-episodic handling, and playback.
struct MobileAddonDetailView: View {
    let route: MobileAddonItemRoute
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext

    @State private var metadata: HearthReadMetadata?
    @State private var isLoading = true
    @State private var isOpening = false
    @State private var errorMessage: String?
    @State private var blockedByPolicy = false

    var body: some View {
        ScrollView {
            if blockedByPolicy {
                Text("Not available for this profile")
                    .font(.headline)
                    .padding(32)
            } else if isLoading && metadata == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(32)
                    .accessibilityLabel("Loading")
            } else if let metadata {
                detailContent(metadata)
            } else {
                Text(verbatim: errorMessage ?? "Couldn’t load")
                    .foregroundStyle(.secondary)
                    .padding(32)
            }
        }
        .navigationTitle(metadata?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: route.identity.storageKey) { await loadMetadata() }
    }

    private func detailContent(_ metadata: HearthReadMetadata) -> some View {
        let store = state.addonRead.stateStore(for: state, library: library)
        let saved = store.isSaved(metadata.identity)
        let videos = metadata.orderedVideos(requestedVideoID: route.requestedVideoID)
        return VStack(alignment: .leading, spacing: 18) {
            headerSection(metadata)
            if let overview = metadata.facts.description, !overview.isEmpty {
                Text(verbatim: overview)
                    .font(.subheadline)
            }
            HStack(spacing: 12) {
                if let primaryVideo = videos.first, !metadata.isEpisodic {
                    Button(primaryLabel(for: metadata, video: primaryVideo, store: store)) {
                        Task { await openPlayback(metadata: metadata, video: primaryVideo) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isOpening)
                }
                Button(saved ? "Saved" : "Save") {
                    store.setSaved(metadata.identity, saved: !saved)
                }
                .buttonStyle(.bordered)
            }
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if metadata.isEpisodic || videos.count > 1 {
                videosSection(metadata: metadata, videos: videos, store: store)
            }
        }
        .padding(16)
    }

    private func headerSection(_ metadata: HearthReadMetadata) -> some View {
        HStack(alignment: .top, spacing: 14) {
            poster(for: metadata)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: metadata.identity.type.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if metadata.behavior.isLive {
                        Text("Live")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.red.opacity(0.8), in: Capsule())
                    }
                }
                Text(verbatim: metadata.name)
                    .font(.title3.weight(.bold))
                if !metadata.facts.summaryParts.isEmpty {
                    Text(verbatim: metadata.facts.summaryParts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func primaryLabel(
        for metadata: HearthReadMetadata, video: HearthReadVideo, store: AddonContentStateStore
    ) -> String {
        if metadata.behavior.isLive || video.isLive { return "Watch Live" }
        if let entry = store.progress(for: video.identity), entry.seconds > 10, entry.fraction < 0.95 {
            return "Resume"
        }
        return "Play"
    }

    private func videosSection(
        metadata: HearthReadMetadata, videos: [HearthReadVideo], store: AddonContentStateStore
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Videos")
                .font(.headline)
            ForEach(videos) { video in
                let progress = store.progress(for: video.identity)
                Button {
                    Task { await openPlayback(metadata: metadata, video: video) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: video.displayTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(verbatim: subtitle(for: video, progress: progress))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if video.isLive {
                            Text("Live")
                                .font(.caption2.weight(.bold))
                        } else if let progress, progress.fraction > 0 {
                            Text(verbatim: "\(Int((progress.fraction * 100).rounded()))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(isOpening)
            }
        }
    }

    private func subtitle(for video: HearthReadVideo, progress: AddonProgressEntry?) -> String {
        if video.isLive { return "Live" }
        if let season = video.season, let episode = video.episode { return "S\(season)E\(episode)" }
        if let released = video.released, !released.isEmpty { return released }
        if let progress, progress.seconds > 0 { return "\(Int(progress.seconds))s" }
        return video.identity.id
    }

    @ViewBuilder private func poster(for metadata: HearthReadMetadata) -> some View {
        if let url = metadata.artwork.poster ?? metadata.artwork.thumbnail {
            LazyImage(url: url) { state in
                if let image = state.image {
                    image.resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 104, height: 156)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private func loadMetadata() async {
        isLoading = true
        errorMessage = nil
        blockedByPolicy = false
        do {
            metadata = try await state.addonRead.fetchMetadata(
                baseURL: route.baseURL,
                identity: route.identity,
                context: state.addonRead.projectionContext(for: state, library: library),
                http: state.addonReadHTTP
            )
        } catch HearthReadClientError.blockedByPolicy {
            blockedByPolicy = true
        } catch HearthReadClientError.updateRequired {
            errorMessage = "Update Required"
        } catch {
            errorMessage = "Couldn’t load"
        }
        isLoading = false
    }

    private func openPlayback(metadata: HearthReadMetadata, video: HearthReadVideo) async {
        let projection = state.addonRead.projectionContext(for: state, library: library)
        guard projection.policyGate.allows(identity: metadata.identity, minimumAge: metadata.minimumAge) else {
            blockedByPolicy = true
            return
        }
        isOpening = true
        errorMessage = nil
        let (answer, subtitles) = await state.addonRead.fetchPlayback(
            baseURL: route.baseURL, video: video, context: projection, http: state.addonReadHTTP
        )
        isOpening = false
        guard let answer else {
            errorMessage = "No sources found for this"
            return
        }
        let started = state.nativePlayback.beginAddon(
            baseURL: route.baseURL,
            metadata: metadata,
            video: video,
            answer: answer,
            subtitles: subtitles,
            state: state,
            library: library,
            context: context,
            http: state.addonReadHTTP
        )
        if !started {
            errorMessage = "This source cannot be played here."
        }
    }
}
