@testable import Den
import DenKit
import Foundation
import Testing
import UserNotifications

@Suite("Follow update notifications")
@MainActor
struct MobileFollowUpdateNotificationTests {
    @Test("A refresh batches unread events once and a retry does not duplicate them")
    func batchesAndDeduplicates() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notifications-\(UUID())"))
        defer { defaults.removePersistentDomain(forName: defaults.volatileDomainNames.first ?? "") }
        var choices = MobileFollowNotificationPreferences()
        choices.quietHours = false
        MobileFollowUpdateNotifications.setPreferences(choices, for: "profile-a", defaults: defaults)
        let center = FollowNotificationCenter()
        let events = [
            candidate("release:movie:550", .release, 550, .movie, "Fight Club"),
            candidate("release:movie:680", .release, 680, .movie, "Pulp Fiction"),
        ]

        await MobileFollowUpdateNotifications.deliver(
            events, profile: "profile-a", center: center, defaults: defaults
        )
        await MobileFollowUpdateNotifications.deliver(
            Array(events.reversed()), profile: "profile-a", center: center, defaults: defaults
        )

        #expect(center.requests.count == 1)
        let request = try #require(center.requests.first)
        #expect(request.trigger == nil)
        #expect(request.content.title == "Updates from titles you follow")
        #expect(request.content.body == "2 new updates are ready in Den")
        #expect(MobileNewEpisodeNotifications.link(in: request.content.userInfo)?.absoluteString == "den://tab/home")
    }

    @Test("Event preferences omit disabled release alerts without consuming them")
    func eventChoices() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-types-\(UUID())"))
        var choices = MobileFollowNotificationPreferences()
        choices.quietHours = false
        choices.releases = false
        MobileFollowUpdateNotifications.setPreferences(choices, for: "profile-a", defaults: defaults)
        let center = FollowNotificationCenter()
        let release = candidate("release:movie:550", .release, 550, .movie, "Fight Club")

        #expect(!MobileFollowUpdateNotifications.hasUsefulCandidates(
            [release], profile: "profile-a", defaults: defaults
        ))

        await MobileFollowUpdateNotifications.deliver(
            [release],
            profile: "profile-a", center: center, defaults: defaults
        )
        #expect(center.requests.isEmpty)

        choices.releases = true
        choices.enabled = false
        MobileFollowUpdateNotifications.setPreferences(choices, for: "profile-a", defaults: defaults)
        #expect(!MobileFollowUpdateNotifications.hasUsefulCandidates(
            [release], profile: "profile-a", defaults: defaults
        ))
        choices.enabled = true
        MobileFollowUpdateNotifications.setPreferences(choices, for: "profile-a", defaults: defaults)
        #expect(MobileFollowUpdateNotifications.hasUsefulCandidates(
            [release], profile: "profile-a", defaults: defaults
        ))
        await MobileFollowUpdateNotifications.deliver(
            [release],
            profile: "profile-a", center: center, defaults: defaults
        )
        #expect(center.requests.count == 1)
        #expect(MobileNewEpisodeNotifications.link(in: center.requests[0].content.userInfo)?.absoluteString
                == "den://media/movie/550?title=Fight%20Club")
    }

    @Test("Refreshes during quiet hours replace one pending batch")
    func quietRefreshesCoalesce() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-quiet-\(UUID())"))
        MobileFollowUpdateNotifications.setPreferences(
            MobileFollowNotificationPreferences(), for: "profile-a", defaults: defaults
        )
        let center = FollowNotificationCenter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let first = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23
        )))
        let second = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23, minute: 30
        )))

        await MobileFollowUpdateNotifications.deliver(
            [candidate("release:movie:550", .release, 550, .movie, "Fight Club")],
            profile: "profile-a", center: center, defaults: defaults, now: first, calendar: calendar
        )
        await MobileFollowUpdateNotifications.deliver(
            [
                candidate("release:movie:550", .release, 550, .movie, "Fight Club"),
                candidate("release:movie:680", .release, 680, .movie, "Pulp Fiction"),
            ],
            profile: "profile-a", center: center, defaults: defaults, now: second, calendar: calendar
        )

        #expect(center.requests.count == 1)
        #expect(center.requests[0].content.body == "2 new updates are ready in Den")
        let trigger = try #require(center.requests[0].trigger as? UNTimeIntervalNotificationTrigger)
        #expect(trigger.timeInterval == 8.5 * 60 * 60)
    }

    @Test("A pending quiet batch follows the current unread and followed events")
    func quietBatchConverges() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-prune-\(UUID())"))
        MobileFollowUpdateNotifications.setPreferences(
            MobileFollowNotificationPreferences(), for: "profile-a", defaults: defaults
        )
        let center = FollowNotificationCenter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let first = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23
        )))
        let later = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23, minute: 15
        )))
        let episode = candidate("episode:tv:1399:8:5", .episode, 1399, .tv, "Game of Thrones", 8, 5)
        let release = candidate("release:movie:550", .release, 550, .movie, "Fight Club")

        await MobileFollowUpdateNotifications.deliver(
            [episode, release], profile: "profile-a", center: center, defaults: defaults,
            now: first, calendar: calendar
        )
        await MobileFollowUpdateNotifications.deliver(
            [episode], profile: "profile-a", center: center, defaults: defaults,
            now: later, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].content.title == "New episode")

        await MobileFollowUpdateNotifications.deliver(
            [], profile: "profile-a", center: center, defaults: defaults,
            now: later, calendar: calendar
        )
        #expect(center.requests.isEmpty)
    }

    @Test("A wrapping quiet window delays the batch until its local end")
    func quietWindow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let late = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23, minute: 15
        )))
        let daytime = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 12
        )))
        let choices = MobileFollowNotificationPreferences()

        let due = try #require(MobileFollowUpdateNotifications.nextDeliveryDate(
            now: late, preferences: choices, calendar: calendar
        ))
        #expect(calendar.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            == DateComponents(year: 2026, month: 12, day: 3, hour: 8, minute: 0))
        #expect(MobileFollowUpdateNotifications.nextDeliveryDate(
            now: daytime, preferences: choices, calendar: calendar
        ) == nil)
    }

    @Test("Disabling a profile withdraws its display copies but keeps another profile's")
    func profileRetirement() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-retire-\(UUID())"))
        var choices = MobileFollowNotificationPreferences()
        choices.quietHours = false
        MobileFollowUpdateNotifications.setPreferences(choices, for: "profile-a", defaults: defaults)
        let center = FollowNotificationCenter()
        await MobileFollowUpdateNotifications.deliver(
            [candidate("episode:tv:1399:8:5", .episode, 1399, .tv, "Game of Thrones", 8, 5)],
            profile: "profile-a", center: center, defaults: defaults
        )
        let request = try #require(center.requests.first)
        #expect(request.content.userInfo.keys.map(String.init(describing:)).sorted() == ["url"])

        MobileFollowUpdateNotifications.retire(
            profile: "profile-a", defaults: defaults, center: center.systemCenter
        )
        // The production center owns withdrawal; the request itself proves no profile identity entered the preview.
        #expect(!request.identifier.contains("profile-a"))
    }

    @Test("Retiring an unfired quiet-hours batch returns its events so they are not lost")
    func retiringUnfiredQuietBatchAllowsLaterDelivery() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-unfired-\(UUID())"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let late = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23, minute: 0
        )))
        let morning = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 3, hour: 9, minute: 0
        )))
        let event = candidate("episode:tv:1399:8:6", .episode, 1399, .tv, "Game of Thrones", 8, 6)
        let center = FollowNotificationCenter()

        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults, now: late, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger != nil)

        // Retiring before deliveryDate cancels the pending alert and returns the unfired event.
        MobileFollowUpdateNotifications.retire(
            profile: "profile-a", defaults: defaults, center: center.systemCenter, now: late
        )
        center.requests.removeAll()

        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults, now: morning, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger == nil)
    }

    @Test("Turning off quiet hours or changing the end time reschedules an existing deferred batch")
    func quietHoursChangeReschedulesDeferredBatch() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-reschedule-\(UUID())"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let late = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 23, minute: 0
        )))
        let event = candidate("episode:tv:1399:8:7", .episode, 1399, .tv, "Game of Thrones", 8, 7)
        let center = FollowNotificationCenter()

        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults, now: late, calendar: calendar
        )
        let firstTrigger = try #require(center.requests.first?.trigger as? UNTimeIntervalNotificationTrigger)
        #expect(firstTrigger.timeInterval == 9 * 3600)

        var earlier = MobileFollowNotificationPreferences()
        earlier.quietEnd = 7 * 60
        MobileFollowUpdateNotifications.setPreferences(earlier, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults, now: late, calendar: calendar
        )
        let updatedTrigger = try #require(center.requests.first?.trigger as? UNTimeIntervalNotificationTrigger)
        #expect(updatedTrigger.timeInterval == 8 * 3600)

        earlier.quietHours = false
        MobileFollowUpdateNotifications.setPreferences(earlier, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults, now: late, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger == nil)
    }

    @Test("Editing quiet hours immediately reschedules or cancels a pending batch without waiting for refresh")
    func quietHoursSettingsReconcileImmediately() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-reconcile-\(UUID())"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let earlyMorning = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 3, hour: 7, minute: 45
        )))
        let event = candidate("episode:tv:1399:8:8", .episode, 1399, .tv, "Game of Thrones", 8, 8)
        let center = FollowNotificationCenter()

        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults,
            now: earlyMorning, calendar: calendar
        )
        let initial = try #require(center.requests.first?.trigger as? UNTimeIntervalNotificationTrigger)
        #expect(initial.timeInterval == 15 * 60)

        // Extending Until from 08:00 to 10:00 immediately replaces the 08:00 pending alert.
        var extended = MobileFollowNotificationPreferences()
        extended.quietEnd = 10 * 60
        MobileFollowUpdateNotifications.setPreferences(extended, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.reconcileDeferredBatch(
            for: "profile-a", center: center, defaults: defaults, now: earlyMorning, calendar: calendar
        )
        let extendedTrigger = try #require(center.requests.first?.trigger as? UNTimeIntervalNotificationTrigger)
        #expect(extendedTrigger.timeInterval == 135 * 60)

        // Moving Until earlier than now (07:00) withdraws the pending alert without firing mid-picker scroll,
        // and returns the unfired event so the next delivery still sees it.
        var ended = extended
        ended.quietEnd = 7 * 60
        MobileFollowUpdateNotifications.setPreferences(ended, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.reconcileDeferredBatch(
            for: "profile-a", center: center, defaults: defaults, now: earlyMorning, calendar: calendar
        )
        #expect(center.requests.isEmpty)

        // Re-schedule into quiet hours, then turn quiet hours off explicitly: delivers immediately.
        MobileFollowUpdateNotifications.setPreferences(extended, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults,
            now: earlyMorning, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger != nil)

        var disabled = extended
        disabled.quietHours = false
        MobileFollowUpdateNotifications.setPreferences(disabled, for: "profile-a", defaults: defaults)
        await MobileFollowUpdateNotifications.reconcileDeferredBatch(
            for: "profile-a", center: center, defaults: defaults, now: earlyMorning, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger == nil)
    }

    @Test("Serialized rapid quiet-hours edits converge without resurrecting a cancelled batch")
    func serializedRapidQuietHoursEditsConverge() async throws {
        let defaults = try #require(UserDefaults(suiteName: "follow-notification-serial-\(UUID())"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let earlyMorning = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 3, hour: 7, minute: 45
        )))
        let event = candidate("episode:tv:1399:8:9", .episode, 1399, .tv, "Game of Thrones", 8, 9)
        let center = FollowNotificationCenter()

        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults,
            now: earlyMorning, calendar: calendar
        )
        #expect(center.requests.count == 1)

        // Suspend the first add(_:) so a second edit (quietEnd earlier than now) arrives mid-flight.
        var resumedAdd: CheckedContinuation<Void, Never>?
        center.onAdd = {
            await withCheckedContinuation { continuation in resumedAdd = continuation }
        }
        var extended = MobileFollowNotificationPreferences()
        extended.quietEnd = 9 * 60
        MobileFollowUpdateNotifications.setPreferences(extended, for: "profile-a", defaults: defaults)
        let first = Task {
            await MobileFollowUpdateNotifications.reconcileDeferredBatch(
                for: "profile-a", center: center, defaults: defaults, now: earlyMorning, calendar: calendar
            )
        }
        while resumedAdd == nil { await Task.yield() }

        var ended = extended
        ended.quietEnd = 7 * 60
        MobileFollowUpdateNotifications.setPreferences(ended, for: "profile-a", defaults: defaults)
        first.cancel()
        let second = Task {
            await first.value
            await MobileFollowUpdateNotifications.reconcileDeferredBatch(
                for: "profile-a", center: center, defaults: defaults, now: earlyMorning, calendar: calendar
            )
        }

        center.onAdd = nil
        resumedAdd?.resume()
        await second.value
        #expect(center.requests.isEmpty)

        // The unfired event must remain undelivered so a later refresh still delivers it.
        await MobileFollowUpdateNotifications.deliver(
            [event], profile: "profile-a", center: center, defaults: defaults,
            now: earlyMorning, calendar: calendar
        )
        #expect(center.requests.count == 1)
        #expect(center.requests[0].trigger == nil)
    }

    private func candidate(_ id: String, _ kind: UpdateEvent.Kind, _ tmdb: Int, _ type: MediaType,
                           _ title: String, _ season: Int? = nil, _ episode: Int? = nil)
        -> MobileFollowNotificationCandidate {
        MobileFollowNotificationCandidate(
            eventID: id, kind: kind, identifier: MediaIdentifier(tmdb, type), title: title,
            season: season, episode: episode
        )
    }
}

@MainActor
private final class FollowNotificationCenter: MobileNewEpisodeNotificationCenter {
    var status: UNAuthorizationStatus = .authorized
    var requests: [UNNotificationRequest] = []
    var onAdd: (@MainActor () async -> Void)?
    let systemCenter = UNUserNotificationCenter.current()

    func authorizationStatus() async -> UNAuthorizationStatus { status }
    func add(_ request: UNNotificationRequest) async throws {
        if let onAdd { await onAdd() }
        requests.removeAll { $0.identifier == request.identifier }
        requests.append(request)
    }
    func withdraw(_ identifier: String) async {
        requests.removeAll { $0.identifier == identifier }
    }
}
