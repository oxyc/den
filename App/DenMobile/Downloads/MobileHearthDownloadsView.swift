import DenKit
import DenLibraryClient
import SwiftUI

/// Durable Hearth projection. It renders only public target descriptors and advertised actions; no provider or
/// legacy queue value crosses this view boundary.
struct MobileHearthDownloadsView: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    let downloads: [HearthJobsClient.Download]
    let refreshFailed: Bool
    let refresh: @MainActor () async -> Void

    var body: some View {
        List {
            if refreshFailed {
                Section {
                    Label("Downloads couldn’t be refreshed. The shown history may be out of date.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(MobileTheme.danger)
                    Button("Retry") { Task { await refresh() } }.buttonStyle(.bordered)
                }
            }
            if downloads.isEmpty {
                ContentUnavailableView(
                    "No Downloads", systemImage: "arrow.down.circle",
                    description: Text("Choose Download on a movie, episode, or season. Hearth keeps working after Den closes.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(downloads) { download in
                    NavigationLink {
                        MobileHearthDownloadDetailView(
                            download: download, state: state, session: session, library: library
                        )
                    } label: {
                        MobileHearthDownloadRow(download: download)
                    }
                    .accessibilityIdentifier("mobile_job_\(download.referenceId)")
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await refresh() }
        .navigationTitle("Downloads")
        .background(MobileTheme.background)
    }
}

private struct MobileHearthDownloadRow: View {
    let download: HearthJobsClient.Download

    var body: some View {
        HStack(spacing: 14) {
            MobileArtwork(url: artworkURL, title: download.name)
                .frame(width: 72, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(download.name).font(.headline).lineLimit(2)
                if let videoTitle = download.videoTitle, !videoTitle.isEmpty {
                    Text(videoTitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                if let coordinate { Text(coordinate).font(.caption).foregroundStyle(.secondary) }
                Label(status, systemImage: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(download.state == .failed ? MobileTheme.danger : MobileTheme.muted)
                if let progress = download.progress, progress > 0, progress < 1 {
                    ProgressView(value: progress)
                        .accessibilityLabel("Download progress")
                        .accessibilityValue(Text(progress, format: .percent))
                }
            }
            .padding(.vertical, 5)
        }
        .accessibilityElement(children: .combine)
    }

    private var artworkURL: URL? {
        ["poster", "background", "banner"].compactMap { download.artwork[$0] }.compactMap(URL.init(string:)).first
    }

    private var coordinate: String? {
        if download.requestKind == "season", download.episode == nil, let season = download.season {
            return "Season \(season)"
        }
        guard let season = download.season, let episode = download.episode else { return nil }
        return "Season \(season), Episode \(episode)"
    }

    private var status: String {
        switch download.state {
        case .queued: "Queued"
        case .wanted: "Waiting for a release"
        case .active:
            download.progress.map { "Downloading · \($0.formatted(.percent.precision(.fractionLength(0))))" }
                ?? "Downloading"
        case .failed: "Failed"
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        }
    }

    private var icon: String {
        switch download.state {
        case .queued: "clock"
        case .wanted: "calendar.badge.clock"
        case .active: "arrow.down.circle"
        case .failed: "exclamationmark.triangle"
        case .completed: "checkmark.circle.fill"
        case .cancelled: "xmark.circle"
        }
    }
}

private struct MobileHearthDownloadDetailView: View {
    let download: HearthJobsClient.Download
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    @State private var mutating = false
    @State private var notice: String?

    var body: some View {
        List {
            Section { MobileHearthDownloadRow(download: live) }
            Section("Details") {
                LabeledContent("Started", value: live.requestedAt.formatted(date: .abbreviated, time: .shortened))
                if live.requestKind == "season" { LabeledContent("Intent", value: "Season") }
                if let completed = live.completedBytes {
                    LabeledContent("Downloaded", value: ByteCountFormatter.string(
                        fromByteCount: completed, countStyle: .file
                    ))
                }
            }
            if let identifier = live.mediaIdentifier,
               let lease = library.presentationLease(for: identifier), library.permitsPresentation(lease) {
                Section {
                    NavigationLink {
                        MobileDetailView(
                            state: state, library: library,
                            item: MediaItem(identifier: identifier, title: live.name, overview: "",
                                            posterPath: nil, backdropPath: nil, voteAverage: 0,
                                            releaseDate: nil, genreIDs: []),
                            allowsDiscovery: true,
                            context: MobileContentContext(state: state, library: library),
                            initialEpisode: coordinate
                        )
                        .mobilePresentationRoute()
                    } label: {
                        Label("Open Title", systemImage: "rectangle.stack")
                    }
                }
            }
            if live.canRetry {
                Section {
                    Button("Retry", systemImage: "arrow.clockwise") { run { await retry() } }
                        .disabled(mutating)
                }
            }
            if live.canCancel {
                Section {
                    Button(
                        live.episode != nil || live.requestKind == "season" ? "Cancel Episode" : "Cancel Download",
                        role: .destructive
                    ) { run { await cancel(wholeRequest: false) } }
                        .disabled(mutating)
                    if live.requestKind == "season" {
                        Button("Cancel Season", role: .destructive) { run { await cancel(wholeRequest: true) } }
                            .disabled(mutating)
                    }
                } footer: {
                    Text("Hearth stops shared work only when no other request still needs it.")
                }
            }
            if let notice {
                Section { Label(notice, systemImage: "exclamationmark.triangle.fill").foregroundStyle(MobileTheme.danger) }
            }
        }
        .navigationTitle("Download")
    }

    private var live: HearthJobsClient.Download {
        session.jobDownloads.first { $0.referenceId == download.referenceId } ?? download
    }

    private var coordinate: EpisodeCoord? {
        guard let season = live.season, let episode = live.episode else { return nil }
        return EpisodeCoord(season: season, episode: episode)
    }

    private func run(_ operation: @escaping @MainActor () async -> Void) {
        mutating = true
        notice = nil
        Task { await operation(); mutating = false }
    }

    private func retry() async {
        if await session.retryDurableDownload(live, from: library) != .changed {
            notice = "The download could not be retried. Refresh and try again."
        }
    }

    private func cancel(wholeRequest: Bool) async {
        if await session.cancelDurableDownload(live, wholeRequest: wholeRequest, from: library) != .changed {
            notice = "The download could not be cancelled. Refresh and try again."
        }
    }
}
