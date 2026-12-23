import DenKit
import SwiftUI

/// One quiet line on a detail page saying what this title has downloading.
///
/// Renders nothing when the title has nothing queued.
struct TitleDownloadsNote: View {
    let entries: [DownloadQueue.Entry]
    @Environment(AppModel.self) private var app

    var body: some View {
        let summary = Self.summary(entries: entries.map { ($0, app.downloads.status($0.id).state) })
        if !summary.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label(summary, systemImage: "arrow.down.circle")
                    .font(.callout)
                    .accessibilityIdentifier("title_downloads_note")
                ForEach(Self.details(entries.map { ($0, app.downloads.status($0.id)) }, now: Date()), id: \.self) {
                    Text($0).font(.caption).lineLimit(2)
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    static let detailedLimit = 3

    static func details(_ items: [(entry: DownloadQueue.Entry, status: DownloadQueue.Status)],
                        now: Date) -> [String] {
        let live = items.filter { $0.status.state.isInFlight }
        guard !live.isEmpty, live.count <= detailedLimit else { return [] }
        return live.map { item in
            let line = ([DownloadQueue.headline(item.status)]
                        + DownloadQueue.facts(item.entry, status: item.status, now: now)).joined(separator: " · ")
            return [item.entry.coordinate, line].compactMap { $0 }.joined(separator: ": ")
        }
    }

    static func summary(_ states: [DownloadQueue.State]) -> String {
        var moving = 0, ready = 0, stuck = 0
        for state in states {
            switch state {
            case .starting, .fetching: moving += 1
            case .ready: ready += 1
            case .notStarted, .unreachable, .failed: stuck += 1
            case .noWorkingRelease, .cancelled: break
            }
        }
        var clauses: [String] = []
        if moving > 0 {
            clauses.append("Downloading \(moving) — you can close Den, it keeps going.")
        }
        if ready > 0 {
            clauses.append("\(ready) ready to play.")
        }
        if stuck > 0 {
            clauses.append("\(stuck) couldn’t be started.")
        }
        return clauses.joined(separator: " ")
    }

    static func summary(entries items: [(entry: DownloadQueue.Entry, state: DownloadQueue.State)]) -> String {
        var clauses = [summary(items.map(\.state))]
        let waiting = items.filter { $0.state == .noWorkingRelease }.map(\.entry)
        if waiting.count == 1, let entry = waiting.first {
            clauses.append("Waiting for a source" + (entry.coordinate.map { " for \($0)" } ?? "") + ".")
        } else if waiting.count > 1 {
            clauses.append("Waiting for a source for \(waiting.count) episodes.")
        }
        return clauses.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
