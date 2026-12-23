import DenKit
import NukeUI
import SwiftUI

/// Details, videos, saved state, and neutral Hearth playback for a non-TMDB addon content item.
struct AddonDetailView: View {
    let route: AddonItemRoute

    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var metadata: HearthReadMetadata?
    @State private var isLoading = true
    @State private var isOpening = false
    @State private var errorMessage: String?
    @State private var blockedByPolicy = false

    var body: some View {
        ScrollView {
            if blockedByPolicy {
                VStack(spacing: 16) {
                    Text("Not available for this profile")
                        .font(.title2.weight(.semibold))
                }
                .padding(80)
            } else if isLoading && metadata == nil {
                ProgressView()
                    .accessibilityLabel("Loading")
                    .padding(80)
            } else if let metadata {
                contentBody(metadata)
            } else {
                Text(verbatim: errorMessage ?? "Couldn’t load")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .padding(80)
            }
        }
        .task(id: route.identity.storageKey) { await loadMetadata() }
    }

    private func contentBody(_ metadata: HearthReadMetadata) -> some View {
        let videos = metadata.orderedVideos(requestedVideoID: route.requestedVideoID)
        let saved = app.addonState.isSaved(metadata.identity)
        return VStack(alignment: .leading, spacing: 36) {
            HStack(alignment: .top, spacing: 48) {
                poster(for: metadata)
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Text(verbatim: metadata.identity.type.uppercased())
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if metadata.behavior.isLive {
                            Text("Live")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.red.opacity(0.8), in: Capsule())
                        }
                    }
                    Text(verbatim: metadata.name)
                        .font(.largeTitle.weight(.bold))
                        .accessibilityIdentifier("addon_detail_title")
                    if !metadata.facts.summaryParts.isEmpty {
                        Text(verbatim: metadata.facts.summaryParts.joined(separator: " · "))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let overview = metadata.facts.description, !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(.body)
                            .lineLimit(5)
                    }
                    actionBar(metadata: metadata, primaryVideo: videos.first, saved: saved)
                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }

            if metadata.isEpisodic || videos.count > 1 {
                videosSection(metadata: metadata, videos: videos)
            }
        }
        .padding(60)
    }

    private func actionBar(
        metadata: HearthReadMetadata, primaryVideo: HearthReadVideo?, saved: Bool
    ) -> some View {
        HStack(spacing: 20) {
            if let primaryVideo, !metadata.isEpisodic {
                Button(primaryLabel(for: metadata, video: primaryVideo)) {
                    Task { await play(metadata: metadata, video: primaryVideo) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isOpening)
                .accessibilityIdentifier("addon_detail_play")
            }
            Button(saved ? "Saved" : "Save") {
                app.addonState.setSaved(metadata.identity, saved: !saved)
                app.activeProfile.librarySync?.scheduleSync()
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("addon_detail_save")

            ForEach(Array(metadata.links.enumerated()), id: \.offset) { _, link in
                switch link.action {
                case .content(let identity, let video):
                    Button(link.label) {
                        router.push(AddonItemRoute(
                            baseURL: route.baseURL, identity: identity, requestedVideoID: video?.id
                        ))
                    }
                    .buttonStyle(.bordered)
                case .external, .catalog:
                    EmptyView()
                }
            }
        }
    }

    private func primaryLabel(for metadata: HearthReadMetadata, video: HearthReadVideo) -> String {
        if metadata.behavior.isLive || video.isLive { return "Watch Live" }
        if let entry = app.addonState.progress(for: video.identity), entry.seconds > 10, entry.fraction < 0.95 {
            return "Resume"
        }
        return "Play"
    }

    private func videosSection(metadata: HearthReadMetadata, videos: [HearthReadVideo]) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Videos")
                .font(.title2.weight(.semibold))
            ForEach(videos) { video in
                let progress = app.addonState.progress(for: video.identity)
                Button {
                    Task { await play(metadata: metadata, video: video) }
                } label: {
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: video.displayTitle)
                                .font(.headline)
                            Text(verbatim: videoSubtitle(video: video, progress: progress))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if video.isLive {
                            Text("Live")
                                .font(.caption.weight(.bold))
                        } else if let progress, progress.fraction > 0 {
                            Text(verbatim: "\(Int((progress.fraction * 100).rounded()))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .disabled(isOpening)
                .accessibilityIdentifier("addon_video_\(video.identity.id)")
            }
        }
    }

    private func videoSubtitle(video: HearthReadVideo, progress: AddonProgressEntry?) -> String {
        if video.isLive { return "Live" }
        if let season = video.season, let episode = video.episode {
            return "S\(season)E\(episode)"
        }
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
            .frame(width: 280, height: 420)
            .clipShape(RoundedRectangle(cornerRadius: 18))
        }
    }

    private func loadMetadata() async {
        isLoading = true
        errorMessage = nil
        blockedByPolicy = false
        do {
            metadata = try await app.addonReadCatalogs.fetchMetadata(
                baseURL: route.baseURL,
                identity: route.identity,
                context: app.addonProjectionContext(),
                http: app.http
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

    private func play(metadata: HearthReadMetadata, video: HearthReadVideo) async {
        let context = app.addonProjectionContext()
        guard context.policyGate.allows(identity: metadata.identity, minimumAge: metadata.minimumAge) else {
            blockedByPolicy = true
            return
        }
        isOpening = true
        errorMessage = nil
        let (answer, subtitles) = await app.addonReadCatalogs.fetchPlayback(
            baseURL: route.baseURL, video: video, context: context, http: app.http
        )
        isOpening = false
        guard let answer else {
            errorMessage = "No sources found for this"
            return
        }
        let resume = app.addonState.progress(for: video.identity)?.seconds ?? 0
        guard let playRoute = AddonReadCatalogStore.playRoute(
            baseURL: route.baseURL, metadata: metadata, video: video,
            answer: answer, subtitles: subtitles, resumeSeconds: resume
        ) else {
            errorMessage = "This source cannot be played here."
            return
        }
        router.play(playRoute)
    }
}
