import DenKit
import Foundation
import Observation

/// Durable Hearth downloads observed for tvOS presentation.
///
/// Hearth owns job scheduling, execution, retries, and retention. This model observes Hearth's
/// durable job read model while the app is foregrounded, projects entries for the Home shelf and
/// title pages, and forwards explicit start, retry, and cancel actions.
@MainActor
@Observable
final class DownloadQueue {
    var entries: [Entry] = []
    var statuses: [String: Status] = [:]
    var durableDownloads: [HearthJobsClient.Download] = []
    var jobsUpdateRequired: Int?
    /// One line of download news for the shell to show when a durable download finishes.
    var announcement: String?

    @ObservationIgnored var hasReconciledDurableSnapshot = false
    @ObservationIgnored var jobs: HearthJobsClient?
    @ObservationIgnored var jobManifests: @MainActor () -> [URL] = { [] }
    @ObservationIgnored var jobLocale: @MainActor () -> String = { Locale.current.identifier }
    /// What a device calls itself in the library's `devices` group (also used for Play-Elsewhere notices).
    @ObservationIgnored var deviceName: (@MainActor (String) -> String?) = { _ in nil }
    /// Profile authorization checked before starting or continuing background observation.
    @ObservationIgnored var pollingAllowed: (@MainActor () -> Bool) = { true }
    @ObservationIgnored var jobObserver: Task<Void, Never>?
    @ObservationIgnored private var pollsWhileForegrounded = false
    @ObservationIgnored fileprivate(set) var pausedForPlayback = false
    @ObservationIgnored let diagnostics: DenLog

    init(diagnostics: DenLog = .shared) {
        self.diagnostics = diagnostics
    }

    func startPolling() {
        guard pollingAllowed() else {
            stopPolling()
            return
        }
        pollsWhileForegrounded = true
        if !pausedForPlayback {
            startJobObservation()
        }
    }

    func stopPolling() {
        pollsWhileForegrounded = false
        jobObserver?.cancel()
        jobObserver = nil
    }

    /// Pause foreground observation while the player is up, and resume when playback closes.
    func setPlayerShown(_ shown: Bool) {
        guard pausedForPlayback != shown else { return }
        pausedForPlayback = shown
        if shown {
            jobObserver?.cancel()
            jobObserver = nil
        } else if pollsWhileForegrounded, pollingAllowed() {
            startJobObservation()
        }
    }

    /// Stop showing the completion banner once it has been on screen long enough to read.
    func clearAnnouncement() {
        announcement = nil
    }
}
