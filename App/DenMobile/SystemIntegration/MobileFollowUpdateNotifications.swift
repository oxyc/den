import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import UserNotifications

/// This device's notification choices for one profile. The inbox and its marks remain synchronized; notification
/// delivery is deliberately local because only the device that has permission can decide whether it should alert.
struct MobileFollowNotificationPreferences: Codable, Equatable, Sendable {
    var enabled = true
    var episodes = true
    var returns = true
    var releases = true
    var quietHours = true
    /// Minutes after local midnight. A wrapping interval such as 22:00–08:00 is supported.
    var quietStart = 22 * 60
    var quietEnd = 8 * 60

    func includes(_ kind: UpdateEvent.Kind) -> Bool {
        switch kind {
        case .episode: episodes
        case .returns: returns
        case .release: releases
        }
    }
}

struct MobileFollowNotificationCandidate: Equatable, Sendable {
    let eventID: String
    let kind: UpdateEvent.Kind
    let identifier: MediaIdentifier
    let title: String
    let season: Int?
    let episode: Int?
}

/// Batches the already-derived follows-v1 updates into one local notification. No follow or viewing data leaves the
/// device: public facts are reconciled by Den, and the system receives only the display copy it is asked to show.
@MainActor
enum MobileFollowUpdateNotifications {
    private static let preferencesPrefix = "den.follow-notifications.preferences."
    private static let deliveredPrefix = "den.follow-notifications.delivered."
    private static let requestsPrefix = "den.follow-notifications.requests."
    private static let deferredPrefix = "den.follow-notifications.deferred."
    private static let retention: TimeInterval = 180 * 86_400
    private static let deliveredLimit = 2_000
    private static let requestLimit = 100

    static func profileKey(_ session: PairedLibrarySession) -> String? {
        if let profile = session.activeProfile {
            guard profile.role != .visitor else { return nil }
            return "\(session.namespaceID):\(profile.id.rawValue)"
        }
        guard session.profileChoices.isEmpty else { return nil }
        return "\(session.namespaceID):legacy"
    }

    static func preferences(for profile: String, defaults: UserDefaults = .standard)
        -> MobileFollowNotificationPreferences {
        guard let data = defaults.data(forKey: preferencesPrefix + storageID(profile)),
              let value = try? JSONDecoder().decode(MobileFollowNotificationPreferences.self, from: data)
        else { return MobileFollowNotificationPreferences() }
        return value
    }

    static func setPreferences(_ value: MobileFollowNotificationPreferences, for profile: String,
                               defaults: UserDefaults = .standard) {
        let previous = preferences(for: profile, defaults: defaults)
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: preferencesPrefix + storageID(profile))
        let restrictedKind = (previous.episodes && !value.episodes)
            || (previous.returns && !value.returns)
            || (previous.releases && !value.releases)
        if !value.enabled || restrictedKind { retire(profile: profile, defaults: defaults) }
    }

    /// Reconcile an already-scheduled quiet-hours batch immediately when quiet-hours preferences change, so the
    /// pending `UNNotificationRequest` does not wait for a later background refresh to reschedule or cancel.
    static func reconcileDeferredBatch(
        for profile: String,
        center: any MobileNewEpisodeNotificationCenter = SystemNewEpisodeNotificationCenter(),
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async {
        let choices = preferences(for: profile, defaults: defaults)
        guard choices.enabled,
              let pending = deferredBatch(profile: profile, defaults: defaults, now: now)
        else { return }
        let active = pending.candidates.filter { choices.includes($0.kind) }
        let deferredID = deferredRequestIdentifier(profile: profile)
        let deliveryDate = nextDeliveryDate(now: now, preferences: choices, calendar: calendar)
        if let deliveryDate {
            guard deliveryDate != pending.deliveryDate else { return }
            let authorization = await center.authorizationStatus()
            guard !Task.isCancelled else { return }
            guard !active.isEmpty, authorization == .authorized || authorization == .provisional else {
                await cancelDeferredBatch(pending, profile: profile, center: center, defaults: defaults, now: now)
                return
            }
            let trigger = UNTimeIntervalNotificationTrigger(
                timeInterval: max(1, deliveryDate.timeIntervalSince(now)), repeats: false
            )
            let request = UNNotificationRequest(
                identifier: deferredID, content: content(for: active), trigger: trigger
            )
            do {
                try await center.add(request)
                rememberDeferred(active, deliveryDate: deliveryDate, profile: profile, defaults: defaults)
                remember(events: active.map(\.eventID), request: deferredID, profile: profile,
                         defaults: defaults, now: now)
            } catch {
                DenLog.shared.warning(.app, "follow updates: quiet batch not rescheduled: \(error)")
            }
            return
        }
        await cancelDeferredBatch(pending, profile: profile, center: center, defaults: defaults, now: now)
        guard !Task.isCancelled else { return }
        if !choices.quietHours, !active.isEmpty {
            await deliver(active, profile: profile, center: center, defaults: defaults, now: now, calendar: calendar)
        }
    }

    static func hasUsefulCandidates(_ candidates: [MobileFollowNotificationCandidate], profile: String,
                                    defaults: UserDefaults = .standard) -> Bool {
        let choices = preferences(for: profile, defaults: defaults)
        return choices.enabled && candidates.contains { choices.includes($0.kind) }
    }

    static func requestPermission() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            DenLog.shared.notice(.app, "follow updates: notification permission not asked: \(error)")
        }
    }

    static func deliver(_ candidates: [MobileFollowNotificationCandidate], profile: String,
                        center: any MobileNewEpisodeNotificationCenter,
                        defaults: UserDefaults = .standard, now: Date = Date(),
                        calendar: Calendar = .current) async {
        let choices = preferences(for: profile, defaults: defaults)
        let previous = deferredBatch(profile: profile, defaults: defaults, now: now)
        let deferredID = deferredRequestIdentifier(profile: profile)
        let active = choices.enabled ? candidates.filter { choices.includes($0.kind) } : []
        let current = Dictionary(active.map { ($0.eventID, $0) }, uniquingKeysWith: { _, latest in latest })
        let retained = previous?.candidates.compactMap { current[$0.eventID] } ?? []
        let delivered = deliveredEvents(profile: profile, defaults: defaults, now: now)
        let due = active.filter { delivered[$0.eventID] == nil }
        let batch = merge(retained, due)
        if previous != nil, batch.isEmpty {
            await center.withdraw(deferredID)
            defaults.removeObject(forKey: deferredPrefix + storageID(profile))
            return
        }
        let deliveryDate = nextDeliveryDate(now: now, preferences: choices, calendar: calendar)
        let changedDeferredBatch = previous.map {
            $0.candidates != batch || $0.deliveryDate != deliveryDate
        } ?? false
        guard !due.isEmpty || changedDeferredBatch else { return }
        let authorization = await center.authorizationStatus()
        guard !Task.isCancelled else { return }
        guard authorization == .authorized || authorization == .provisional else { return }

        let requestID = deliveryDate == nil
            ? requestIdentifier(profile: profile, events: batch.map(\.eventID)) : deferredID
        let trigger = deliveryDate.map {
            UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0.timeIntervalSince(now)), repeats: false)
        }
        let request = UNNotificationRequest(
            identifier: requestID, content: content(for: batch), trigger: trigger
        )
        do {
            if previous != nil, requestID != deferredID { await center.withdraw(deferredID) }
            try await center.add(request)
            if let deliveryDate {
                rememberDeferred(batch, deliveryDate: deliveryDate, profile: profile, defaults: defaults)
            } else {
                defaults.removeObject(forKey: deferredPrefix + storageID(profile))
            }
            remember(events: batch.map(\.eventID), request: requestID, profile: profile,
                     defaults: defaults, now: now)
        } catch {
            DenLog.shared.warning(.app, "follow updates: batched notification not posted: \(error)")
        }
    }

    /// Remove private display copies before a profile/policy authority changes. Events already delivered stay in
    /// the ledger so returning to the profile does not replay them; unfired quiet-hours events are returned to the
    /// ledger's undelivered set so they are not permanently lost when cancelled before their delivery time.
    static func retire(profile: String, defaults: UserDefaults = .standard,
                       center: UNUserNotificationCenter = .current(), now: Date = Date()) {
        let storage = storageID(profile)
        if let pending = deferredBatch(profile: profile, defaults: defaults, now: now) {
            let deliveredKey = deliveredPrefix + storage
            var delivered = deliveredEvents(profile: profile, defaults: defaults, now: now)
            for candidate in pending.candidates { delivered.removeValue(forKey: candidate.eventID) }
            defaults.set(delivered, forKey: deliveredKey)
        }
        let key = requestsPrefix + storage
        let identifiers = defaults.stringArray(forKey: key) ?? []
        defaults.removeObject(forKey: deferredPrefix + storage)
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        defaults.removeObject(forKey: key)
    }

    static func content(for candidates: [MobileFollowNotificationCandidate]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.sound = .default
        if let candidate = candidates.first, candidates.count == 1 {
            switch candidate.kind {
            case .episode:
                content.title = String(localized: "New episode")
                content.body = String(localized: "\(candidate.title) S\(candidate.season ?? 0)E\(candidate.episode ?? 0) aired")
            case .returns:
                content.title = String(localized: "Returning soon")
                content.body = String(localized: "\(candidate.title) has a new season coming")
            case .release:
                content.title = String(localized: "New release")
                content.body = String(localized: "\(candidate.title) was released")
            }
            if let url = DenContentLink.mediaURL(candidate.identifier, title: candidate.title) {
                content.userInfo = [linkKey: url.absoluteString]
            }
        } else {
            content.title = String(localized: "Updates from titles you follow")
            content.body = String(localized: "\(candidates.count) new updates are ready in Den")
            content.userInfo = [linkKey: "den://tab/home"]
        }
        return content
    }

    static func nextDeliveryDate(now: Date, preferences: MobileFollowNotificationPreferences,
                                 calendar: Calendar) -> Date? {
        guard preferences.quietHours else { return nil }
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        let start = min(max(preferences.quietStart, 0), 1_439)
        let end = min(max(preferences.quietEnd, 0), 1_439)
        guard start != end else { return nil }
        let quiet = start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
        guard quiet else { return nil }
        var components = DateComponents()
        components.hour = end / 60
        components.minute = end % 60
        return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
    }

    private nonisolated static let linkKey = "url"

    private static func deliveredEvents(profile: String, defaults: UserDefaults, now: Date) -> [String: Double] {
        let key = deliveredPrefix + storageID(profile)
        let cutoff = now.timeIntervalSince1970 - retention
        let stored = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let kept = stored.filter { $0.value >= cutoff }
        if kept.count != stored.count { defaults.set(kept, forKey: key) }
        return kept
    }

    private static func remember(events: [String], request: String, profile: String,
                                 defaults: UserDefaults, now: Date) {
        let deliveredKey = deliveredPrefix + storageID(profile)
        var delivered = deliveredEvents(profile: profile, defaults: defaults, now: now)
        for event in events { delivered[event] = now.timeIntervalSince1970 }
        if delivered.count > deliveredLimit {
            delivered = Dictionary(uniqueKeysWithValues: delivered.sorted { $0.value > $1.value }
                .prefix(deliveredLimit).map { ($0.key, $0.value) })
        }
        defaults.set(delivered, forKey: deliveredKey)

        let requestKey = requestsPrefix + storageID(profile)
        var requests = defaults.stringArray(forKey: requestKey) ?? []
        requests.removeAll { $0 == request }
        requests.append(request)
        if requests.count > requestLimit { requests.removeFirst(requests.count - requestLimit) }
        defaults.set(requests, forKey: requestKey)
    }

    private struct DeferredBatch: Codable {
        let deliveryDate: Date
        let candidates: [StoredCandidate]

        init(deliveryDate: Date, candidates: [MobileFollowNotificationCandidate]) {
            self.deliveryDate = deliveryDate
            self.candidates = candidates.map(StoredCandidate.init)
        }
    }

    private struct StoredCandidate: Codable {
        let eventID: String
        let kind: String
        let identifier: MediaIdentifier
        let title: String
        let season: Int?
        let episode: Int?

        init(_ candidate: MobileFollowNotificationCandidate) {
            eventID = candidate.eventID
            kind = candidate.kind.rawValue
            identifier = candidate.identifier
            title = candidate.title
            season = candidate.season
            episode = candidate.episode
        }

        var candidate: MobileFollowNotificationCandidate? {
            guard let kind = UpdateEvent.Kind(rawValue: kind) else { return nil }
            return MobileFollowNotificationCandidate(
                eventID: eventID, kind: kind, identifier: identifier, title: title,
                season: season, episode: episode
            )
        }
    }

    private static func cancelDeferredBatch(
        _ pending: (deliveryDate: Date, candidates: [MobileFollowNotificationCandidate]),
        profile: String,
        center: any MobileNewEpisodeNotificationCenter,
        defaults: UserDefaults,
        now: Date
    ) async {
        let storage = storageID(profile)
        await center.withdraw(deferredRequestIdentifier(profile: profile))
        let deliveredKey = deliveredPrefix + storage
        var delivered = deliveredEvents(profile: profile, defaults: defaults, now: now)
        for candidate in pending.candidates { delivered.removeValue(forKey: candidate.eventID) }
        defaults.set(delivered, forKey: deliveredKey)
        defaults.removeObject(forKey: deferredPrefix + storage)
    }

    private static func deferredBatch(profile: String, defaults: UserDefaults, now: Date)
        -> (deliveryDate: Date, candidates: [MobileFollowNotificationCandidate])? {
        let key = deferredPrefix + storageID(profile)
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(DeferredBatch.self, from: data),
              stored.deliveryDate > now else {
            defaults.removeObject(forKey: key)
            return nil
        }
        return (stored.deliveryDate, stored.candidates.compactMap(\.candidate))
    }

    private static func rememberDeferred(_ candidates: [MobileFollowNotificationCandidate], deliveryDate: Date,
                                         profile: String, defaults: UserDefaults) {
        let value = DeferredBatch(deliveryDate: deliveryDate, candidates: candidates)
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: deferredPrefix + storageID(profile))
        }
    }

    private static func merge(_ previous: [MobileFollowNotificationCandidate],
                              _ current: [MobileFollowNotificationCandidate])
        -> [MobileFollowNotificationCandidate] {
        var seen = Set<String>()
        return (previous + current).filter { seen.insert($0.eventID).inserted }
    }

    private static func requestIdentifier(profile: String, events: [String]) -> String {
        "follow-updates-\(storageID(profile + "\u{0}" + events.sorted().joined(separator: "\u{0}")))"
    }

    private static func deferredRequestIdentifier(profile: String) -> String {
        "follow-updates-\(storageID(profile))-quiet"
    }

    private static func storageID(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
