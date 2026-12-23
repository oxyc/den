import DenKit
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import Den
// The Top Shelf contract, ownership and fault-boundary cases intentionally share one fixture file.
// swiftlint:disable file_length

@MainActor
private final class ShelfBarrier {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { release = $0 }
    }
    func started() async {
        if !entered { await withCheckedContinuation { waiter = $0 } }
    }
    func open() { release?.resume(); release = nil }
}

extension ProfileSessionTests {
    private func shelfDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func shelfItem(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: "/poster.jpg", backdropPath: "/backdrop.jpg", voteAverage: 0, releaseDate: nil)
    }

    @Test func topShelfAnnouncementRejectsSupersededAndCancelledTransitions() async {
        typealias Transition = TopShelfRecoveryAnnouncement.Transition
        var current: Transition? = .retrying
        var announcements: [String] = []

        await TopShelfRecoveryAnnouncement.postIfCurrent(
            .retrying, message: "Retrying",
            settle: { current = .publishFailed },
            current: { current }, post: { announcements.append($0) }
        )
        #expect(announcements.isEmpty, "a transition superseded during the view-update yield is silent")

        let barrier = ShelfBarrier()
        let cancelled = Task {
            await TopShelfRecoveryAnnouncement.postIfCurrent(
                .publishFailed, message: "Failed",
                settle: { await barrier.hold() },
                current: { current }, post: { announcements.append($0) }
            )
        }
        await barrier.started()
        cancelled.cancel()
        barrier.open()
        await cancelled.value
        #expect(announcements.isEmpty, "a cancelled old `.task(id:)` cannot announce after it resumes")

        await TopShelfRecoveryAnnouncement.postIfCurrent(
            .publishFailed, message: "Failed", settle: {},
            current: { current }, post: { announcements.append($0) }
        )
        #expect(announcements == ["Failed"])
    }

    @Test func topShelfHeldProjectionCannotMixReplacementProfile() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-shelf"))
        let household = HouseholdModel(activeProfile: owner)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        await owner.library.addToWatchlist(shelfItem(1, "Owner private"))
        await kid.library.addToWatchlist(shelfItem(2, "Kid current"))
        let barrier = ShelfBarrier()
        let old = Task { await store.publish(profile: owner, images: TMDBImage(), continuing: {
            await barrier.hold()
            return [.movie(shelfItem(3, "Owner continuing"), fraction: 0.4, timeSeconds: 42)]
        }, requiresPolicyChecks: false) }
        await barrier.started()
        household.activate(kid)
        await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        barrier.open()
        await old.value
        let snapshot = try #require(TopShelfSnapshotReader.load(from: directory))
        #expect(snapshot.profileID == kid.identity.rawValue)
        #expect(snapshot.sections.flatMap(\.items).map(\.title) == ["Kid current"])
    }

    @Test func topShelfStagedOldWriteCannotReplaceNewProfileOrSurviveForget() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-shelf-write"))
        let household = HouseholdModel(activeProfile: owner)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        await owner.library.addToWatchlist(shelfItem(1, "Owner private"))
        await kid.library.addToWatchlist(shelfItem(2, "Kid current"))
        let barrier = ShelfBarrier()
        let old = Task { await store.publish(profile: owner, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false,
                                            beforeCommit: { await barrier.hold() }) }
        await barrier.started()
        household.activate(kid)
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        barrier.open()
        await old.value
        #expect(TopShelfSnapshotReader.load(from: directory)?.profileID == kid.identity.rawValue)

        await kid.library.addToWatchlist(shelfItem(3, "Kid changed"))
        let forgetBarrier = ShelfBarrier()
        let forgetting = Task { await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false,
                                                    beforeCommit: { await forgetBarrier.hold() }) }
        await forgetBarrier.started()
        _ = household.suspendActiveProfileForTransition()
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        forgetBarrier.open()
        await forgetting.value
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(TopShelfSnapshotReader.fileName).path))
        household.resumeActiveProfileAfterFailedTransition(kid)
        await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        #expect(TopShelfSnapshotReader.load(from: directory)?.profileID == kid.identity.rawValue)
        kid.deactivateRuntime()
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
    }

    @Test func topShelfSameProfileReverseWritesAndExpiryUseActualReader() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        let barrier = ShelfBarrier()
        let old = Task { await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false,
                                            beforeCommit: { await barrier.hold() }) }
        await barrier.started()
        await profile.library.addToWatchlist(shelfItem(3, "Newest"))
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        let latest = try #require(TopShelfSnapshotReader.load(from: directory))
        barrier.open()
        await old.value
        #expect(TopShelfSnapshotReader.load(from: directory) == latest)
        #expect(latest.sections.flatMap(\.items).map(\.title) == ["Newest"])
        #expect(TopShelfSnapshotReader.load(from: directory, now: latest.expiresAt) == nil)
        #expect(TopShelfSnapshotReader.load(from: directory, now: latest.generatedAt.addingTimeInterval(-1)) == nil)
        let legacy = Data(#"{"generatedAt":0,"sections":[]}"#.utf8)
        try legacy.write(to: directory.appendingPathComponent(TopShelfSnapshotReader.fileName))
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        store.clear()
    }

    @Test func topShelfFailedWriteCanRetryWithoutClaimingPublication() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        var changes = 0
        let retrySleep = ShelfBarrier()
        let store = TopShelfSnapshotStore(container: directory, changed: { changes += 1 },
                                          retryDelays: [.seconds(1)],
                                          sleep: { _ in await retrySleep.hold() })
        store.bind(to: household)
        store.setRecoveryPublisher {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }
        let before = changes
        try FileManager.default.removeItem(at: directory)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        await retrySleep.started()
        #expect(changes == before && store.publicationState == .retrying)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        retrySleep.open()
        await store.waitForPublicationRecovery()
        #expect(changes == before + 1)
        #expect(store.publicationState == .ready)
        #expect(TopShelfSnapshotReader.load(from: directory) != nil)
    }
}

extension ProfileSessionTests {
    @Test func topShelfTransientReplaceFailureRebuildsAndRetriesFromCurrentState() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let failNextReplace = Mutex(false)
        let replaceCalls = Mutex(0)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                replaceCalls.withLock { $0 += 1 }
                if failNextReplace.withLock({ value in
                    if value { value = false; return true }
                    return false
                }) { return .EIO }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer, retryDelays: [.zero])
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Before"))
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        var recoveryBuilds = 0
        store.setRecoveryPublisher {
            recoveryBuilds += 1
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }

        await profile.library.addToWatchlist(shelfItem(2, "After"))
        failNextReplace.withLock { $0 = true }
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        #expect(store.publicationState == .retrying)
        await store.waitForPublicationRecovery()

        #expect(store.publicationState == .ready && store.publicationFailureCount == 1)
        #expect(recoveryBuilds == 1 && replaceCalls.withLock { $0 } == 3)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title)
            == ["After", "Before"])
    }

    @Test func topShelfReadbackFailureDoesNotClaimSuccessBeforeVerifiedRetry() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rejectReadback = Mutex(true)
        let readbacks = Mutex(0)
        let commits = Mutex(0)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            readback: { container, now in
                readbacks.withLock { $0 += 1 }
                if rejectReadback.withLock({ value in
                    if value { value = false; return true }
                    return false
                }) { return nil }
                return TopShelfSnapshotReader.load(from: container, now: now)
            },
            didCommit: { commits.withLock { $0 += 1 } },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer, retryDelays: [.zero])
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Verified"))
        store.setRecoveryPublisher {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }

        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        #expect(store.publicationState == .retrying && commits.withLock { $0 } == 0)
        await store.waitForPublicationRecovery()

        #expect(store.publicationState == .ready)
        #expect(readbacks.withLock { $0 } == 2 && commits.withLock { $0 } == 1)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title) == ["Verified"])
    }

    @Test func topShelfFailedRenewalCannotBecomeReadyThroughUnchangedSuppression() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Mutex(Date())
        let rejectNextReadback = Mutex(false)
        let readbacks = Mutex(0)
        let replaces = Mutex(0)
        let retrySleep = ShelfBarrier()
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                replaces.withLock { $0 += 1 }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            readback: { container, now in
                readbacks.withLock { $0 += 1 }
                if rejectNextReadback.withLock({ value in
                    if value { value = false; return true }
                    return false
                }) { return nil }
                return TopShelfSnapshotReader.load(from: container, now: now)
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(
            writer: writer, now: { clock.withLock { $0 } }, retryDelays: [.seconds(1)],
            sleep: { _ in await retrySleep.hold() }
        )
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Renewed"))
        store.setRecoveryPublisher {
            await store.publish(profile: profile, images: TMDBImage(), continuingRevision: 1,
                                continuing: { [] }, requiresPolicyChecks: false)
        }
        await store.publish(profile: profile, images: TMDBImage(), continuingRevision: 1,
                            continuing: { [] }, requiresPolicyChecks: false)

        clock.withLock { $0 = $0.addingTimeInterval(TopShelfSnapshotWriter.renewalInterval + 1) }
        rejectNextReadback.withLock { $0 = true }
        await store.publish(profile: profile, images: TMDBImage(), continuingRevision: 1,
                            continuing: { [] }, requiresPolicyChecks: false)
        await retrySleep.started()
        #expect(store.publicationState == .retrying)
        #expect(replaces.withLock { $0 } == 2 && readbacks.withLock { $0 } == 2)

        retrySleep.open()
        await store.waitForPublicationRecovery()
        #expect(store.publicationState == .ready)
        #expect(replaces.withLock { $0 } == 3 && readbacks.withLock { $0 } == 3,
                "the retry must renew and verify instead of trusting the prior committed input")
    }

    @Test func topShelfFailureBeforeRecoveryRegistrationIsAdoptedOnce() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageAvailable = Mutex(false)
        let replaces = Mutex(0)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                replaces.withLock { $0 += 1 }
                guard storageAvailable.withLock({ $0 }) else { return .EIO }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer, retryDelays: [.zero])
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Recovered after registration"))
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        #expect(store.publicationState == .failed && replaces.withLock { $0 } == 1)

        storageAvailable.withLock { $0 = true }
        store.setRecoveryPublisher {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }
        await store.waitForPublicationRecovery()
        #expect(store.publicationState == .ready && replaces.withLock { $0 } == 2)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title)
            == ["Recovered after registration"])
    }

    @Test(.timeLimit(.minutes(1)))
    func topShelfReadbackDoesNotHoldWriterOrProviderAuthorityLocks() async throws {
        let directory = try shelfDirectory()
        let cacheDirectory = try shelfDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: cacheDirectory)
        }
        let readbackStarted = Mutex(false)
        let releaseReadback = DispatchSemaphore(value: 0)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            readback: { container, now in
                readbackStarted.withLock { $0 = true }
                releaseReadback.wait()
                return TopShelfSnapshotReader.load(from: container, now: now)
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer)
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Held readback"))
        let availability = TitleAvailability(
            cache: DiskCacheStore(directory: cacheDirectory), authority: { "provider-a" },
            check: { _, _ in .unknown }
        )
        let authority = availability.captureAuthority()
        let publishing = Task {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false, authority: authority)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !readbackStarted.withLock({ $0 }), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(readbackStarted.withLock { $0 })
        Task.detached {
            try? await Task.sleep(for: .seconds(1))
            releaseReadback.signal()
        }

        let started = clock.now
        availability.invalidateAll()
        store.clear()
        let elapsed = started.duration(to: clock.now)
        releaseReadback.signal()
        await publishing.value

        #expect(elapsed < .milliseconds(250),
                "provider invalidation and clear must not wait for App Group read/decode")
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
    }

    @Test func topShelfProfileSwitchBeforeRetryUsesCurrentRecoveryPublisher() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageAvailable = Mutex(true)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                guard storageAvailable.withLock({ $0 }) else { return .EIO }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer, retryDelays: [.seconds(60)])
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-recovery-current"))
        let household = HouseholdModel(activeProfile: owner)
        store.bind(to: household)
        store.setRecoveryPublisher {
            let current = household.activeProfile
            await store.publish(profile: current, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }
        await owner.library.addToWatchlist(shelfItem(1, "Owner prior"))
        await store.publish(profile: owner, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)

        storageAvailable.withLock { $0 = false }
        await owner.library.addToWatchlist(shelfItem(2, "Owner failed"))
        await store.publish(profile: owner, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        #expect(store.publicationState == .retrying)
        household.activate(kid)
        #expect(store.publicationState == .ready && TopShelfSnapshotReader.load(from: directory) == nil)

        await kid.library.addToWatchlist(shelfItem(3, "Kid current"))
        await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        #expect(store.publicationState == .retrying)
        storageAvailable.withLock { $0 = true }
        store.retryPublication()
        await store.waitForPublicationRecovery()

        let snapshot = try #require(TopShelfSnapshotReader.load(from: directory))
        #expect(store.publicationState == .ready && snapshot.profileID == kid.identity.rawValue)
        #expect(snapshot.sections.flatMap(\.items).map(\.title) == ["Kid current"])
    }

    @Test func topShelfRapidManualRetryReplacesInFlightAttemptWithoutDuplicateRefresh() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let failFirstReplace = Mutex(true)
        let commits = Mutex(0)
        let firstRetryHeld = ShelfBarrier()
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                if failFirstReplace.withLock({ value in
                    if value { value = false; return true }
                    return false
                }) { return .EIO }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            didCommit: { commits.withLock { $0 += 1 } },
            automaticallyCleansStages: false
        )
        var refreshes = 0
        var recoveryCalls = 0
        let superseded = shelfItem(1, "Superseded")
        let newest = shelfItem(2, "Newest")
        let store = TopShelfSnapshotStore(writer: writer, changed: { refreshes += 1 },
                                           retryDelays: [.seconds(60)])
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        store.setRecoveryPublisher {
            recoveryCalls += 1
            let call = recoveryCalls
            await store.publish(profile: profile, images: TMDBImage(), continuingRevision: call,
                                continuing: {
                if call == 1 { await firstRetryHeld.hold() }
                return [.movie(call == 1 ? superseded : newest, fraction: 0.5, timeSeconds: 30)]
            }, requiresPolicyChecks: false)
        }
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        #expect(store.publicationState == .retrying)

        store.retryPublication()
        await firstRetryHeld.started()
        store.retryPublication()
        await store.waitForPublicationRecovery()
        firstRetryHeld.open()
        await Task.yield()

        #expect(recoveryCalls == 2 && commits.withLock { $0 } == 1 && refreshes == 1)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title) == ["Newest"])
    }

    @Test func topShelfRepeatedFailureUsesBoundedBackoffAndOneRecoveryOwner() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let replaces = Mutex(0)
        let sleeps = Mutex<[Duration]>([])
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { _, _ in replaces.withLock { $0 += 1 }; return .EIO },
            automaticallyCleansStages: false
        )
        let delays: [Duration] = [.seconds(1), .seconds(4), .seconds(16)]
        let store = TopShelfSnapshotStore(
            writer: writer, retryDelays: delays,
            sleep: { delay in sleeps.withLock { $0.append(delay) } }
        )
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        store.setRecoveryPublisher {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }

        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false)
        await store.waitForPublicationRecovery()

        #expect(store.publicationState == .failed)
        #expect(store.publicationFailureCount == 4 && store.publicationRetryAttempt == 3)
        #expect(replaces.withLock { $0 } == 4, "one initial attempt plus exactly three coalesced retries")
        #expect(sleeps.withLock { $0 } == delays)
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
    }

    @Test func topShelfProfileReplacementCancelsRetryAndPublishesNoOldTitles() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageAvailable = Mutex(true)
        let retrySleep = ShelfBarrier()
        let writer = TopShelfSnapshotWriter(
            container: directory,
            replaceDestination: { source, destination in
                guard storageAvailable.withLock({ $0 }) else { return .EIO }
                guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
                return POSIXErrorCode(rawValue: errno) ?? .EIO
            },
            automaticallyCleansStages: false
        )
        let store = TopShelfSnapshotStore(writer: writer, retryDelays: [.seconds(1)],
                                          sleep: { _ in await retrySleep.hold() })
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-recovery"))
        let household = HouseholdModel(activeProfile: owner)
        store.bind(to: household)
        await owner.library.addToWatchlist(shelfItem(1, "Owner title"))
        await store.publish(profile: owner, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        store.setRecoveryPublisher {
            let current = household.activeProfile
            await store.publish(profile: current, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false)
        }

        await owner.library.addToWatchlist(shelfItem(2, "Owner changed"))
        storageAvailable.withLock { $0 = false }
        await store.publish(profile: owner, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        await retrySleep.started()
        household.activate(kid)
        await kid.library.addToWatchlist(shelfItem(3, "Kid current"))
        storageAvailable.withLock { $0 = true }
        await store.publish(profile: kid, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        retrySleep.open()
        await Task.yield()

        let snapshot = try #require(TopShelfSnapshotReader.load(from: directory))
        #expect(store.publicationState == .ready)
        #expect(snapshot.profileID == kid.identity.rawValue)
        #expect(snapshot.sections.flatMap(\.items).map(\.title) == ["Kid current"])
    }

    @Test func topShelfRelaunchReplacesStaleSnapshotAndCleansOrphanStage() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: old)
        await old.library.addToWatchlist(shelfItem(1, "Old process"))
        let initialWriter = TopShelfSnapshotWriter(container: directory)
        let initial = TopShelfSnapshotStore(writer: initialWriter, changed: {})
        await initial.publish(profile: old, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        // The old process's own launch cleanup ends before that process does. Left running, it is a second cleaner
        // the relaunch never waits for: it can hold the orphan's lock when the relaunched pass reaches it (which
        // then skips it as live) and be preempted before its unlink, leaving the orphan for the assertion below.
        _ = await initialWriter.waitForOrphanCleanup()
        let orphan = directory.appendingPathComponent(".top-shelf-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json")
        try Data("orphan".utf8).write(to: orphan)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-TopShelfSnapshotWriter.staleStageAge - 1)],
            ofItemAtPath: orphan.path
        )

        let current = makeSession(identity: ProfileIdentity(rawValue: "relaunch-current"))
        _ = HouseholdModel(activeProfile: current)
        await current.library.addToWatchlist(shelfItem(2, "Current process"))
        let relaunchedWriter = TopShelfSnapshotWriter(container: directory, automaticallyCleansStages: true)
        let relaunched = TopShelfSnapshotStore(writer: relaunchedWriter)
        await relaunched.publish(profile: current, images: TMDBImage(), continuing: { [] },
                                 requiresPolicyChecks: false)
        _ = await relaunchedWriter.waitForOrphanCleanup()

        let snapshot = try #require(TopShelfSnapshotReader.load(from: directory))
        #expect(snapshot.profileID == current.identity.rawValue)
        #expect(snapshot.sections.flatMap(\.items).map(\.title) == ["Current process"])
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }
}

extension ProfileSessionTests {
    @Test func topShelfCancellationCannotCommitStagedFile() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        let barrier = ShelfBarrier()
        let held = Task { await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false,
                                              beforeCommit: { await barrier.hold() }) }
        await barrier.started()
        held.cancel()
        barrier.open()
        await held.value
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        let stages = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".top-shelf-") }
        #expect(stages.isEmpty)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        #expect(TopShelfSnapshotReader.load(from: directory) != nil)
    }

    @Test func topShelfUnlinkFailureInvalidatesInPlaceAndTotalFailureHasRetry() async throws {
        let directory = try shelfDirectory()
        let destination = directory.appendingPathComponent(TopShelfSnapshotReader.fileName)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        store.clear()
        await store.waitForInvalidation()
        #expect(!store.clearFailed)
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: destination.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        store.clear()
        await store.waitForInvalidation()
        #expect(store.clearFailed, "total filesystem rejection is visible, not a successful revocation")
        #expect(TopShelfSnapshotReader.load(from: directory) != nil, "document the unavoidable storage-failure boundary")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        store.clear()
        await store.waitForInvalidation()
        #expect(!store.clearFailed)
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
    }
}

extension ProfileSessionTests {
    // The held fallback, old write and replacement publication are one privacy-boundary scenario.
    // swiftlint:disable:next function_body_length
    @Test func topShelfHeldFallbackClearFencesOldWriteAndNewPublicationWaitsOffMain() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let initialStore = TopShelfSnapshotStore(container: directory, changed: {})
        initialStore.bind(to: household)
        await profile.library.addToWatchlist(shelfItem(1, "Initial"))
        await initialStore.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                   requiresPolicyChecks: false)

        let fallback = ShelfBarrier()
        let staged = ShelfBarrier()
        let fallbackWasMain = Mutex<Bool?>(nil)
        let writer = TopShelfSnapshotWriter(
            container: directory,
            removeDestination: { _ in .EACCES },
            beforeFallbackClear: {
                fallbackWasMain.withLock { $0 = Thread.isMainThread }
                await fallback.hold()
            },
            automaticallyCleansStages: false
        )
        var changes = 0
        let store = TopShelfSnapshotStore(writer: writer, changed: { changes += 1 })
        let old = Task {
            await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                requiresPolicyChecks: false, beforeCommit: { await staged.hold() })
        }
        await staged.started()
        let clearStarted = ContinuousClock.now
        store.clear()
        let clearMainTime = ContinuousClock.now - clearStarted
        await fallback.started()
        #expect(store.invalidationState == .pending && !store.clearFailed,
                "the in-app pending notice is observable throughout the held fallback")
        #expect(fallbackWasMain.withLock { $0 } == false)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title) == ["Initial"],
                "the Top Shelf provider's real reader keeps serving the prior snapshot while fallback is pending")

        await profile.library.addToWatchlist(shelfItem(2, "Current"))
        var projections = 0
        let current = Task {
            await store.publish(profile: profile, images: TMDBImage(), continuing: {
                projections += 1
                return []
            }, requiresPolicyChecks: false)
        }
        await Task.yield()
        #expect(projections == 0, "a new projection waits until the prior snapshot is durably invalidated")
        staged.open()
        await old.value
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title) == ["Initial"])
        fallback.open()
        await current.value

        #expect(!store.clearPending && !store.clearFailed)
        #expect(projections == 1)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).map(\.title)
            == ["Current", "Initial"])
        #expect(changes == 2, "durable clear and the new publication each notify the extension")
        print("BENCH Top Shelf held fallback: clear() main-actor handoff \(clearMainTime); fallback main-thread=false")
    }

    @Test func topShelfUnchangedPollSkipsProjectionPolicyWriteAndRefreshUntilRenewal() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Mutex(Date(timeIntervalSince1970: 2_000_000_000))
        let commits = Mutex(0)
        let commitThreads = Mutex<[Bool]>([])
        let writer = TopShelfSnapshotWriter(container: directory, didCommit: {
            commits.withLock { $0 += 1 }
            commitThreads.withLock { $0.append(Thread.isMainThread) }
        }, automaticallyCleansStages: false)
        var refreshes = 0
        let store = TopShelfSnapshotStore(writer: writer, changed: { refreshes += 1 },
                                          now: { clock.withLock { $0 } })
        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        await profile.library.addToWatchlist(shelfItem(1, "Allowed"))
        var projections = 0
        var policyChecks = 0
        func publish(revision: Int = 1) async {
            await store.publish(profile: profile, images: TMDBImage(), continuingRevision: revision, continuing: {
                projections += 1
                return []
            }, allows: { _ in policyChecks += 1; return true })
        }

        await publish()
        let firstPolicyChecks = policyChecks
        for _ in 0..<3 { await publish() }
        #expect(projections == 1 && policyChecks == firstPolicyChecks)
        #expect(commits.withLock { $0 } == 1 && refreshes == 1)

        await publish(revision: 2)
        #expect(projections == 2 && policyChecks == firstPolicyChecks * 2)
        #expect(commits.withLock { $0 } == 1 && refreshes == 1,
                "content equality excludes source revisions, sequence and timestamps")

        clock.withLock { $0.addTimeInterval(TopShelfSnapshotWriter.renewalInterval + 1) }
        await publish(revision: 2)
        #expect(projections == 3 && policyChecks == firstPolicyChecks * 3)
        #expect(commits.withLock { $0 } == 2 && refreshes == 2)

        await profile.library.addToWatchlist(shelfItem(2, "Changed"))
        try FileManager.default.removeItem(at: directory)
        await publish()
        #expect(commits.withLock { $0 } == 2 && refreshes == 2)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        await publish()
        #expect(commits.withLock { $0 } == 3 && refreshes == 3)
        #expect(projections == 5, "a failed changed publication is rebuilt and retried")
        #expect(commitThreads.withLock { $0.allSatisfy { !$0 } }, "durable publication stays off-main")
        print("BENCH Top Shelf polls: 8 calls, projections \(projections), policy \(policyChecks), "
            + "durable writes \(commits.withLock { $0 }), refreshes \(refreshes), main-thread durable writes 0")
    }

    // Namespace saturation, automatic pagination and a held live writer belong in one cleanup scenario.
    // swiftlint:disable:next function_body_length
    @Test func topShelfOrphanCleanupIsBoundedAndPreservesFreshForeignAndLiveStages() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let old = now.addingTimeInterval(-TopShelfSnapshotWriter.staleStageAge - 1)
        var unrelated: [URL] = []
        for index in 0..<(TopShelfSnapshotWriter.maximumCleanupEntries + 16) {
            let url = directory.appendingPathComponent(String(format: ".%03d-unrelated", index))
            try Data().write(to: url)
            unrelated.append(url)
        }
        var stale: [URL] = []
        for index in 0..<12 {
            let uuid = String(format: "00000000-0000-0000-0000-%012d", index)
            let url = directory.appendingPathComponent(".top-shelf-\(uuid).json")
            try Data("orphan".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            stale.append(url)
        }
        let fresh = directory.appendingPathComponent(".top-shelf-ffffffff-ffff-ffff-ffff-ffffffffffff.json")
        let foreign = directory.appendingPathComponent(".top-shelf-not-a-writer-stage.json")
        try Data().write(to: fresh)
        try Data().write(to: foreign)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fresh.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: foreign.path)

        let profile = makeSession(identity: .existingOwner)
        _ = HouseholdModel(activeProfile: profile)
        let held = ShelfBarrier()
        let stagingWriter = TopShelfSnapshotWriter(container: directory, automaticallyCleansStages: false)
        let sequence = stagingWriter.reserve()
        let snapshot = TopShelfSnapshotStore.makeSnapshot(profile: profile, images: TMDBImage(), continuing: [],
                                                           sequence: sequence, now: now)
        let existing = Set(try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ))
        let writing = Task { try await stagingWriter.write(snapshot, input: nil, beforeCommit: { await held.hold() }) }
        await held.started()
        let live = try #require(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first { !existing.contains($0) })
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: live.path)

        let writer = TopShelfSnapshotWriter(container: directory, automaticallyCleansStages: true)
        let passes = await writer.waitForOrphanCleanup()
        #expect(passes.count >= 2, "the removal ceiling schedules bounded follow-up passes")
        #expect(writer.cleanupCandidateEnumerations() == 1,
                "follow-up pages reuse one filtered, sorted directory snapshot")
        #expect(passes.allSatisfy {
            $0.inspected <= TopShelfSnapshotWriter.maximumCleanupEntries
                && $0.removed <= TopShelfSnapshotWriter.maximumCleanupRemovals
        })
        #expect(passes.last?.hasMore == false)
        #expect(passes.reduce(0) { $0 + $1.removed } == stale.count)
        #expect(stale.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(unrelated.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                "more than one inspection page of unrelated App Group files cannot starve or be removed")
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(FileManager.default.fileExists(atPath: foreign.path))
        #expect(FileManager.default.fileExists(atPath: live.path), "the current writer lock protects even an old stage")

        let later = directory.appendingPathComponent(".top-shelf-eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee.json")
        try Data("later orphan".utf8).write(to: later)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: later.path)
        let subsequent = await writer.cleanupOrphanedStages(now: now)
        #expect(subsequent.removed == 1 && !FileManager.default.fileExists(atPath: later.path),
                "a later cleanup invocation takes a new snapshot and sees subsequent orphans")
        #expect(writer.cleanupCandidateEnumerations() == 2)

        writing.cancel()
        held.open()
        _ = try await writing.value
        #expect(!FileManager.default.fileExists(atPath: live.path))
    }
}

extension ProfileSessionTests {
    @Test func topShelfPolicyFilterDeduplicatesTitlesAndFencesDelayedEvidence() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: ProfileIdentity(rawValue: "kid-policy"))
        let replacement = makeSession(identity: ProfileIdentity(rawValue: "kid-replacement"))
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        let denied = shelfItem(1, "Too mature")
        let allowed = shelfItem(2, "Allowed")
        await profile.library.addToWatchlist(denied)
        await profile.library.addToWatchlist(allowed)
        var checked: [MediaIdentifier] = []
        await store.publish(profile: profile, images: TMDBImage(), continuing: {
            [.movie(denied, fraction: 0.4, timeSeconds: 42)]
        }, allows: { id in checked.append(id); return id != denied.identifier })
        let snapshot = try #require(TopShelfSnapshotReader.load(from: directory))
        #expect(snapshot.sections.flatMap(\.items).map(\.title) == ["Allowed"])
        #expect(checked.count == 2, "one policy lookup per title across both shelves")

        let barrier = ShelfBarrier()
        let held = Task { await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, allows: { id in
            if id == denied.identifier { await barrier.hold() }
            return true
        }) }
        await barrier.started()
        household.activate(replacement)
        barrier.open()
        await held.value
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
    }

    @Test func topShelfUnconfiguredTargetDoesNoProjectionOrRefreshWork() async {
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        var changes = 0
        var projections = 0
        let store = TopShelfSnapshotStore(container: nil, changed: { changes += 1 })
        store.bind(to: household)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { projections += 1; return [] },
                            requiresPolicyChecks: false)
        store.clear()
        #expect(changes == 0 && projections == 0 && !store.clearFailed)
    }
}

extension ProfileSessionTests {
    @Test func topShelfCeilingChangeRevokesHeldWriteAndRetryUsesNewPolicy() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = UserDefaults(suiteName: "shelf-policy-\(UUID())")!
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        let profile = makeSession(identity: .existingOwner, policy: controls)
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household, controls: controls)
        await profile.library.addToWatchlist(shelfItem(1, "Too mature"))
        let barrier = ShelfBarrier()
        let held = Task { await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, requiresPolicyChecks: false,
                                              beforeCommit: { await barrier.hold() }) }
        await barrier.started()
        #expect(controls.setCeiling("pg13", pin: nil))
        barrier.open()
        await held.value
        #expect(TopShelfSnapshotReader.load(from: directory) == nil)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] }, allows: { _ in false })
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.isEmpty == true)
        defaults.set("r", forKey: ParentalControls.ceilingKey)
        controls.reload()
        #expect(TopShelfSnapshotReader.load(from: directory) == nil, "a remote policy reload revokes too")
    }
}

@MainActor
private final class ShelfPolicyConcurrencyProbe {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var started: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var requests = 0
    private(set) var active = 0
    private(set) var peak = 0

    func check() async -> Bool {
        requests += 1
        active += 1
        peak = max(peak, active)
        if requests == 4 { started?.resume(); started = nil }
        if !released { await withCheckedContinuation { waiting.append($0) } }
        active -= 1
        return true
    }
    func firstBatch() async { if requests < 4 { await withCheckedContinuation { started = $0 } } }
    func release() { released = true; waiting.forEach { $0.resume() }; waiting.removeAll() }
}

extension ProfileSessionTests {
    @Test func topShelfNewEpisodesPreserveTheGlobalWorkAndMemoryBound() async {
        let profile = makeSession(identity: .existingOwner)
        for id in 1...14 { await profile.library.addToWatchlist(shelfItem(id, "Saved \(id)")) }
        let continuing: [ContinueItem] = (101...110).map {
            .movie(shelfItem($0, "Continuing \($0)"), fraction: 0.5, timeSeconds: 60)
        }
        let newEpisodes: [TopShelfSnapshot.Item] = (201...210).map {
            TopShelfSnapshot.Item(
                id: "new-tv-\($0)", title: "New \($0)",
                imageURL: URL(string: "https://image.example/\($0).jpg")!,
                displayURL: URL(string: "den://media/tv/\($0)")!, shape: .hdtv, progress: nil)
        }

        let snapshot = TopShelfSnapshotStore.makeSnapshot(
            profile: profile, images: TMDBImage(), newEpisodes: newEpisodes,
            continuing: continuing, sequence: 1)

        #expect(snapshot.sections.map(\.items.count) == [10, 10, 4])
        #expect(snapshot.sections.flatMap(\.items).count == 24)
    }

    @Test func topShelfPolicyFanoutIsBoundedAndUnrestrictedOwnerSkipsIt() async throws {
        let directory = try shelfDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let store = TopShelfSnapshotStore(container: directory, changed: {})
        store.bind(to: household)
        for id in 1...6 { await profile.library.addToWatchlist(shelfItem(id, "Title \(id)")) }
        let probe = ShelfPolicyConcurrencyProbe()
        let held = Task { await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                                              allows: { _ in await probe.check() }) }
        await probe.firstBatch()
        #expect(probe.requests == 4 && probe.peak == 4)
        probe.release()
        await held.value
        #expect(probe.requests == 6 && probe.peak == 4 && probe.active == 0)
        #expect(TopShelfSnapshotReader.load(from: directory)?.sections.flatMap(\.items).count == 6)
        await store.publish(profile: profile, images: TMDBImage(), continuing: { [] },
                            requiresPolicyChecks: false, allows: { _ in await probe.check() })
        #expect(probe.requests == 6, "unrestricted Owner does no evidence work")
    }
}
