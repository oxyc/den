import DenKit
import Foundation
import Observation
@preconcurrency import TVServices

/// Owns the two production publication paths. Reservations happen before projection awaits; snapshots read
/// only the captured session after that await, never whichever viewer AppModel happens to hold then.
@MainActor
@Observable
final class TopShelfSnapshotStore {
    enum InvalidationState: Equatable, Sendable { case ready, pending, failed }
    enum PublicationState: Equatable, Sendable { case ready, retrying, failed }
    typealias RecoveryPublisher = @MainActor @Sendable () async -> Void

    static let shared = TopShelfSnapshotStore(container: sharedContainerURL)
    static let defaultRetryDelays: [Duration] = [.seconds(1), .seconds(4), .seconds(16)]
    private static let maximumContinueItems = 10
    private static let maximumWatchlistItems = 14
    private static let maximumNewEpisodeItems = 10
    private static let maximumItems = 24
    private(set) var invalidationState: InvalidationState = .ready
    private(set) var publicationState: PublicationState = .ready
    private(set) var publicationFailureCount = 0
    private(set) var publicationRetryAttempt = 0
    var clearPending: Bool { invalidationState == .pending }
    var clearFailed: Bool { invalidationState == .failed }
    private let writer: TopShelfSnapshotWriter?
    private var observedRuntimeID: String?
    private let changed: @MainActor () -> Void
    private let now: @Sendable () -> Date
    private var invalidationTask: Task<Void, Never>?
    private var invalidationRequest = 0
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private var recoveryPublisher: RecoveryPublisher?
    private var recoveryTask: Task<Void, Never>?
    private var recoveryRequest = 0

    init(
        container: URL?,
        changed: @escaping @MainActor () -> Void = { TVTopShelfContentProvider.topShelfContentDidChange() },
        now: @escaping @Sendable () -> Date = { Date() },
        retryDelays: [Duration] = TopShelfSnapshotStore.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        writer = container.map { TopShelfSnapshotWriter(container: $0) }
        self.changed = changed
        self.now = now
        self.retryDelays = retryDelays
        self.sleep = sleep
    }

    init(writer: TopShelfSnapshotWriter?, changed: @escaping @MainActor () -> Void = {},
         now: @escaping @Sendable () -> Date = { Date() },
         retryDelays: [Duration] = TopShelfSnapshotStore.defaultRetryDelays,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.writer = writer
        self.changed = changed
        self.now = now
        self.retryDelays = retryDelays
        self.sleep = sleep
    }

    /// Sequence invalidation is immediate. Ordinary unlink stays the short synchronous privacy boundary; only its
    /// rejected-unlink fallback is detached, with publication denied and an explicit pending/failure state meanwhile.
    func clear() {
        cancelPublicationRecovery()
        guard let writer else {
            setPublicationState(.ready)
            return
        }
        writer.invalidate()
        guard !clearPending else { return }
        guard let unlinkError = writer.unlink(), unlinkError != .ENOENT else {
            invalidationState = .ready
            setPublicationState(.ready)
            changed()
            return
        }
        invalidationState = .pending
        invalidationRequest &+= 1
        let request = invalidationRequest
        invalidationTask = Task { [weak self, writer] in
            let failure: (any Error)?
            do {
                try await writer.fallbackClear()
                failure = nil
            } catch {
                failure = error
            }
            guard let self, request == invalidationRequest else { return }
            invalidationTask = nil
            if let failure {
                invalidationState = .failed
                DenLog.shared.warning(.app, "top shelf: clear failed (\(failure.localizedDescription))")
            } else {
                invalidationState = .ready
                setPublicationState(.ready)
            }
            changed()
        }
    }

    func waitForInvalidation() async { await invalidationTask?.value }
    func waitForPublicationRecovery() async { await recoveryTask?.value }

    func setRecoveryPublisher(_ publisher: @escaping RecoveryPublisher) {
        let wasUnavailable = recoveryPublisher == nil
        recoveryPublisher = publisher
        // RootView normally registers before a publication can fail. If launch work wins that race, adopt the
        // already-visible failure exactly once when recovery first becomes available instead of waiting for a tap.
        if wasUnavailable, publicationState == .failed, recoveryTask == nil {
            startPublicationRecovery(immediate: false)
        }
    }

    /// A manual request replaces any sleeping cycle and spends the same bounded attempt budget, beginning now.
    func retryPublication() {
        guard publicationState != .ready, recoveryPublisher != nil else { return }
        startPublicationRecovery(immediate: true)
    }

    // swiftlint:disable:next cyclomatic_complexity
    func publish(profile: ProfileSession, images: TMDBImage,
                 newEpisodes: [TopShelfSnapshot.Item] = [],
                 continuingRevision: Int? = nil,
                 continuing: @MainActor () async -> [ContinueItem],
                 requiresPolicyChecks: Bool = true,
                 allows: @escaping @MainActor @Sendable (MediaIdentifier) async -> Bool = { _ in false },
                 isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
                 authority: TitleAvailability.AuthorityToken? = nil,
                 beforeCommit: @escaping @Sendable () async -> Void = {}) async {
        guard let writer, profile.runtime.isActive, isCurrent() else { return }
        if clearFailed { clear() }
        if let invalidationTask { await invalidationTask.value }
        guard invalidationState == .ready, profile.runtime.isActive, isCurrent() else { return }
        observe(profile)
        let fence = profile.runtime.fence
        let sequence = writer.reserve()
        let input = continuingRevision.map {
            TopShelfSnapshotWriter.PublicationInput(
                profileID: profile.identity.rawValue,
                sessionID: profile.runtimeAuthorityID,
                libraryRevision: profile.library.contentRevision,
                presentationRevision: profile.library.presentationRevision,
                continuingRevision: $0,
                interfaceLanguage: profile.preferences.interfaceLanguage.rawValue,
                images: images,
                newEpisodes: newEpisodes
            )
        }
        if let input, !writer.shouldBuild(sequence, input: input, now: now()) {
            publicationSucceeded()
            return
        }
        let items = await continuing()
        guard fence.isCurrent, !Task.isCancelled, writer.isCurrent(sequence), isCurrent() else { return }
        var snapshot = Self.makeSnapshot(profile: profile, images: images, newEpisodes: newEpisodes,
                                         continuing: items, sequence: sequence, now: now())
        if requiresPolicyChecks {
            guard let permitted = await TopShelfPolicyFilter.permitted(snapshot.sections.flatMap(\.items),
                isCurrent: { fence.isCurrent && writer.isCurrent(sequence) && isCurrent() },
                allows: allows) else { return }
            snapshot.sections = snapshot.sections.compactMap { section in
                let items = section.items.filter { permitted[$0.displayURL] == true }
                return items.isEmpty ? nil : .init(title: section.title, items: items)
            }
        }
        // The policy/continuing awaits can outlive a source replacement. Fence the exact add-on authority at the
        // final publication boundary as well as at the composition root.
        guard fence.isCurrent, !Task.isCancelled, writer.isCurrent(sequence), isCurrent() else { return }
        do {
            let wrote = try await writer.write(snapshot, input: input, authority: authority,
                                               beforeCommit: beforeCommit)
            guard fence.isCurrent, !Task.isCancelled, writer.isCurrent(sequence) else { return }
            // Revision counters do not share the provider authority lock. If one moves during detached staging,
            // synchronously revoke the just-replaced artifact before returning; the matching observation pass will
            // rebuild it. Provider/profile invalidation already advances the writer sequence and takes the guard above.
            guard isCurrent() else { clear(); return }
            publicationSucceeded()
            if wrote { changed() }
        } catch {
            guard fence.isCurrent, !Task.isCancelled, writer.isCurrent(sequence), isCurrent() else { return }
            publicationFailed(error)
        }
    }

    func bind(to household: HouseholdModel, controls: ParentalControls? = nil) {
        clear() // Discard a prior process's snapshot before a remembered profile is resolved.
        household.observeProfileActivation { [weak self] in self?.observe($0) }
        controls?.onPolicyChange = { [weak self] in self?.clear() }
    }

    private func observe(_ profile: ProfileSession) {
        guard observedRuntimeID != profile.runtimeAuthorityID else { return }
        observedRuntimeID = profile.runtimeAuthorityID
        profile.runtime.onInvalidation { [weak self] in self?.clear() }
    }

    private func publicationSucceeded() {
        cancelPublicationRecovery()
        setPublicationState(.ready)
    }

    private func publicationFailed(_ error: any Error) {
        publicationFailureCount &+= 1
        DenLog.shared.warning(.app, "top shelf: publish failed; recovery is "
                              + (recoveryPublisher == nil ? "unavailable" : "bounded")
                              + " (\(String(describing: error)))")
        guard recoveryTask == nil else {
            setPublicationState(.retrying)
            return
        }
        guard recoveryPublisher != nil, !retryDelays.isEmpty else {
            setPublicationState(.failed)
            return
        }
        startPublicationRecovery(immediate: false)
    }

    private func startPublicationRecovery(immediate: Bool) {
        cancelPublicationRecovery()
        guard recoveryPublisher != nil, !retryDelays.isEmpty else {
            setPublicationState(.failed)
            return
        }
        recoveryRequest &+= 1
        let request = recoveryRequest
        var delays = retryDelays
        if immediate { delays[delays.startIndex] = .zero }
        publicationRetryAttempt = 0
        setPublicationState(.retrying)
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            for (offset, delay) in delays.enumerated() {
                do { try await sleep(delay) } catch { return }
                guard !Task.isCancelled, request == recoveryRequest, let publisher = recoveryPublisher else { return }
                publicationRetryAttempt = offset + 1
                DenLog.shared.info(.app, "top shelf: recovery attempt \(offset + 1)/\(delays.count)")
                await publisher()
                guard !Task.isCancelled, request == recoveryRequest else { return }
                if publicationState == .ready { return }
            }
            guard !Task.isCancelled, request == recoveryRequest else { return }
            recoveryTask = nil
            setPublicationState(.failed)
            DenLog.shared.warning(.app, "top shelf: bounded publication recovery exhausted after \(delays.count) attempts")
        }
    }

    private func cancelPublicationRecovery() {
        recoveryRequest &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        publicationRetryAttempt = 0
    }

    private func setPublicationState(_ state: PublicationState) {
        if publicationState != state { publicationState = state }
    }

    private static var sharedContainerURL: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DenAppGroup") as? String,
              !group.isEmpty, !group.contains("$(") else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static func makeSnapshot(profile: ProfileSession, images: TMDBImage,
                             newEpisodes: [TopShelfSnapshot.Item] = [], continuing: [ContinueItem],
                             sequence: UInt64, now: Date = Date()) -> TopShelfSnapshot {
        let image = images
        let language = profile.preferences.interfaceLanguage
        let locale = Locale(identifier: language.localeIdentifier)
        let continuing = continuing
            .prefix(maximumContinueItems)
            .compactMap { item -> TopShelfSnapshot.Item? in
                let media = item.id
                let title: String
                let artwork: URL?
                let progress: Double
                switch item {
                case .episode(let entry):
                    title = "\(entry.series.title) · S\(entry.coord.season) E\(entry.coord.episode)"
                        + (entry.upcoming.map { " · " + $0.text(locale: locale) } ?? "")
                    artwork = image.still(entry.stillPath, .w300)
                        ?? image.backdrop(entry.series.backdropPath, .w780)
                        ?? image.poster(entry.series.posterPath, .w500)
                    progress = entry.fraction
                case .movie(let movie, let fraction, _):
                    title = movie.title
                    artwork = image.backdrop(movie.backdropPath, .w780) ?? image.poster(movie.posterPath, .w500)
                    progress = fraction
                }
                guard let artwork, let destination = mediaURL(media) else { return nil }
                return TopShelfSnapshot.Item(id: "continue-\(media.mediaType.rawValue)-\(media.id.rawValue)",
                                             title: title, imageURL: artwork, displayURL: destination,
                                             shape: .hdtv, progress: progress)
            }

        let watchlist: [TopShelfSnapshot.Item] = profile.library.watchlist
            .prefix(maximumWatchlistItems)
            .compactMap { record -> TopShelfSnapshot.Item? in
                guard let artwork = image.poster(record.posterPath, .w500),
                      let destination = mediaURL(record.id) else { return nil }
                return TopShelfSnapshot.Item(id: "watchlist-\(record.id.mediaType.rawValue)-\(record.id.id.rawValue)",
                                             title: record.title, imageURL: artwork, displayURL: destination,
                                             shape: .poster, progress: nil)
            }

        let sections = sections(locale: locale, newEpisodes: newEpisodes,
                                continuing: continuing, watchlist: watchlist)
        return TopShelfSnapshot(version: 2, profileID: profile.identity.rawValue, sessionID: profile.runtimeAuthorityID,
                                sequence: sequence, expiresAt: now.addingTimeInterval(TopShelfSnapshotReader.lifetime),
                                generatedAt: now, interfaceLanguage: language.rawValue, sections: sections)
    }

    private static func sections(locale: Locale, newEpisodes: [TopShelfSnapshot.Item],
                                 continuing: [TopShelfSnapshot.Item],
                                 watchlist: [TopShelfSnapshot.Item]) -> [TopShelfSnapshot.Section] {
        var sections: [TopShelfSnapshot.Section] = []
        var remaining = maximumItems
        let newEpisodes = Array(newEpisodes.prefix(min(maximumNewEpisodeItems, remaining)))
        remaining -= newEpisodes.count
        if !newEpisodes.isEmpty {
            sections.append(.init(title: AppLocalization.string("New Episodes", locale: locale), items: newEpisodes))
        }
        let continuing = Array(continuing.prefix(remaining))
        remaining -= continuing.count
        if !continuing.isEmpty {
            sections.append(.init(title: AppLocalization.string("Continue Watching", locale: locale),
                                  items: continuing))
        }
        let watchlist = Array(watchlist.prefix(remaining))
        if !watchlist.isEmpty {
            sections.append(.init(title: AppLocalization.string("Watchlist", locale: locale), items: watchlist))
        }
        return sections
    }

    /// A followed series' episode that just came out, with sources found (`AppModel.checkNewEpisodes`).
    static func newEpisodeItems(_ model: AppModel) -> [TopShelfSnapshot.Item] {
        model.newEpisodes.prefix(maximumNewEpisodeItems).compactMap { new -> TopShelfSnapshot.Item? in
            let series = model.newEpisodeItem(new)
            guard let artwork = model.images.backdrop(series.backdropPath, .w780)
                    ?? model.images.poster(series.posterPath, .w500),
                  let destination = mediaURL(new.identifier) else { return nil }
            return TopShelfSnapshot.Item(id: "new-tv-\(new.series.rawValue)", title: "\(new.title) · \(new.code)",
                                         imageURL: artwork, displayURL: destination, shape: .hdtv, progress: nil)
        }
    }

    private static func mediaURL(_ id: MediaIdentifier) -> URL? {
        DenContentLink.mediaURL(id)
    }
}
