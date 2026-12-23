import Foundation
import Observation

/// Durable per-`(profileId, addon)` consent cache, offline FIFO queue, and bounded retry uploader
/// implementing `den-spec` `activity-events-v1` on Apple clients.
///
/// Local playback progress and library mutations NEVER wait on or fail because of upstream activity delivery.
@MainActor
@Observable
public final class AddonActivityService {
    public static let maximumEvents = 256
    public static let maximumAgeMillis: UInt64 = 86_400_000
    public static let retryDelaysMillis: [UInt64] = [0, 60_000, 300_000, 1_800_000, 7_200_000, 43_200_000]
    public static let maxAttempts = 6

    private static let storageKey = "den.addonActivity.v1"

    public struct QueuedEntry: Codable, Equatable, Sendable {
        public let event: AddonActivityEvent
        public var attempts: Int
        public var nextAttemptAt: UInt64

        public init(event: AddonActivityEvent, attempts: Int = 0, nextAttemptAt: UInt64) {
            self.event = event
            self.attempts = attempts
            self.nextAttemptAt = nextAttemptAt
        }
    }

    private struct Snapshot: Codable {
        var consents: [String: AddonActivityConsent] = [:]
        var queues: [String: [QueuedEntry]] = [:]
        var droppedOverflowCount: Int = 0
    }

    public private(set) var consents: [String: AddonActivityConsent] = [:]
    public private(set) var queues: [String: [QueuedEntry]] = [:]
    public private(set) var droppedOverflowCount: Int = 0
    public private(set) var updateRequired = false

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let http: any HTTPClient
    @ObservationIgnored private let product: HearthPlaybackProduct
    @ObservationIgnored private var baseURLProvider: @MainActor () -> URL?
    @ObservationIgnored private var addonsProvider: @MainActor () -> [HearthReadAddon]
    @ObservationIgnored private var isOnlineProvider: @MainActor () -> Bool
    @ObservationIgnored private var nowMillisProvider: @MainActor () -> UInt64
    @ObservationIgnored public var onUpdateRequired: (@MainActor () -> Void)?
    @ObservationIgnored private var inFlightQueues: Set<String> = []
    @ObservationIgnored private var recentEventIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var isDraining = false
    @ObservationIgnored private var drainRequested = false
    @ObservationIgnored private var retrySleepTask: Task<Void, Never>?
    @ObservationIgnored internal var captureTailTask: Task<Void, Never>?

    public init(
        http: any HTTPClient,
        product: HearthPlaybackProduct,
        defaults: UserDefaults? = .standard,
        baseURL: @escaping @MainActor () -> URL? = { nil },
        addons: @escaping @MainActor () -> [HearthReadAddon] = { [] },
        isOnline: @escaping @MainActor () -> Bool = { true },
        nowMillis: @escaping @MainActor () -> UInt64 = { AddonActivityEvent.nowMillis() }
    ) {
        self.http = http
        self.product = product
        self.defaults = defaults
        self.baseURLProvider = baseURL
        self.addonsProvider = addons
        self.isOnlineProvider = isOnline
        self.nowMillisProvider = nowMillis
        loadSnapshot()
    }

    public func configure(
        baseURL: @escaping @MainActor () -> URL?,
        addons: @escaping @MainActor () -> [HearthReadAddon],
        isOnline: @escaping @MainActor () -> Bool = { true },
        onUpdateRequired: (@MainActor () -> Void)? = nil
    ) {
        self.baseURLProvider = baseURL
        self.addonsProvider = addons
        self.isOnlineProvider = isOnline
        self.onUpdateRequired = onUpdateRequired
    }

    public static func queueKey(profileID: String, addon: String) -> String {
        "\(profileID)|\(addon)"
    }

    public func consent(profileID: String, addon: String) -> AddonActivityConsent {
        consents[Self.queueKey(profileID: profileID, addon: addon)]
            ?? AddonActivityConsent(profileID: profileID, addon: addon)
    }

    public func hasEnabledAddon(profileID: String, scope: AddonActivityScope) -> Bool {
        guard !updateRequired, !profileID.isEmpty, !AddonActivityEvent.isVisitorProfile(profileID) else {
            return false
        }
        return consents.values.contains { item in
            item.profileID == profileID && item.scope(scope).enabled && item.scope(scope).generation > 0
        }
    }

    internal func currentTimeMillis() -> UInt64 {
        nowMillisProvider()
    }

    public func queuedEntries(profileID: String, addon: String) -> [QueuedEntry] {
        queues[Self.queueKey(profileID: profileID, addon: addon)] ?? []
    }

    /// Apply locally known consent state (used by tests and after Hearth settings sync).
    /// Toggling one scope never changes the other scope's generation or fence.
    public func applyConsent(_ updated: AddonActivityConsent) {
        guard !AddonActivityEvent.isVisitorProfile(updated.profileID) else { return }
        let key = Self.queueKey(profileID: updated.profileID, addon: updated.addon)
        consents[key] = updated
        pruneIneligible(forKey: key, consent: updated)
        persistSnapshot()
    }

    /// Fetch authoritative consent settings for one profile from Hearth.
    @discardableResult
    public func refreshSettings(profileID: String, baseURL explicitBase: URL? = nil) async -> Bool {
        guard !AddonActivityEvent.isVisitorProfile(profileID), !profileID.isEmpty,
              let base = explicitBase ?? baseURLProvider() else { return false }
        let client = HearthActivityClient(http: http, baseURL: base, product: product)
        do {
            let list = try await client.listSettings(profileID: profileID)
            let knownAddons = Set(list.map(\.addon))
            for item in list {
                applyConsent(item)
            }
            // Any previously cached addon for this profile that disappeared from Hearth is disabled.
            for (key, existing) in consents where existing.profileID == profileID && !knownAddons.contains(existing.addon) {
                var disabled = existing
                if disabled.player.enabled {
                    disabled.player.generation += 1
                    disabled.player.enabled = false
                }
                if disabled.library.enabled {
                    disabled.library.generation += 1
                    disabled.library.enabled = false
                }
                consents[key] = disabled
                pruneIneligible(forKey: key, consent: disabled)
            }
            persistSnapshot()
            scheduleDrain()
            return true
        } catch HearthActivityClientError.updateRequired {
            latchUpdateRequired()
            return false
        } catch {
            return false
        }
    }

    /// Update one consent scope (`player` or `library`) on Hearth and mirror it locally.
    public func setConsent(
        profileID: String,
        addon: String,
        scope: AddonActivityScope,
        enabled: Bool,
        baseURL explicitBase: URL? = nil
    ) async throws -> AddonActivityConsent {
        guard !AddonActivityEvent.isVisitorProfile(profileID), !profileID.isEmpty,
              AddonContentIdentity.isValidAddonAuthority(addon),
              let base = explicitBase ?? baseURLProvider() else {
            throw HearthActivityClientError.terminal(status: 403, code: "forbidden")
        }
        let client = HearthActivityClient(http: http, baseURL: base, product: product)
        do {
            let updated = try await client.setConsent(
                profileID: profileID, addon: addon, scope: scope, enabled: enabled
            )
            applyConsent(updated)
            scheduleDrain()
            return updated
        } catch let error as HearthActivityClientError {
            if case .updateRequired = error { latchUpdateRequired() }
            throw error
        }
    }

    /// Remove all cached settings and queued activity for a deleted profile.
    public func purgeProfile(_ profileID: String) {
        removeKeys(Set(consents.keys).union(queues.keys).filter { $0.hasPrefix("\(profileID)|") })
    }

    internal func removeKeys(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            consents.removeValue(forKey: key)
            queues.removeValue(forKey: key)
            recentEventIDs.removeValue(forKey: key)
        }
        persistSnapshot()
    }

    internal func clearAllState() {
        consents.removeAll()
        queues.removeAll()
        recentEventIDs.removeAll()
        droppedOverflowCount = 0
        persistSnapshot()
    }

    /// Capture one neutral player or library action for every eligible enabled addon target.
    /// Never throws and never blocks local watch progress or library writes.
    @discardableResult
    public func capture(
        profileID: String,
        policyAllowed: Bool = true,
        kind: AddonActivityKind,
        content: AddonContentIdentity,
        video: AddonVideoIdentity? = nil,
        locator: AddonActivityLocator,
        state: AddonActivityProgressState? = nil,
        positionMillis: UInt64? = nil,
        durationMillis: UInt64? = nil,
        eventID: String,
        occurredAt: UInt64? = nil,
        origin: Bool = true
    ) -> [AddonActivityEvent] {
        // Single-producer deduplication: synced replay (`origin == false`) NEVER records again.
        guard origin, policyAllowed, !updateRequired,
              !profileID.isEmpty, !AddonActivityEvent.isVisitorProfile(profileID),
              !eventID.isEmpty, content.isValid else {
            return []
        }
        if let video, !video.isValid || video.content != content { return [] }
        let timestamp = occurredAt ?? nowMillisProvider()
        let scope = kind.scope
        let targets = eligibleTargets(
            profileID: profileID, scope: scope, content: content, locator: locator, occurredAt: timestamp
        )
        guard !targets.isEmpty else { return [] }

        var enqueued: [AddonActivityEvent] = []
        for target in targets {
            let event = AddonActivityEvent(
                eventId: eventID,
                profileId: profileID,
                addon: target.addon,
                kind: kind,
                occurredAt: timestamp,
                content: content,
                video: video,
                locator: locator,
                state: state,
                positionMillis: positionMillis,
                durationMillis: durationMillis,
                consentGeneration: target.scope(scope).generation,
                policyAllowed: true
            )
            if enqueue(event) {
                enqueued.append(event)
            }
        }
        if !enqueued.isEmpty {
            persistSnapshot()
            scheduleDrain()
        }
        return enqueued
    }

    /// Notify that network connectivity returned so queued offline events drain immediately.
    public func connectivityRestored() {
        scheduleDrain()
    }

    /// Drain all ready FIFO queue heads once (used by background scheduler and deterministic tests).
    public func drainOnce(now explicitNow: UInt64? = nil, baseURL explicitBase: URL? = nil) async {
        guard !updateRequired else { return }
        let keys = Array(queues.keys).sorted()
        for key in keys {
            await drainQueue(key: key, explicitNow: explicitNow, explicitBase: explicitBase)
        }
    }

    fileprivate enum DeliveryResult {
        case settled
        case retryable
        case updateRequired
        case cancelled
    }

    private func loadSnapshot() {
        guard let defaults, let data = defaults.data(forKey: Self.storageKey),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        consents = snapshot.consents
        queues = snapshot.queues
        droppedOverflowCount = snapshot.droppedOverflowCount
    }

    private func persistSnapshot() {
        guard let defaults else { return }
        let snapshot = Snapshot(
            consents: consents, queues: queues, droppedOverflowCount: droppedOverflowCount
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

private extension AddonActivityService {
    func eligibleTargets(
        profileID: String,
        scope: AddonActivityScope,
        content: AddonContentIdentity,
        locator: AddonActivityLocator,
        occurredAt: UInt64
    ) -> [AddonActivityConsent] {
        let discovered = Dictionary(
            addonsProvider().map { ($0.authority, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let locatorID = scope == .player ? (locator.videoId ?? "") : locator.contentId
        let candidates: [AddonActivityConsent]
        if content.isAddonOwned {
            let single = consent(profileID: profileID, addon: content.namespace)
            candidates = [single]
        } else {
            candidates = consents.values
                .filter { $0.profileID == profileID }
                .sorted { $0.addon < $1.addon }
        }
        return candidates.filter { item in
            let current = item.scope(scope)
            guard current.enabled, current.generation > 0, occurredAt >= current.enabledAt else { return false }
            if let addon = discovered[item.addon] {
                return addon.supportsActivity(scope: scope, type: locator.type, locatorID: locatorID)
            }
            return true
        }
    }

    func enqueue(_ event: AddonActivityEvent) -> Bool {
        let key = Self.queueKey(profileID: event.profileId, addon: event.addon)
        if recentEventIDs[key]?.contains(event.eventId) == true { return false }
        if queues[key]?.contains(where: { $0.event.eventId == event.eventId }) == true { return false }
        recentEventIDs[key, default: []].insert(event.eventId)
        var queue = queues[key] ?? []
        while queue.count >= Self.maximumEvents {
            let dropIndex = inFlightQueues.contains(key) && queue.count > 1 ? 1 : 0
            queue.remove(at: dropIndex)
            droppedOverflowCount += 1
        }
        queue.append(QueuedEntry(event: event, attempts: 0, nextAttemptAt: event.occurredAt))
        queues[key] = queue
        return true
    }

    func drainQueue(key: String, explicitNow: UInt64?, explicitBase: URL?) async {
        guard !inFlightQueues.contains(key) else { return }
        while !updateRequired {
            let currentNow = explicitNow ?? nowMillisProvider()
            guard let head = nextEligibleHead(forKey: key, now: currentNow),
                  isOnlineProvider(),
                  let base = explicitBase ?? baseURLProvider() else { return }
            inFlightQueues.insert(key)
            let outcome = await uploadEvent(head.event, baseURL: base)
            inFlightQueues.remove(key)
            let afterNow = explicitNow ?? nowMillisProvider()
            if applyOutcome(outcome, key: key, eventID: head.event.eventId, now: afterNow) { return }
        }
    }

    func uploadEvent(_ event: AddonActivityEvent, baseURL: URL) async -> DeliveryResult {
        let client = HearthActivityClient(http: http, baseURL: baseURL, product: product)
        do {
            _ = try await client.upload(event)
            return .settled
        } catch is CancellationError {
            return .cancelled
        } catch HearthActivityClientError.updateRequired {
            return .updateRequired
        } catch HearthActivityClientError.retryable {
            return .retryable
        } catch {
            return .settled
        }
    }

    func applyOutcome(_ outcome: DeliveryResult, key: String, eventID: String, now: UInt64) -> Bool {
        switch outcome {
        case .updateRequired:
            latchUpdateRequired()
            return true
        case .cancelled:
            return true
        case .settled:
            popHeadIfMatches(key: key, eventID: eventID)
            persistSnapshot()
            return false
        case .retryable:
            rescheduleHeadIfMatches(key: key, eventID: eventID, now: now)
            persistSnapshot()
            return true
        }
    }

    func nextEligibleHead(forKey key: String, now: UInt64) -> QueuedEntry? {
        var changed = false
        while var queue = queues[key], let head = queue.first {
            let expired = now > head.event.occurredAt + Self.maximumAgeMillis
            let consentOK = consents[key]?.isEligible(for: head.event) == true
            if expired || !consentOK {
                queue.removeFirst()
                if queue.isEmpty { queues.removeValue(forKey: key) } else { queues[key] = queue }
                changed = true
                continue
            }
            if changed { persistSnapshot() }
            return head.nextAttemptAt <= now ? head : nil
        }
        if changed { persistSnapshot() }
        return nil
    }

    func popHeadIfMatches(key: String, eventID: String) {
        guard var queue = queues[key], queue.first?.event.eventId == eventID else { return }
        queue.removeFirst()
        if queue.isEmpty { queues.removeValue(forKey: key) } else { queues[key] = queue }
    }

    func rescheduleHeadIfMatches(key: String, eventID: String, now: UInt64) {
        guard var queue = queues[key], var head = queue.first, head.event.eventId == eventID else { return }
        head.attempts += 1
        let expiresAt = head.event.occurredAt + Self.maximumAgeMillis
        if head.attempts < Self.maxAttempts {
            let next = now + Self.retryDelaysMillis[head.attempts]
            if next <= expiresAt {
                head.nextAttemptAt = next
                queue[0] = head
                queues[key] = queue
                return
            }
        }
        queue.removeFirst()
        if queue.isEmpty { queues.removeValue(forKey: key) } else { queues[key] = queue }
    }

    func pruneIneligible(forKey key: String, consent: AddonActivityConsent) {
        guard let queue = queues[key] else { return }
        let isRunning = inFlightQueues.contains(key)
        let kept = queue.enumerated().compactMap { index, entry in
            (isRunning && index == 0) || consent.isEligible(for: entry.event) ? entry : nil
        }
        if kept.isEmpty { queues.removeValue(forKey: key) } else { queues[key] = kept }
    }

    func latchUpdateRequired() {
        guard !updateRequired else { return }
        updateRequired = true
        onUpdateRequired?()
    }

    func scheduleDrain() {
        // Cancel only an idle retry sleep timer, never an active HTTP upload.
        retrySleepTask?.cancel()
        retrySleepTask = nil
        drainRequested = true
        guard !isDraining else { return }
        isDraining = true
        Task { [weak self] in
            guard let self else { return }
            await self.runDrainLoop()
        }
    }

    func runDrainLoop() async {
        defer { isDraining = false }
        while drainRequested, !updateRequired {
            drainRequested = false
            await drainOnce()
        }
        guard !updateRequired, isOnlineProvider(), let delay = nextPendingDelaySeconds() else { return }
        retrySleepTask?.cancel()
        retrySleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.scheduleDrain()
        }
    }

    func nextPendingDelaySeconds() -> Double? {
        let now = nowMillisProvider()
        let earliest = queues.values.compactMap { $0.first?.nextAttemptAt }.min()
        guard let earliest else { return nil }
        let deltaMillis = earliest > now ? earliest - now : 1_000
        return max(1.0, Double(deltaMillis) / 1000.0)
    }
}
