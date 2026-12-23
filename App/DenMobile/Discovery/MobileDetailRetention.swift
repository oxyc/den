import DenKit
import Foundation
import Observation

/// Process-retained primary detail bundles, keyed by primitive media identity plus metadata client/authority.
/// SwiftUI can recreate a destination while navigating back without decoding the same title again, while a region,
/// profile authority or client change can never reuse incompatible metadata. Concurrent opens share one task.
actor MobileDetailRetention {
    static let shared = MobileDetailRetention()

    struct Key: Hashable, Sendable {
        let identifier: MediaIdentifier
        let client: ObjectIdentifier
        let authority: String
        let region: String?
    }

    private struct Entry { let value: TMDBDetailBundle; let storedAt: Date }
    private struct Flight {
        let token: UUID
        let task: Task<TMDBDetailBundle, Error>
        let storedAt: Date
        var waiters: [UUID: CheckedContinuation<TMDBDetailBundle, Error>]
    }
    private var bundles: [Key: Entry] = [:]
    private var flights: [Key: Flight] = [:]
    private var recency: [Key] = []

    func bundle(
        for identifier: MediaIdentifier, client: TMDBClient, authority: String = "default",
        region: String? = nil,
        now: Date = Date(), lifetime: TimeInterval = 60
    ) async throws
        -> TMDBDetailBundle {
        let key = Key(
            identifier: identifier, client: ObjectIdentifier(client), authority: authority, region: region
        )
        if let entry = bundles[key], now.timeIntervalSince(entry.storedAt) < lifetime {
            touch(key)
            return entry.value
        }
        bundles[key] = nil
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                register(
                    waiter: waiter, continuation: continuation, key: key, client: client,
                    identifier: identifier, storedAt: now, isCancelled: Task.isCancelled
                )
            }
        } onCancel: {
            Task { await self.cancel(waiter: waiter, key: key) }
        }
    }

    private func register(
        waiter: UUID, continuation: CheckedContinuation<TMDBDetailBundle, Error>, key: Key,
        client: TMDBClient, identifier: MediaIdentifier, storedAt: Date, isCancelled: Bool
    ) {
        guard !isCancelled else {
            continuation.resume(throwing: CancellationError())
            return
        }
        if var flight = flights[key] {
            flight.waiters[waiter] = continuation
            flights[key] = flight
            return
        }
        let token = UUID()
        let task = Task {
            if let region = key.region { return try await client.fullDetail(identifier, region: region) }
            return try await client.fullDetail(identifier)
        }
        flights[key] = Flight(
            token: token, task: task, storedAt: storedAt, waiters: [waiter: continuation]
        )
        Task {
            let result = await task.result
            finish(key: key, token: token, result: result)
        }
    }

    private func cancel(waiter: UUID, key: Key) {
        guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter) else {
            return
        }
        continuation.resume(throwing: CancellationError())
        if flight.waiters.isEmpty {
            flights[key] = nil
            flight.task.cancel()
        } else {
            flights[key] = flight
        }
    }

    private func finish(key: Key, token: UUID, result: Result<TMDBDetailBundle, Error>) {
        guard let flight = flights[key], flight.token == token else { return }
        flights[key] = nil
        switch result {
        case .success(let bundle):
            bundles[key] = Entry(value: bundle, storedAt: flight.storedAt)
            touch(key)
            while recency.count > 32, let oldest = recency.first {
                recency.removeFirst()
                bundles[oldest] = nil
            }
            for continuation in flight.waiters.values { continuation.resume(returning: bundle) }
        case .failure(let error):
            for continuation in flight.waiters.values { continuation.resume(throwing: error) }
        }
    }

    func inFlightWaiterCount(
        for identifier: MediaIdentifier, client: TMDBClient, authority: String = "default"
    ) -> Int {
        flights[Key(identifier: identifier, client: ObjectIdentifier(client), authority: authority, region: nil)]?
            .waiters.count ?? 0
    }

    /// Make a successful provider-only recovery part of the retained primary answer. The original expiry is
    /// preserved: a retry repairs this retention window, but does not extend metadata freshness indefinitely.
    func replaceProviders(
        _ providers: [WatchProvider], for identifier: MediaIdentifier, client: TMDBClient,
        authority: String, region: String?
    ) -> TMDBDetailBundle? {
        let key = Key(
            identifier: identifier, client: ObjectIdentifier(client), authority: authority, region: region
        )
        guard let entry = bundles[key] else { return nil }
        let recovered = entry.value.replacingWatchProviders(providers)
        bundles[key] = Entry(value: recovered, storedAt: entry.storedAt)
        touch(key)
        return recovered
    }

    private func touch(_ key: Key) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }
}

actor MobileDetailShelfRetention {
    static let shared = MobileDetailShelfRetention()
    private struct Entry { let value: MobileDetailAtlasContent; let storedAt: Date }
    private var values: [String: Entry] = [:]
    private struct Flight {
        let token: UUID
        let task: Task<MobileDetailAtlasContent?, Never>
        let storedAt: Date
        var waiters: [UUID: CheckedContinuation<MobileDetailAtlasContent?, Never>]
    }
    private var flights: [String: Flight] = [:]

    func shelves(
        key: String, now: Date = Date(), lifetime: TimeInterval = 60,
        load: @escaping @Sendable () async -> MobileDetailAtlasContent?
    ) async -> MobileDetailAtlasContent? {
        if let entry = values[key], now.timeIntervalSince(entry.storedAt) < lifetime { return entry.value }
        values[key] = nil
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                register(
                    waiter: waiter, continuation: continuation, key: key, storedAt: now,
                    load: load, isCancelled: Task.isCancelled
                )
            }
        } onCancel: {
            Task { await self.cancel(waiter: waiter, key: key) }
        }
    }

    private func register(
        waiter: UUID, continuation: CheckedContinuation<MobileDetailAtlasContent?, Never>, key: String,
        storedAt: Date, load: @escaping @Sendable () async -> MobileDetailAtlasContent?, isCancelled: Bool
    ) {
        guard !isCancelled else {
            continuation.resume(returning: nil)
            return
        }
        if var flight = flights[key] {
            flight.waiters[waiter] = continuation
            flights[key] = flight
            return
        }
        let token = UUID()
        let task = Task { await load() }
        flights[key] = Flight(
            token: token, task: task, storedAt: storedAt, waiters: [waiter: continuation]
        )
        Task {
            let value = await task.value
            finish(key: key, token: token, value: value)
        }
    }

    private func cancel(waiter: UUID, key: String) {
        guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter) else {
            return
        }
        continuation.resume(returning: nil)
        if flight.waiters.isEmpty {
            flights[key] = nil
            flight.task.cancel()
        } else {
            flights[key] = flight
        }
    }

    private func finish(key: String, token: UUID, value: MobileDetailAtlasContent?) {
        guard let flight = flights[key], flight.token == token else { return }
        flights[key] = nil
        // Partial content remains useful to the mounted page, but a failed lane must never become a 60-second
        // success. Only an authoritative all-lanes answer is retained across a reopen.
        if let value, value.isAuthoritative { values[key] = Entry(value: value, storedAt: flight.storedAt) }
        if values.count > 32, let evicted = values.keys.first { values[evicted] = nil }
        for continuation in flight.waiters.values { continuation.resume(returning: value) }
    }

    func inFlightWaiterCount(key: String) -> Int { flights[key]?.waiters.count ?? 0 }
}

/// The real iPhone/iPad More Like This pager. It owns upstream physical identity, keeps an incremental seen set,
/// and changes its published array only when a new allowed card arrives, preserving SwiftUI's stable-list work.
@MainActor
@Observable
final class MobileDetailMoreLikeThisCoordinator {
    static let physicalRequestBudget = 3

    private(set) var items: [MediaItem]
    private(set) var isLoading = false
    private(set) var finished = false
    private(set) var retryAvailable = false
    private(set) var failure: MobileDiscoveryFailure?
    private(set) var identity: String
    var loadMoreAvailable: Bool { !finished && cursor != nil }
    private var cursor: MoreLikeThisPage.Cursor?
    @ObservationIgnored private var seen: Set<MediaIdentifier>
    private var generation = 0
    @ObservationIgnored private var requestTask: Task<MobileMoreLikeThisPageOutcome, Never>?

    init(
        identity: String, items: [MediaItem], cursor: MoreLikeThisPage.Cursor?,
        failure: MobileDiscoveryFailure? = nil,
        admit: @MainActor ([MediaItem]) -> [MediaItem] = { $0 }
    ) {
        let uniqueItems = admit(items).uniqued(by: \.identifier)
        self.identity = identity
        self.items = uniqueItems
        self.cursor = cursor
        seen = Set(uniqueItems.map(\.identifier))
        finished = cursor == nil
        self.failure = failure
        retryAvailable = failure != nil
    }

    func replace(
        identity: String, items: [MediaItem], cursor: MoreLikeThisPage.Cursor?,
        failure: MobileDiscoveryFailure? = nil,
        admit: @MainActor ([MediaItem]) -> [MediaItem] = { $0 }
    ) {
        guard self.identity != identity else { return }
        invalidate()
        self.identity = identity
        self.items = admit(items).uniqued(by: \.identifier)
        self.cursor = cursor
        seen = Set(self.items.map(\.identifier))
        finished = cursor == nil
        self.failure = failure
        retryAvailable = failure != nil
    }

    func next(
        load: @escaping @MainActor (MoreLikeThisPage.Cursor, Int) async -> MoreLikeThisPage.Outcome?,
        admit: @escaping @MainActor ([MediaItem]) -> [MediaItem]
    ) async {
        await next(load: { cursor, budget -> MobileMoreLikeThisPageOutcome in
            guard let outcome = await load(cursor, budget) else { return .cancelled }
            return .value(outcome)
        }, admit: admit)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func next(
        load: @escaping @MainActor (MoreLikeThisPage.Cursor, Int) async -> MobileMoreLikeThisPageOutcome,
        admit: @escaping @MainActor ([MediaItem]) -> [MediaItem]
    ) async {
        guard !isLoading, !finished, let cursor else { return }
        isLoading = true
        retryAvailable = false
        let expectedGeneration = generation
        let expectedIdentity = identity
        let span = Perf.begin("detail: more like this page")
        var requestCursor = cursor
        var remainingRequests = Self.physicalRequestBudget

        // Local display preferences can empty an otherwise non-empty upstream page. Continue from each returned
        // physical cursor until there is something new to publish, the actual upstream row ends, or this one UI
        // trigger spends its fixed physical-page allowance.
        while remainingRequests > 0, expectedGeneration == generation,
              expectedIdentity == identity, !Task.isCancelled {
            let cursorForRequest = requestCursor
            let requestAllowance = remainingRequests
            let task = Task { await load(cursorForRequest, requestAllowance) }
            requestTask = task
            let loaded = await task.value
            guard expectedGeneration == generation, expectedIdentity == identity, !Task.isCancelled else {
                Perf.discard(span)
                return
            }
            let outcome: MoreLikeThisPage.Outcome
            switch loaded {
            case .cancelled:
                requestTask = nil
                isLoading = false
                retryAvailable = failure != nil
                Perf.discard(span)
                return
            case .failed(let retryCursor, let reason):
                self.cursor = retryCursor
                requestTask = nil
                isLoading = false
                retryAvailable = true
                failure = reason
                Perf.end(span, "retryable")
                return
            case .value(let value):
                failure = nil
                outcome = value
            }
            switch outcome {
            case .retry(let retryCursor):
                self.cursor = retryCursor
                requestTask = nil
                isLoading = false
                retryAvailable = true
                failure = .unavailable
                Perf.end(span, "retryable")
                return
            case .budgetExhausted(let nextCursor):
                self.cursor = nextCursor
                requestTask = nil
                isLoading = false
                Perf.end(span, "load more")
                return
            case .page(let page):
                self.cursor = page.next
                remainingRequests = max(0, remainingRequests - page.physicalRequests)
                let allowed = admit(page.items)
                var fresh: [MediaItem] = []
                fresh.reserveCapacity(allowed.count)
                for item in allowed where seen.insert(item.identifier).inserted { fresh.append(item) }
                if !fresh.isEmpty {
                    items.append(contentsOf: fresh)
                    requestTask = nil
                    isLoading = false
                    finished = page.next == nil
                    Perf.end(span, "appended \(fresh.count)")
                    return
                }
                guard let next = page.next else {
                    requestTask = nil
                    isLoading = false
                    finished = true
                    Perf.end(span, "exhausted")
                    return
                }
                requestCursor = next
            }
        }
        if expectedGeneration == generation, expectedIdentity == identity, !Task.isCancelled {
            requestTask = nil
            isLoading = false
            Perf.end(span, "load more")
        } else {
            Perf.discard(span)
        }
    }

    func invalidate() {
        generation &+= 1
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
    }
}

struct MobileDetailOptionalSnapshot: Sendable, Equatable {
    let ratings: Ratings?
    let warnings: [ContentWarning]
    let maturity: [AtlasMaturityRating]
    /// The classification lookup failed, so `maturity` is unknown rather than empty. A failed snapshot is shown
    /// with Retry and never retained, so reopening the title asks again.
    var maturityFailed = false
}

actor MobileDetailOptionalRetention {
    static let shared = MobileDetailOptionalRetention()
    private struct Entry { let value: MobileDetailOptionalSnapshot; let storedAt: Date }
    private var values: [String: Entry] = [:]
    func value(
        for key: String, now: Date = Date(), lifetime: TimeInterval = 60
    ) -> MobileDetailOptionalSnapshot? {
        guard let entry = values[key], now.timeIntervalSince(entry.storedAt) < lifetime else {
            values[key] = nil
            return nil
        }
        return entry.value
    }
    func set(_ value: MobileDetailOptionalSnapshot, for key: String, now: Date = Date()) {
        values[key] = Entry(value: value, storedAt: now)
        if values.count > 64, let evicted = values.keys.first { values[evicted] = nil }
    }
}
