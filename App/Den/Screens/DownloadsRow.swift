import DenKit
import SwiftUI

/// The downloads shelf on Home: what Hearth is preparing and what is ready to watch.
///
/// Hidden entirely when nothing is queued: an empty shelf on every launch would be a permanent reminder
/// of a feature most sessions don't use.
struct DownloadsRow: View {
    let entries: [DownloadQueue.Entry]
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        Group {
            if app.canManageDownloads {
                downloadsContent
            }
        }
    }

    private var downloadsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.downloads.isDownloadingAnything ? "Downloading" : "Downloads")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(app.downloads.isDownloadingAnything
                     ? "Hearth is preparing these — you can close Den, they keep going."
                     : "Your download history is kept by Hearth.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.leading, 8)
            FocusMemoryRow(
                items: entries.map(\.id), itemWidth: 360, itemHeight: 270,
                accessibilityID: { "download_\($0)" },
                accessibilityLabel: { id in
                    guard let entry = entries.first(where: { $0.id == id }) else { return "" }
                    return Self.voiceOverLabel(entry, status: app.downloads.status(id))
                },
                onSelect: { id in
                    router.push(DownloadRoute(id: id))
                },
                content: { id, focused in
                    if let entry = entries.first(where: { $0.id == id }) {
                        DownloadCard(entry: entry, status: app.downloads.status(id), focused: focused)
                    }
                })
            .itemMenu { id in
                guard let entry = entries.first(where: { $0.id == id }) else { return UIMenu(children: []) }
                var actions: [UIMenuElement] = []
                if entry.jobActions?.contains("retry") == true {
                    actions.append(UIAction(title: "Retry", image: UIImage(systemName: "arrow.clockwise")) { _ in
                        Task { await app.downloads.retryDurable(id) }
                    })
                }
                if entry.jobActions?.contains("cancel") == true {
                    actions.append(UIAction(title: "Cancel download", image: UIImage(systemName: "xmark.circle"),
                                            attributes: .destructive) { _ in
                        Task { await app.downloads.cancelDurable(id) }
                    })
                    if entry.jobRequestKind == "season" {
                        actions.append(UIAction(title: "Cancel season", image: UIImage(systemName: "xmark.circle.fill"),
                                                attributes: .destructive) { _ in
                            Task { await app.downloads.cancelDurable(id, wholeRequest: true) }
                        })
                    }
                }
                return UIMenu(children: actions)
            }
            .frame(height: 270 + 56)
        }
        .accessibilityIdentifier("downloads_row")
    }

    /// Spoken as one sentence, because the hosting `FocusMemoryRow` cell is the accessibility element.
    static func voiceOverLabel(_ entry: DownloadQueue.Entry, status: DownloadQueue.Status) -> String {
        var parts = [entry.title]
        if let coordinate = entry.coordinate { parts.append(coordinate) }
        parts.append(statusSummary(status, spoken: true))
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The compact shelf answer: activity + progress. `spoken` avoids VoiceOver reading `%` inconsistently.
    static func statusSummary(_ status: DownloadQueue.Status, spoken: Bool = false) -> String {
        guard let progress = progressLabel(status, spoken: spoken) else { return activityLabel(status) }
        return activityLabel(status) + (spoken ? ", " : " · ") + progress
    }

    static func activityLabel(_ status: DownloadQueue.Status) -> String {
        status.shelfLabel
    }

    static func progressLabel(_ status: DownloadQueue.Status, spoken: Bool = false) -> String? {
        guard let progress = status.progress, progress > 0 else { return nil }
        let amount = Int(min(progress, 1) * 100)
        return spoken ? "\(amount) percent" : "\(amount)%"
    }
}

private struct DownloadCard: View {
    let entry: DownloadQueue.Entry
    let status: DownloadQueue.Status
    let focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PosterImage(url: entry.jobArtworkURL, title: entry.title, aspect: 16.0 / 9.0)
                .frame(width: 360, height: 202)
                .overlay(alignment: .bottomLeading) {
                    if let coordinate = entry.coordinate {
                        Text(coordinate)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let progress = DownloadsRow.progressLabel(status) {
                        Text(progress)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress = status.progress, progress > 0 {
                        ProgressBar(value: min(progress, 1)).frame(height: 5)
                            .padding(ArtworkFocus.contentInset)
                    }
                }
                .stillFocusLift(focused, scale: 1.06)
            Text(entry.title.isEmpty ? "Download" : entry.title)
                .font(.callout).lineLimit(1).frame(width: 360, alignment: .leading)
            Text(DownloadsRow.activityLabel(status))
                .font(.caption)
                .foregroundStyle(DownloadQueue.isTrouble(status) ? Color.orange : .secondary)
                .lineLimit(1).frame(width: 360, alignment: .leading)
        }
    }
}

/// Everything about one durable download, with an explicit route to the movie or series page.
struct DownloadDetailsView: View {
    let entryID: String
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        Group {
            if !app.canManageDownloads {
                VStack(spacing: 18) {
                    Image(systemName: "person.crop.circle.badge.xmark").font(.system(size: 56))
                    Text("Downloads belong to the Owner profile.").font(.title3)
                }
            } else if let entry = app.downloads.entries.first(where: { $0.id == entryID }) {
                content(entry, status: app.downloads.status(entryID))
            } else {
                VStack(spacing: 18) {
                    Image(systemName: "checkmark.circle").font(.system(size: 56))
                    Text("This download is no longer in the queue.").font(.title3)
                }
            }
        }
        .accessibilityIdentifier("download_details")
    }

    private func content(_ entry: DownloadQueue.Entry, status: DownloadQueue.Status) -> some View {
        ScrollView {
            HStack(alignment: .top, spacing: 48) {
                PosterImage(url: entry.jobArtworkURL, title: entry.title, aspect: 16.0 / 9.0)
                    .frame(width: 520, height: 292)

                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title.isEmpty ? "Download" : entry.title)
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                        if let coordinate = entry.coordinate {
                            Text(coordinate).font(.title3).foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(DownloadsRow.statusSummary(status))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(DownloadQueue.isTrouble(status) ? Color.orange : .primary)
                            .accessibilityIdentifier("download_detail_status")
                        if let progress = status.progress, progress > 0 {
                            ProgressBar(value: min(progress, 1)).frame(maxWidth: 620).frame(height: 8)
                                .accessibilityLabel("Download progress")
                                .accessibilityValue("\(Int(min(progress, 1) * 100)) percent")
                        }
                    }

                    details(entry, status: status)

                    if let identifier = entry.identifier {
                        Button {
                            router.push(identifier)
                        } label: {
                            Label(identifier.mediaType == .tv ? "Go to Series" : "Go to Movie",
                                  systemImage: "rectangle.stack")
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("download_go_to_title")
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 70)
            .padding(.vertical, 60)
        }
    }

    private func details(_ entry: DownloadQueue.Entry, status: DownloadQueue.Status) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(DownloadQueue.facts(entry, status: status, now: Date()).enumerated()), id: \.offset) {
                Text($0.element)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("download_detail_metadata")
    }
}
