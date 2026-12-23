import BackgroundTasks
import DenKit
import DenLibraryClient
import Foundation
import UserNotifications

@MainActor
protocol MobileNewEpisodeNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus
    func add(_ request: UNNotificationRequest) async throws
    func withdraw(_ identifier: String) async
}

@MainActor
struct SystemNewEpisodeNotificationCenter: MobileNewEpisodeNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await UNUserNotificationCenter.current().add(request)
    }

    func withdraw(_ identifier: String) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

/// Receives a tap on a new-episode notification. Set as the center's delegate at launch, so a tap that cold-starts
/// Den is delivered too.
final class MobileNotificationTapHandler: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        guard let url = MobileNewEpisodeNotifications.link(in: response.notification.request.content.userInfo)
        else { return }
        await MainActor.run { MobileAppRuntime.shared.route(url) }
    }
}

/// "New episode" while Den is closed: background app refresh runs the same new-episode pass Home
/// runs in front, and a newly found episode is a local notification ("Dexter: Resurrection S2E1 is out").
@MainActor
enum MobileNewEpisodeNotifications {
    /// Listed under `BGTaskSchedulerPermittedIdentifiers` in DenMobile-Info.plist.
    static let taskID = "fi.oxy.den.new-episodes"
    /// iOS decides when a refresh runs; this is the soonest Den asks for the next one.
    private static let interval: TimeInterval = 30 * 60

    /// Ask for the next background refresh. Repeating the request replaces the pending one.
    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            DenLog.shared.notice(.app, "new episodes: background refresh not scheduled: \(error)")
        }
    }

    /// Asks to notify once there is something a notification would be for: a followed series with an episode or a
    /// season on its way (`NewEpisodePolicy.comingUp`). Not at launch — a prompt before Den has shown why is a prompt
    /// people decline.
    static func requestPermissionIfUseful(_ airing: [TMDBID: SeriesAiring], hasFollowUpdates: Bool = false) async {
        guard hasFollowUpdates || !NewEpisodePolicy.comingUp(airing, now: Date()).isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            DenLog.shared.notice(.app, "new episodes: notification permission not asked: \(error)")
        }
    }

    /// The background refresh: one pass over the open library, a notification per episode it found new, and the
    /// next refresh asked for.
    static func backgroundRefresh() async {
        scheduleRefresh()
        let state = MobileAppRuntime.shared.state
        // The only chance a backgrounded Live Activity gets to learn of a pause or a new title on the TV.
        await MobileRemoteActivityCoordinator.shared.wake(state: state, reason: "background refresh")
        guard let library = state.pairedLibrarySession?.library ?? (state.isContinuingLocally ? state.localLibrary : nil)
        else { return }
        let context = MobileContentContext(state: state, library: library)
        let center = SystemNewEpisodeNotificationCenter()
        if let session = state.pairedLibrarySession, session.library === library,
           let profile = MobileFollowUpdateNotifications.profileKey(session) {
            await state.followUpdates.reconcile(state, library: library)
            guard !Task.isCancelled, state.pairedLibrarySession === session, session.library === library else { return }
            await MobileFollowUpdateNotifications.deliver(
                state.followUpdates.notificationCandidates(state, library: library),
                profile: profile, center: center
            )
        }
        await deliverNotifications(
            state: state, library: library, context: context, center: center
        )
    }

    /// Runs the production claim/delivery/commit transaction. The injected center keeps authorization, add
    /// failure and cancellation regressions deterministic without bypassing the real library/check path.
    static func deliverNotifications(state: MobileAppState, library: LibraryModel, context: MobileContentContext,
                                     center: any MobileNewEpisodeNotificationCenter) async {
        let sourceAuthority = state.playbackSourceAuthority(for: context)
        let fence = NotificationAuthorityFence(
            state: state, library: library, context: context, sourceAuthority: sourceAuthority
        )
        let claimed = await state.claimNewEpisodeNotifications(
            library: library, context: context,
            expectedSourceAuthority: sourceAuthority
        )
        let explicitlyFollowed = explicitlyFollowedSeriesIDs(for: state)
        for index in claimed.indices {
            guard fence.isCurrent, !Task.isCancelled else {
                for claim in claimed[index...] {
                    await state.completeNewEpisodeNotification(
                        claim.episode, delivered: false, context: context, sourceAuthority: sourceAuthority
                    )
                }
                return
            }
            let claim = claimed[index]
            let episode = claim.episode
            // An explicit follow is delivered by the follows-v1 batch above. Keep #566's inferred-series alert for
            // every other series, but do not present the same episode twice on this device.
            if explicitlyFollowed.contains(episode.series.rawValue) {
                await state.completeNewEpisodeNotification(
                    episode, delivered: false, context: context, sourceAuthority: sourceAuthority
                )
                continue
            }
            let delivered = await notify(
                episode, lease: claim.presentationLease, fence: fence, center: center
            )
            let receipt = await state.completeNewEpisodeNotification(
                episode, delivered: delivered, context: context, sourceAuthority: sourceAuthority
            )
            guard delivered else { continue }
            let retired = Task.isCancelled
                || !fence.isCurrent(claim.presentationLease, for: episode.identifier)
            guard retired || receipt == nil else { continue }
            await center.withdraw(notificationIdentifier(episode))
            if let receipt {
                await state.retractNewEpisodeNotification(
                    receipt, context: context, sourceAuthority: sourceAuthority
                )
            }
        }
    }

    private static func explicitlyFollowedSeriesIDs(for state: MobileAppState) -> Set<Int> {
        guard let follows = state.pairedLibrarySession?.playbackPreferences?.follows else { return [] }
        return Set(follows.keys.compactMap { key in
            guard let parsed = Follows.parse(key), parsed.kind == .tv else { return nil }
            return parsed.id
        })
    }

    private static func notify(_ new: NewEpisode, lease: LibraryModel.PresentationLease,
                               fence: NotificationAuthorityFence,
                               center: any MobileNewEpisodeNotificationCenter) async -> Bool {
        guard !Task.isCancelled, fence.isCurrent(lease, for: new.identifier),
              await center.authorizationStatus() == .authorized,
              !Task.isCancelled, fence.isCurrent(lease, for: new.identifier) else {
            return false
        }
        let request = UNNotificationRequest(identifier: notificationIdentifier(new),
                                            content: content(for: new), trigger: nil)
        do {
            try await center.add(request)
            guard !Task.isCancelled, fence.isCurrent(lease, for: new.identifier) else {
                await center.withdraw(request.identifier)
                return false
            }
            return true
        } catch {
            DenLog.shared.warning(.app, "new episodes: notification for \(new.code) not posted: \(error)")
            return false
        }
    }

    /// `userInfo` names the series by its `den://media/tv/<id>` link and nothing about the profile that found the
    /// episode: a tap opens the series in whichever profile is current.
    static func content(for new: NewEpisode) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "New episodes")
        content.body = String(localized: "\(new.title) \(new.code) is out")
        content.sound = .default
        if let url = DenContentLink.mediaURL(new.identifier, title: new.title) {
            content.userInfo = [linkKey: url.absoluteString]
        }
        return content
    }

    private nonisolated static let linkKey = "url"

    /// The series link a tapped notification carries, or nil for one without a valid Den media link.
    nonisolated static func link(in userInfo: [AnyHashable: Any]) -> URL? {
        guard let raw = userInfo[linkKey] as? String, let url = URL(string: raw),
              let link = DenContentLink.parse(url) else { return nil }
        switch link {
        case .media, .tab(.home): return url
        default: return nil
        }
    }

    private static func notificationIdentifier(_ new: NewEpisode) -> String {
        "new-episode-\(new.series.rawValue)-\(new.code)"
    }

    @MainActor
    private struct NotificationAuthorityFence {
        let state: MobileAppState
        let library: LibraryModel
        let context: MobileContentContext
        let sourceAuthority: MobilePlaybackSourceAuthority

        var isCurrent: Bool {
            context.isCurrent(in: state, library: library)
                && state.playbackSourceAuthority(for: context) == sourceAuthority
        }

        func isCurrent(_ lease: LibraryModel.PresentationLease, for id: MediaIdentifier) -> Bool {
            isCurrent && library.permitsPresentation(lease, for: id)
        }
    }
}
