import DenKit
import DenLibraryClient
import SwiftUI

struct MobileDownloadsView: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    @State private var retainedJobDownloads: [HearthJobsClient.Download]
    @State private var refreshFailure = false

    init(state: MobileAppState, session: PairedLibrarySession, library: LibraryModel) {
        self.state = state
        self.session = session
        self.library = library
        _retainedJobDownloads = State(initialValue: session.jobDownloads)
    }

    var body: some View {
        MobileHearthDownloadsView(
            state: state, session: session, library: library,
            downloads: refreshFailure ? retainedJobDownloads : session.jobDownloads,
            refreshFailed: refreshFailure, refresh: refreshDownloads
        )
        .task {
            await refreshDownloads()
            while !Task.isCancelled {
                let interval: Duration = session.jobDownloads.contains(where: {
                    $0.state == .queued || $0.state == .active
                }) ? .seconds(5) : .seconds(30)
                do { try await Task.sleep(for: interval) } catch { return }
                await refreshDownloads()
            }
        }
        .onChange(of: session.jobDownloads) { _, downloads in
            if !refreshFailure { retainedJobDownloads = downloads }
        }
    }

    @MainActor
    private func refreshDownloads() async {
        let priorJobs = session.jobDownloads
        let durable = await session.refreshDurableDownloads(from: library)
        switch durable {
        case .changed, .queued:
            retainedJobDownloads = session.jobDownloads
            refreshFailure = false
        case .updateRequired, .unavailable:
            retainedJobDownloads = priorJobs
            refreshFailure = true
        }
    }
}
