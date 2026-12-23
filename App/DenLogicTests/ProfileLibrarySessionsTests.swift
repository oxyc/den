import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den
// Persistent-session fixtures intentionally stay together so directory and storage semantics use one source.
// swiftlint:disable file_length

@MainActor
// The rig and canonical directory fixtures are intentionally shared across the profile-session adversarial cases.
// swiftlint:disable:next type_body_length
struct ProfileLibrarySessionsTests {
    private let ownerID = ProfileDirectory.ProfileID(rawValue: "00112233445566778899aabbccddeeff")
    private let kidID = ProfileDirectory.ProfileID(rawValue: "11112222333344445555666677778888")
    private let secondKidID = ProfileDirectory.ProfileID(rawValue: "99990000111122223333444455556666")

    private struct ImmediateKidPolicyWriter: KidPolicyWriting {
        func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                 unknownRatings: ProfileDirectory.UnknownRatings,
                 isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
            -> KidProfilePolicyEngine.Outcome {
            guard await isAuthorized() else { throw KidPolicyWriter.WriteError.superseded }
            return .changed
        }
    }

    @MainActor
    private final class PostReconcileApprovalHold {
        var answer: AuthenticatedKidTitleApprovals?
        var isArmed = false
        private var arrived = false
        private var arrivalWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        init(answer: AuthenticatedKidTitleApprovals?) { self.answer = answer }

        func next() async -> AuthenticatedKidTitleApprovals? {
            guard isArmed else { return answer }
            arrived = true
            arrivalWaiter?.resume()
            arrivalWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
            return answer
        }

        func arrival() async {
            if arrived { return }
            await withCheckedContinuation { arrivalWaiter = $0 }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    @MainActor
    private final class KidPolicyPublication {
        var accepted = false
    }

    // The integration keeps the real session setup, sync/replacement, readback and adversarial identities together.
    // swiftlint:disable:next function_body_length
    @Test func kidPolicyOperationCrossesOnlyItsExactSyncReplacement() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        // The boundary `AppModel.resetSessionStateOnProfileChange` registers: every replacement of the active slot,
        // the sync's own included, retires the Owner-PIN Settings grant.
        rig.household.observeProfileBoundary { [controls = rig.controls] in controls.relockSettings() }
        let source = SnapshotSource(ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "12")), generation: "generation-1"
        ))
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig, householdRefresh: { source.snapshot })
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName
        )
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: source.snapshot, directoryRefresh: { source.snapshot }
        )
        await coordinator.resolvePersistentSelection()
        #expect(rig.controls.unlockSettings(pin: "1234"))
        let first = rig.household.activeProfile
        let sourcePINAuthority = rig.controls.settingsAuthorityGeneration
        let operation = AppModel.KidPolicyOperationAuthority(
            id: UUID(),
            source: .init(
                runtimeAuthorityID: first.runtimeAuthorityID,
                profile: kidID,
                householdGeneration: "generation-1"
            ),
            sourceProfileBoundary: 20,
            sourcePINAuthorityGeneration: sourcePINAuthority,
            sourcePresentationGeneration: 7
        )

        source.snapshot = ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "8")), generation: "generation-1"
        )
        await coordinator.syncPersistentState()
        let replacement = rig.household.activeProfile
        let current = AppModel.KidPolicyMutationAuthority(
            runtimeAuthorityID: replacement.runtimeAuthorityID,
            profile: kidID,
            householdGeneration: "generation-1"
        )

        #expect(replacement !== first)
        #expect(!first.runtime.fence.isCurrent)
        #expect(replacement.contentPolicy?.maximumAge == 8)
        #expect(sessions.currentSnapshot.generation == "generation-1")
        if case .valid(let readback) = sessions.currentSnapshot.state {
            #expect(readback.liveEntry(id: kidID)?.policy.maximumAge == 8)
        } else {
            Issue.record("the authenticated directory readback was unavailable")
        }
        #expect(operation.acceptsReadback(
            from: current, profileBoundary: 21,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration,
            presentationGeneration: 7,
            outcome: .changed
        ))
        #expect(!operation.acceptsReadback(
            from: current, profileBoundary: 22,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration &+ 1,
            presentationGeneration: 7,
            outcome: .changed
        ),
                "Kid -> Owner -> Kid ABA crosses another boundary and cannot adopt the operation")
        #expect(!operation.acceptsReadback(
            from: current, profileBoundary: 21,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration &+ 1,
            presentationGeneration: 7,
            outcome: .changed
        ), "a conflicting PIN authority generation cannot adopt the operation")
        #expect(!operation.acceptsReadback(
            from: .init(
                runtimeAuthorityID: replacement.runtimeAuthorityID,
                profile: secondKidID,
                householdGeneration: "generation-1"
            ),
            profileBoundary: 21,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration,
            presentationGeneration: 7,
            outcome: .changed
        ))
        #expect(!operation.acceptsReadback(
            from: .init(
                runtimeAuthorityID: replacement.runtimeAuthorityID,
                profile: kidID,
                householdGeneration: "generation-2"
            ),
            profileBoundary: 21,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration,
            presentationGeneration: 7,
            outcome: .changed
        ))
        #expect(!operation.acceptsReadback(
            from: current, profileBoundary: 21,
            pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration,
            presentationGeneration: 8,
            outcome: .changed
        ), "Menu/back or other navigation cannot lend success to the old presentation")
        }
    }

    // The production sync replaces the ProfileSession before its later presentation-authority await returns.
    // Menu in that interval must retire the mutation even though the exact durable directory value is already live.
    // swiftlint:disable:next function_body_length
    @Test func kidPolicyNavigationDuringPostReconcileAwaitCannotPublishCompletion() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let initial = ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "12")), generation: "generation-1"
        )
        let changed = ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "8")), generation: "generation-1"
        )
        let source = SnapshotSource(initial)
        let approval = PostReconcileApprovalHold(answer: .init(
            profileDirectory: initial, kid: kidID.rawValue, allowed: []
        ))
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(
            rig, householdRefresh: { source.snapshot }, approvalRefresh: { _ in await approval.next() }
        )
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName
        )
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: source.snapshot, directoryRefresh: { source.snapshot }
        )
        await coordinator.resolvePersistentSelection()
        #expect(rig.controls.unlockSettings(pin: "1234"))
        let first = rig.household.activeProfile
        let sourcePINAuthority = rig.controls.settingsAuthorityGeneration
        let router = Router()
        router.setSettingsAuthority(.init(
            runtimeAuthorityID: first.runtimeAuthorityID, mode: .kid, isPersistentKid: true,
            kidSettingsAuthorized: true
        ))
        router.openSettings(.kidPolicy)
        let operationPresentation = router.settingsPresentationGeneration
        let operation = AppModel.KidPolicyOperationAuthority(
            id: UUID(),
            source: .init(
                runtimeAuthorityID: first.runtimeAuthorityID, profile: kidID,
                householdGeneration: "generation-1"
            ),
            sourceProfileBoundary: 20,
            sourcePINAuthorityGeneration: sourcePINAuthority,
            sourcePresentationGeneration: operationPresentation
        )

        source.snapshot = changed
        approval.answer = .init(profileDirectory: changed, kid: kidID.rawValue, allowed: [])
        approval.isArmed = true
        let publication = KidPolicyPublication()
        let mutation = KidPolicyMutation()
        let started = mutation.start(
            writer: KidPolicyWriter(controls: rig.controls, engine: ImmediateKidPolicyWriter()),
            operation: operation,
            request: .init(profile: kidID, maximumAge: 8, unknownRatings: .block),
            isCurrent: {
                router.settingsPresentationGeneration == operationPresentation
                    && rig.household.activeProfile.runtimeAuthorityID == first.runtimeAuthorityID
            },
            readback: { outcome in
                await coordinator.syncPersistentState()
                let replacement = rig.household.activeProfile
                let current = AppModel.KidPolicyMutationAuthority(
                    runtimeAuthorityID: replacement.runtimeAuthorityID,
                    profile: kidID,
                    householdGeneration: "generation-1"
                )
                publication.accepted = operation.acceptsReadback(
                    from: current, profileBoundary: 21,
                    pinAuthorityGeneration: rig.controls.settingsAuthorityGeneration,
                    presentationGeneration: router.settingsPresentationGeneration,
                    outcome: outcome
                )
                return publication.accepted
            }
        )
        let task = try #require(started)

        await approval.arrival()
        let replacement = rig.household.activeProfile
        #expect(replacement !== first)
        #expect(sessions.currentSnapshot == changed,
                "the exact durable policy is installed before the held post-reconcile await")
        router.popSelectedPath() // the user's Menu/back while production sync remains suspended
        router.setSettingsAuthority(.init(
            runtimeAuthorityID: replacement.runtimeAuthorityID, mode: .kid, isPersistentKid: true,
            kidSettingsAuthorized: true
        ))
        approval.release()
        await task.value

        #expect(!publication.accepted)
        #expect(!mutation.saving)
        #expect(mutation.message == nil, "the retired presentation cannot publish stale success or failure UI")
        }
    }

    @Test func householdDevicesRemainAvailableAfterActivityMovesToProfileLog() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let devices = LibraryDevices(defaults: rig.defaults)
        rig.householdSync.devices = devices
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)

        #expect(await sessions.reconcile(.valid(try directory())) == .ready)
        #expect(rig.owner.librarySync == nil)
        #expect(sessions.selected?.librarySync?.devices == nil)
        #expect(sessions.householdDevices === devices)
        }
    }

    @Test func persistentProfileUsesOneInstallationIdentityAcrossEveryWriterAndPreservesLegacyAlias() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let current = "0011223344556677"
        let legacy = "550e8400-e29b-41d4-a716-446655440000"
        rig.defaults.set(current, forKey: LibraryDeviceIdentity.defaultsKey)
        let profileSuite = "\(rig.defaultsName).\(kidID.rawValue)"
        let profileDefaults = try #require(UserDefaults(suiteName: profileSuite))
        profileDefaults.set(legacy, forKey: LibraryDeviceIdentity.defaultsKey)
        rig.selection.savePersistent(kidID, mode: .kid)

        let sessions = try makeSessions(rig)
        #expect(await sessions.reconcile(.valid(try directory())) == .ready)
        let profile = try #require(sessions.selected)

        let movie = MediaItem(identifier: MediaIdentifier(42, .movie), title: "Movie", overview: "",
                              posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        await profile.library.react(movie, .love)
        #expect(profile.episodeProgress.markEpisode(series: MediaIdentifier(7, .tv), season: 1,
                                                    episode: 1, watched: true))
        let titleEvent = try #require(try await profile.library.store.trackerEvents().first)
        let episodeEvent = try #require(profile.episodeProgress.trackerJournal.values.first)
        #expect(titleEvent.at.d == current)
        #expect(episodeEvent.at.d == current)
        #expect(profile.librarySync?.deviceID == current)

        let provider: LibraryDeviceIdentityProvider = {
            LibraryDeviceIdentity.resolution(in: rig.defaults)
        }
        let devices = LibraryDevices(defaults: rig.defaults, deviceIdentity: provider)
        #expect(devices.ensureSelfID() == current)
        #expect(profileDefaults.object(forKey: LibraryDeviceIdentity.defaultsKey) == nil)
        #expect(LibraryDeviceIdentity.resolution(in: rig.defaults).aliases.contains(legacy))
        }
    }

    @Test func deviceRegistryCollapsesLegacyAliasAndPublishesItsTombstones() throws {
        let defaults = try #require(UserDefaults(suiteName: "device-alias-\(UUID())"))
        let current = "0011223344556677"
        let legacy = "550e8400-e29b-41d4-a716-446655440000"
        defaults.set(current, forKey: LibraryDeviceIdentity.defaultsKey)
        defaults.set([legacy], forKey: LibraryDeviceIdentity.aliasesKey)
        defaults.set(try JSONEncoder().encode([
            "\(legacy).name": ConfigValue.string("Living room"),
            "\(legacy).kind": ConfigValue.string("tv"),
        ]), forKey: LibraryDevices.entriesKey)

        let devices = LibraryDevices(defaults: defaults)
        let settings = devices.settings()

        #expect(devices.devices.map(\.id) == [current])
        #expect(settings["\(current).name"] == .string(LibraryDevices.defaultName))
        #expect(settings.keys.contains("\(legacy).name"))
        #expect(settings["\(legacy).name"]! == nil)
        #expect(settings.keys.contains("\(legacy).kind"))
        #expect(settings["\(legacy).kind"]! == nil)
    }

    @Test func typedSelectionReopensExactProfileAndReplacesRotatedKey() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)

        #expect(await sessions.reconcile(.valid(try directory(kidAge: "null"))) == .ready)
        let first = try #require(sessions.selected)
        #expect(rig.household.activeProfile === first)
        #expect(first.identity.rawValue == kidID.rawValue)
        #expect(first.mode == .kid)
        #expect(first.contentPolicy == ProfileContentPolicy(maximumAge: nil, unknownRatings: .block))
        #expect(first.capabilities == .persistentKid)
        #expect(first.librarySync != nil)
        #expect(rig.owner.librarySync == nil, "the household sync is retained outside the deactivated Owner session")

        #expect(await sessions.reconcile(.valid(try directory(kidKey: "MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM=",
                                                                         kidKeyVersion: 2))) == .ready)
        let replacement = try #require(sessions.selected)
        #expect(replacement !== first)
        #expect(!first.runtime.fence.isCurrent)
        #expect(replacement.runtime.fence.isCurrent)
        #expect(rig.household.activeProfile === replacement)
        }
    }

    @Test func deletionInvalidDirectoryAndMissingGenerationFailClosed() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)
        #expect(await sessions.reconcile(.valid(try directory())) == .ready)
        let active = try #require(sessions.selected)
        var purged: [ProfileIdentity] = []
        rig.household.observeProfilePurge { purged.append($0) }

        #expect(await sessions.reconcile(.valid(try directory(kidDeleted: true))) == .profileUnavailable)
        #expect(purged == [active.identity], "authenticated deletion must purge capability-bearing stream cache")
        #expect(sessions.selected == nil)
        #expect(!active.runtime.fence.isCurrent)
        #expect(await sessions.reconcile(.invalid) == .directoryUnavailable)
        #expect(await sessions.reconcile(.absent) == .directoryUnavailable)
        #expect(rig.household.activeProfile === active,
                "the shell may render its unlock gate, but must not silently activate legacy Owner")
        }
    }

    @Test func householdGenerationChangeReopensEvenAnIdenticalDirectory() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)
        let sameDirectory = try directory()

        #expect(await sessions.reconcile(.valid(sameDirectory), generation: "gen-1") == .ready)
        let first = try #require(sessions.selected)
        #expect(await sessions.reconcile(.valid(sameDirectory), generation: "gen-2") == .ready)
        let replacement = try #require(sessions.selected)

        #expect(replacement !== first)
        #expect(!first.runtime.fence.isCurrent)
        #expect(replacement.runtime.fence.isCurrent)

        #expect(await sessions.reconcile(.valid(sameDirectory), generation: nil) == .ready)
        let missingGeneration = try #require(sessions.selected)
        #expect(missingGeneration !== replacement)
        #expect(!replacement.runtime.fence.isCurrent)
        }
    }

    @Test func firstHouseholdWakeCancelsProfileHoldWithoutWaitingForItsTimeout() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let probe = ChangePollProbe()
        let sessions = try makeSessions(rig, changeWait: { sync, _ in
            await probe.wait(sync === rig.householdSync ? .household : .profile)
        })
        #expect(await sessions.reconcile(.valid(try directory())) == .ready)

        let waiting = Task { await sessions.waitForChanges(wait: 25) }
        while !(await probe.bothStarted()) { await Task.yield() }
        await probe.finish(.household, .changed)

        #expect(await waiting.value == .changed)
        #expect(await probe.wasCancelled(.profile))
        }
    }

    @Test func earlyHouseholdAnswerLeavesProfileHoldRunningUntilItsChange() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let probe = ChangePollProbe()
        let sessions = try makeSessions(rig, changeWait: { sync, _ in
            await probe.wait(sync === rig.householdSync ? .household : .profile)
        })
        #expect(await sessions.reconcile(.valid(try directory())) == .ready)

        let waiting = Task { await sessions.waitForChanges(wait: 25) }
        while !(await probe.bothStarted()) { await Task.yield() }
        await probe.finish(.household, .failed)
        #expect(await probe.isWaiting(.profile), "a failed household read does not cancel the profile's hold")
        #expect(!(await probe.wasCancelled(.profile)))
        await probe.finish(.profile, .changed)

        #expect(await waiting.value == .changed)
        }
    }

    @Test func invalidOrMissingMarkerClosesCachedOwnerAndASelectionReopensAnActiveOne() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let directory = try directory()
        rig.selection.savePersistent(ownerID, mode: .owner)
        let sessions = try makeSessions(rig)
        #expect(await sessions.reconcile(.valid(directory)) == .ready)
        let first = try #require(sessions.selected)

        rig.defaults.set("broken", forKey: "den.profiles.activeMode.v1")
        #expect(await sessions.reconcile(.valid(directory)) == .noPersistentSelection)
        #expect(!first.runtime.fence.isCurrent)
        rig.defaults.removeObject(forKey: "den.profiles.activeMode.v1")
        rig.defaults.removeObject(forKey: "den.profiles.activeProfileID.v1")
        #expect(await sessions.reconcile(.valid(directory)) == .noPersistentSelection)

        #expect(await sessions.select(ownerID, mode: .owner, from: .valid(directory)) == .ready)
        let reopened = try #require(sessions.selected)
        #expect(reopened !== first)
        #expect(reopened.runtime.fence.isCurrent)
        #expect(rig.household.activeProfile === reopened)
        }
    }

    @Test func explicitSelectionPullsRemoteActivityBeforeItReturns() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let edge = LogEdge()
        let directory = try directory()
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig, edge: edge, configureSession: { session in
            session.library.resolveDisplay = {
                MediaItem(identifier: $0, title: "Fight Club", overview: "", posterPath: "/fight-club.jpg",
                          backdropPath: nil, voteAverage: 8.4, releaseDate: nil, genreIDs: [])
            }
        })
        #expect(await sessions.reconcile(.valid(directory), generation: "gen-1") == .ready)

        let ownerKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: directory.owner.library.key))
        let document = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("title"),
            "title": .object(["type": .string("movie"), "id": .number(550)]),
            "status": .object(["value": .string("watchlist"),
                               "at": .array([.number(1_789_000_000_000), .number(0),
                                             .string("web0000000000001")])]),
        ])
        let remote = try LibraryWire.seal(.document(document), keys: ownerKeys, write: true)
        edge.setWireMinimum(ownerKeys.id, 4)
        edge.serve(ownerKeys.id, k: remote.k, v: remote.v)

        #expect(await sessions.select(ownerID, mode: .owner, from: .valid(directory), generation: "gen-1",
                                      allowPolicyRelaxation: true) == .ready)
        let record = await sessions.selected?.library.store.item(MediaIdentifier(550, .movie))
        #expect(record?.status.value == .watchlist)
        #expect(sessions.selected?.library.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        }
    }

    @Test func explicitSelectionHydratesAnAlreadyStoredBareWatchlistRow() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let ownerRoot = rig.root.appendingPathComponent(ownerID.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: ownerRoot, withIntermediateDirectories: true)
        let store = try SQLiteLibraryStore(path: ownerRoot.appendingPathComponent("library.sqlite").path)
        try await store.upsert(LibraryRecord(
            id: MediaIdentifier(550, .movie), status: .watchlist,
            addedAt: Date(timeIntervalSince1970: 1_789_000_000),
            at: Date(timeIntervalSince1970: 1_789_000_000)))

        let directory = try directory()
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig, configureSession: { session in
            session.library.resolveDisplay = {
                MediaItem(identifier: $0, title: "Fight Club", overview: "", posterPath: "/fight-club.jpg",
                          backdropPath: nil, voteAverage: 8.4, releaseDate: nil, genreIDs: [])
            }
        })
        #expect(await sessions.reconcile(.valid(directory), generation: "gen-1") == .ready)

        #expect(await sessions.select(ownerID, mode: .owner, from: .valid(directory), generation: "gen-1",
                                      allowPolicyRelaxation: true) == .ready)
        #expect(sessions.selected?.library.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        #expect(sessions.selected?.library.watchlist.first?.posterPath == "/fight-club.jpg")
        }
    }

    @Test func remoteKidPolicyOnlyTightensWithoutPINAndRelaxationNeedsApproval() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)
        #expect(await sessions.reconcile(.valid(try directory(kidAge: "12")), generation: "one") == .ready)

        let looser = try directory(kidAge: "16")
        #expect(await sessions.reconcile(.valid(looser), generation: "two") == .ready)
        #expect(sessions.selected?.contentPolicy?.maximumAge == 12)
        #expect(await sessions.select(kidID, mode: .kid, from: .valid(looser), generation: "two")
            == .policyApprovalRequired)
        #expect(await sessions.select(kidID, mode: .kid, from: .valid(looser), generation: "two",
                                      allowPolicyRelaxation: true) == .ready)
        #expect(sessions.selected?.contentPolicy?.maximumAge == 16)
        }
    }

    @Test func onlyAKidSessionReadsOwnerTitleApprovals() async throws {
        try await withRetiredSQLiteFixture(makeRig) { kidRig in
        kidRig.selection.savePersistent(kidID, mode: .kid)
        let kidSessions = try makeSessions(kidRig)
        #expect(await kidSessions.reconcile(.valid(try directory())) == .ready)
        #expect(kidSessions.selected?.titleApprovals != nil, "a Kid reads its own approval document")

        try await withRetiredSQLiteFixture(makeRig) { ownerRig in
        ownerRig.selection.savePersistent(ownerID, mode: .owner)
        let ownerSessions = try makeSessions(ownerRig)
        #expect(await ownerSessions.reconcile(.valid(try directory())) == .ready)
        #expect(ownerSessions.selected?.titleApprovals == nil, "there is no approval document for Owner")
        }
        }
    }

    @Test func failedApprovalRefreshKeepsAuthorityVisibleAndExplicitRetryRecovers() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let first = MediaIdentifier(701, .movie)
        let second = MediaIdentifier(702, .movie)
        let snapshot = ProfileDirectorySnapshot(state: .valid(try directory()), generation: "gen-1")
        rig.selection.savePersistent(kidID, mode: .kid)
        let source = ApprovalSource(.init(
            profileDirectory: snapshot, kid: kidID.rawValue, allowed: [first]
        ))
        let sessions = try makeSessions(
            rig, householdRefresh: { snapshot }, approvalRefresh: { _ in source.answer },
            configureSession: { $0.installPresentationResolver(PairedTitleMetadataResolver()) }
        )

        await sessions.sync()
        let selected = try #require(sessions.selected)
        #expect(selected.library.permitsPresentation(first))
        #expect(!sessions.presentationAuthorityRefreshFailed)

        source.answer = nil
        await sessions.sync()
        #expect(sessions.presentationAuthorityRefreshFailed,
                "the shell keeps a standing notice with a Retry action")
        #expect(selected.library.permitsPresentation(first),
                "a partial control pass retains the last coherent authority")

        source.answer = .init(profileDirectory: snapshot, kid: kidID.rawValue, allowed: [second])
        await sessions.sync()
        #expect(!sessions.presentationAuthorityRefreshFailed)
        #expect(!selected.library.permitsPresentation(first))
        #expect(selected.library.permitsPresentation(second), "the explicit retry installs fresh authority")
        }
    }

    @Test func failedApprovalNoticeStaysAccessibleAboveShellChromeAndOffersRetry() {
        #expect(ProfileApprovalRefreshNotice.isVisible(updateRequirement: .none, refreshFailed: true))
        #expect(ProfileApprovalRefreshNotice.isVisible(updateRequirement: .soft, refreshFailed: true))
        #expect(!ProfileApprovalRefreshNotice.isVisible(updateRequirement: .hard, refreshFailed: true),
                "the mandatory update surface owns the shell while it is active")
        #expect(!ProfileApprovalRefreshNotice.isVisible(updateRequirement: .none, refreshFailed: false))
        #expect(ProfileApprovalRefreshNotice.accessibilityID == "profile_approval_refresh_notice")
        #expect(ProfileApprovalRefreshNotice.bottomClearance == 310,
                "the retry must remain above the tab and standing bottom notices")

        var retries = 0
        let notice = ProfileApprovalRefreshNotice { retries += 1 }
        notice.retry()
        #expect(retries == 1)
    }

    @Test func roleOnlyMarkerNeverGuessesWhichKidToOpen() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.saveKid()
        let sessions = try makeSessions(rig)

        #expect(await sessions.reconcile(.valid(try directory())) == .noPersistentSelection)
        #expect(sessions.selected == nil)
        #expect(rig.household.activeProfile === rig.owner)
        #expect(!rig.owner.runtime.fence.isCurrent,
                "a committed topology quarantines legacy Owner even when the local id is unresolved")
        }
    }

    @Test func committedCoordinatorRestoresAndSwitchesOnlyExactValidatedIDs() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let directory = try directory()
        let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1")
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)
        let visitorRoot = rig.root.appendingPathComponent("visitor", isDirectory: true)
        let visitors = try VisitorProfileStorage(root: visitorRoot, defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: snapshot, directoryRefresh: { snapshot })

        #expect(coordinator.requiresOwnerUnlock)
        await coordinator.resolvePersistentSelection()
        #expect(coordinator.runtimeReady)
        #expect(rig.household.activeProfile.identity.rawValue == kidID.rawValue)
        #expect(coordinator.ownerActivityLibrary === sessions.ownerActivityLibrary)
        #expect(coordinator.ownerActivityLibrary !== rig.owner.library)
        #expect(coordinator.persistentChoices.map(\.id) == [ownerID, kidID])
        #expect(await coordinator.activateOwner() == .pinRequired)
        #expect(await coordinator.activateOwner(pin: "1234") == .activated)
        #expect(rig.household.activeProfile.identity.rawValue == ownerID.rawValue)
        #expect(rig.selection.load() == .init(mode: .owner, profileID: ownerID))

        let unknown = ProfileDirectory.ProfileID(rawValue: "99999999999999999999999999999999")
        #expect(await coordinator.activateKid(unknown) == .disabled)
        #expect(rig.household.activeProfile.identity.rawValue == ownerID.rawValue)
        #expect(rig.selection.load() == .init(mode: .owner, profileID: ownerID))
        #expect(await coordinator.activateKid(kidID) == .activated)
        #expect(rig.household.activeProfile.identity.rawValue == kidID.rawValue)
        }
    }

    @Test func kidToDifferentLooserKidNeedsPIN() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let directory = try directory(secondKidAge: "16")
        let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1")
        rig.selection.savePersistent(kidID, mode: .kid)
        let sessions = try makeSessions(rig)
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: snapshot, directoryRefresh: { snapshot })
        await coordinator.resolvePersistentSelection()

        #expect(await coordinator.activateKid(secondKidID) == .pinRequired)
        #expect(await coordinator.activateKid(secondKidID, pin: "9999") == .incorrectPIN)
        #expect(await coordinator.activateKid(secondKidID, pin: "1234") == .activated)
        #expect(rig.household.activeProfile.identity.rawValue == secondKidID.rawValue)
        #expect(rig.household.activeProfile.contentPolicy?.maximumAge == 16)
        }
    }

    @Test func visitorUsesFreshOwnerPolicyAndLocksOnDirectoryFailure() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let source = SnapshotSource(ProfileDirectorySnapshot(
            state: .valid(try directory()), generation: "gen-1"))
        rig.selection.savePersistent(kidID, mode: .kid)
        var opened: [ProfileDirectory.ProfileID] = []
        let sessions = try makeSessions(
            rig, householdRefresh: { source.snapshot }, onProfileOpen: { opened.append($0.id) })
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: source.snapshot, directoryRefresh: { source.snapshot })
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateVisitor(pin: "1234") == .activated)
        #expect(sessions.selected == nil, "Visitor must not keep polling the previously selected profile")
        #expect(await sessions.drainPlaybackReceipts() == .unavailable,
                "Visitor's intentional lack of a persistent activity log is not a recovery failure")
        let firstVisitor = rig.household.activeProfile
        #expect(firstVisitor.contentPolicy == ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow))
        opened.removeAll()

        source.snapshot = ProfileDirectorySnapshot(
            state: .valid(try directory(ownerUnknown: "block")), generation: "gen-2")
        await coordinator.syncPersistentState()
        let restrictedVisitor = rig.household.activeProfile
        #expect(opened.isEmpty, "a Visitor foreground wake must open/poll/write no activity profile")
        #expect(restrictedVisitor !== firstVisitor)
        #expect(restrictedVisitor.contentPolicy == ProfileContentPolicy(maximumAge: nil, unknownRatings: .block))
        #expect(!firstVisitor.runtime.fence.isCurrent)
        #expect(coordinator.runtimeReady)

        source.snapshot = ProfileDirectorySnapshot(state: .invalid, generation: "gen-3")
        await coordinator.syncPersistentState()
        #expect(opened.isEmpty)
        #expect(!restrictedVisitor.runtime.fence.isCurrent)
        #expect(!coordinator.runtimeReady)
        #expect(coordinator.requiresOwnerUnlock)
        }
    }

    @Test func persistentVisitorCleanupFailureNeverPersistsOrActivatesOwner() async throws {
        enum CleanupFailure: Error { case injected }

        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let directory = try directory()
        let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1")
        rig.selection.savePersistent(ownerID, mode: .owner)
        var opened: [ProfileDirectory.ProfileID] = []
        let sessions = try makeSessions(rig, onProfileOpen: { opened.append($0.id) })
        var events: [String] = []
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName,
            disposeFault: { _ in
                events.append("dispose")
                #expect(rig.household.activeProfile.mode == .visitor)
                #expect(!rig.household.activeProfile.runtime.isActive)
                throw CleanupFailure.injected
            })
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: snapshot, directoryRefresh: { snapshot })
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateVisitor(pin: "1234") == .activated)
        let visitor = rig.household.activeProfile
        let visitID = try #require(coordinator.visitorID)
        events.removeAll()
        opened.removeAll()

        let result = await coordinator.activateOwner(
            pin: "1234", beforeActivation: { events.append("teardown") })

        #expect(result == .storageFailed)
        #expect(events == ["teardown", "dispose"])
        #expect(opened.isEmpty, "failed cleanup must not recreate the released Owner candidate")
        #expect(rig.household.activeProfile === visitor)
        #expect(visitor.runtime.isActive)
        #expect(coordinator.visitorID == visitID)
        #expect(rig.selection.load() == .init(mode: .visitor, visitorID: visitID))
        #expect(sessions.selected == nil)
        #expect(!coordinator.requiresOwnerUnlock, "a live restored Visitor must keep the ordinary switcher visible")
        #expect(coordinator.runtimeReady, "cleanup failure must not replace the switcher with launch recovery")
        }
    }

    @Test func persistentVisitorCleanupFailureNeverOpensTargetKid() async throws {
        enum CleanupFailure: Error { case injected }

        try await withRetiredSQLiteFixture(makeRig) { rig in
        let directory = try directory(secondKidAge: "8")
        let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1")
        rig.selection.savePersistent(kidID, mode: .kid)
        var opened: [ProfileDirectory.ProfileID] = []
        let sessions = try makeSessions(rig, onProfileOpen: { opened.append($0.id) })
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName,
            disposeFault: { _ in throw CleanupFailure.injected })
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: snapshot, directoryRefresh: { snapshot })
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateVisitor() == .activated)
        let visitor = rig.household.activeProfile
        let visitID = try #require(coordinator.visitorID)
        let marker = visitors.path(for: visitID).appendingPathComponent("activity.marker")
        try Data("visitor activity".utf8).write(to: marker)
        opened.removeAll()

        let result = await coordinator.activateKid(secondKidID)

        #expect(result == .storageFailed)
        #expect(opened.isEmpty, "cleanup failure must precede every target storage/sync construction")
        #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent(
            secondKidID.rawValue, isDirectory: true
        ).path), "the target activity namespace must not be opened")
        #expect(sessions.selected == nil, "no target poll or write can exist without a selected/opened session")
        #expect(rig.household.activeProfile === visitor)
        #expect(visitor.runtime.isActive)
        #expect(coordinator.visitorID == visitID)
        #expect(rig.selection.load() == .init(mode: .visitor, visitorID: visitID))
        #expect(FileManager.default.fileExists(atPath: marker.path), "Visitor activity remains recoverable")
        }
    }

    @Test func ownerOpenFailureAfterVisitorRetirementLocksRecovery() async throws {
        try await assertTargetOpenFailureAfterVisitorRetirement(.owner)
    }

    @Test func kidOpenFailureAfterVisitorRetirementLocksRecovery() async throws {
        try await assertTargetOpenFailureAfterVisitorRetirement(.kid)
    }

    @Test func committedDirectoryWithNoExactMarkerNeverFallsBackToLegacyOwner() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let directory = try directory()
        let sessions = try makeSessions(rig)
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1"),
            directoryRefresh: { ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1") })

        await coordinator.resolvePersistentSelection()
        #expect(coordinator.requiresOwnerUnlock)
        #expect(!coordinator.runtimeReady)
        #expect(sessions.resolution == .noPersistentSelection)
        #expect(!rig.owner.runtime.fence.isCurrent)
        #expect(await coordinator.activateOwner() == .activated)
        #expect(rig.household.activeProfile.identity.rawValue == ownerID.rawValue)
        }
    }

    @Test func switchRefreshRejectsAProfileDeletedAfterLaunch() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        let initial = try directory()
        let refreshed = try directory(kidDeleted: true)
        let sessions = try makeSessions(rig)
        rig.selection.savePersistent(ownerID, mode: .owner)
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: ProfileDirectorySnapshot(state: .valid(initial), generation: "gen-1"),
            directoryRefresh: { ProfileDirectorySnapshot(state: .valid(refreshed), generation: "gen-2") })

        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateKid(kidID) == .disabled)
        #expect(rig.household.activeProfile.identity.rawValue == ownerID.rawValue)
        #expect(rig.household.activeProfile.mode == .owner)
        #expect(rig.selection.load() == .init(mode: .owner, profileID: ownerID))
        #expect(!coordinator.persistentChoices.contains { $0.id == kidID })
        }
    }

    @Test func foregroundHouseholdRefreshReplacesPolicyAndFencesDeletedProfile() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        rig.selection.savePersistent(kidID, mode: .kid)
        let source = SnapshotSource(ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "12")), generation: "gen-1")
        )
        let sessions = try makeSessions(rig, householdRefresh: { source.snapshot })

        await sessions.sync()
        let first = try #require(sessions.selected)
        #expect(first.contentPolicy?.maximumAge == 12)
        #expect(sessions.ownerActivityLibrary !== rig.owner.library)

        source.snapshot = ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "7")), generation: "gen-2")
        await sessions.sync()
        let restricted = try #require(sessions.selected)
        #expect(restricted !== first)
        #expect(restricted.contentPolicy?.maximumAge == 7)
        #expect(!first.runtime.fence.isCurrent)

        source.snapshot = ProfileDirectorySnapshot(
            state: .valid(try directory(kidAge: "7", kidDeleted: true)), generation: "gen-3")
        await sessions.sync()
        #expect(sessions.resolution == .profileUnavailable)
        #expect(sessions.selected == nil)
        #expect(!restricted.runtime.fence.isCurrent)
        }
    }

    /// The foreground polls are cancelled whenever the scene goes inactive. The household log does not open in a
    /// cancelled task and answers `.absent`, which a reconcile reads as a deleted directory: the Owner's shell was
    /// swapped for the PIN screen, taking the player with it, every time the TV was left mid-poll.
    @Test func cancelledForegroundSyncLeavesTheOwnerOpen() async throws {
        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        rig.selection.savePersistent(ownerID, mode: .owner)
        let valid = ProfileDirectorySnapshot(state: .valid(try directory()), generation: "gen-1")
        let read = CancellingRead(valid)
        let sessions = try makeSessions(rig, householdRefresh: { read.next() })
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: valid)
        await coordinator.resolvePersistentSelection()
        #expect(coordinator.runtimeReady)
        let owner = try #require(sessions.selected)

        read.cancelsCaller = true
        await Task { await coordinator.syncPersistentState() }.value

        #expect(coordinator.runtimeReady, "a cancelled poll must not put the Owner behind the PIN")
        #expect(sessions.resolution == .ready)
        #expect(sessions.selected === owner)
        #expect(owner.runtime.fence.isCurrent, "the open Owner session, and its player, survive the scene change")

        // A completed read that really finds no directory still locks, as before.
        read.cancelsCaller = false
        read.snapshot = ProfileDirectorySnapshot(state: .absent, generation: nil)
        await coordinator.syncPersistentState()
        #expect(!coordinator.runtimeReady)
        }
    }

    @Test func profileLogUsesFixedDirectoryKeyAndCannotMutateHouseholdKey() async throws {
        let defaultsName = "profile-fixed-key-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "profile-log") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }, operation: { fixture in
        let defaults = UserDefaults(suiteName: defaultsName)!
        let secure = InMemorySecureStore()
        #expect(secure.set(Data(repeating: 0x11, count: 32).base64EncodedString(), for: .libraryKey))
        let fixed = Data(repeating: 0x22, count: 32)
        let statePath = fixture.root.appendingPathComponent("state.sqlite").path
        let sync = LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()),
                                  http: LogEdge(), statePath: statePath,
                                  secure: secure, defaults: defaults,
                                  fixedLibraryKey: fixed, persistenceNamespace: kidID.rawValue)
        fixture.observe(sync)
        fixture.beforeReleasingOwners = {
            await sync.retireTestFixtureWork()
        }

        #expect(await sync.resolveLibraryKey() == fixed.base64EncodedString())
        #expect(await sync.openLog() != nil)
        #expect(defaults.string(forKey: "den.libraryLog.libraryID") == nil)
        #expect(defaults.string(forKey: "den.libraryLog.libraryID.profile.\(kidID.rawValue)") != nil)
        #expect(!(await sync.rekey()))
        #expect(!(await sync.join(libraryKey: Data(repeating: 0x44, count: 32))))
        #expect(!(await sync.adoptHeld()))
        #expect(!sync.heldMove)
        #expect(secure.string(for: .libraryKey) == Data(repeating: 0x11, count: 32).base64EncodedString())
        #expect(await sync.recoveryKeeper() == nil)
        })
    }

    private func makeSessions(
        _ rig: Rig, householdRefresh: ProfileLibrarySessions.HouseholdRefresh? = nil,
        changeWait: ProfileLibrarySessions.ChangeWait? = nil,
        approvalRefresh: ProfileLibrarySessions.ApprovalRefresh? = nil,
        edge: LogEdge = LogEdge(),
        onProfileOpen: @escaping @MainActor (ProfileDirectory.Entry) -> Void = { _ in },
        openFault: PersistentProfileStorage.OpenFault? = nil,
        configureSession: @escaping ProfileLibrarySessions.SessionConfiguration = { _ in }
    ) throws -> ProfileLibrarySessions {
        let defaults = rig.defaults
        let fixtureOwners = rig.fixtureOwners
        let deviceIdentity: LibraryDeviceIdentityProvider = {
            LibraryDeviceIdentity.resolution(in: defaults)
        }
        let storage = try PersistentProfileStorage(root: rig.root, defaultsPrefix: rig.defaultsName,
                                                   syncDefaults: rig.defaults,
                                                   deviceIdentity: deviceIdentity,
                                                   syncFactory: { entry, library, episodes, statePath, _, syncDefaults, _ in
            onProfileOpen(entry)
            return LibraryLogSync(library: library, episodes: episodes, http: edge, statePath: statePath,
                                  defaults: syncDefaults, deviceIdentity: deviceIdentity,
                                  fixedLibraryKey: entry.library.key,
                                  persistenceNamespace: entry.id.rawValue)
        }, openFault: openFault)
        let sessions = ProfileLibrarySessions(
            household: rig.household, householdSync: rig.householdSync,
            legacyOwner: rig.owner, selection: rig.selection,
            storage: storage, ownerPolicy: rig.controls,
            householdRefresh: householdRefresh, changeWait: changeWait,
            approvalRefresh: approvalRefresh,
            configureSession: { session in
                fixtureOwners.observe(session) { [session] in
                    await session.retireTestFixtureWork()
                }
                configureSession(session)
            })
        fixtureOwners.observe(sessions) { [sessions] in
            await sessions.retireTestFixtureWork()
        }
        return sessions
    }

    private func assertTargetOpenFailureAfterVisitorRetirement(_ target: ProfileMode) async throws {
        enum OpenFailure: Error { case injected }

        try await withRetiredSQLiteFixture(makeRig) { rig in
        #expect(rig.controls.setPIN("1234"))
        let directory = try directory(secondKidAge: "8")
        let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "gen-1")
        rig.selection.savePersistent(ownerID, mode: .owner)
        let targetID = target == .owner ? ownerID : secondKidID
        let selection = rig.selection
        let sessions = try makeSessions(rig, openFault: { entry in
            if selection.load()?.mode == .visitor, entry.id == targetID { throw OpenFailure.injected }
        })
        let visitors = try VisitorProfileStorage(
            root: rig.root.appendingPathComponent("visitor", isDirectory: true),
            defaultsPrefix: rig.defaultsName)
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: visitors, persistentSessions: sessions,
            directorySnapshot: snapshot, directoryRefresh: { snapshot })
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateVisitor() == .activated)
        let visitor = rig.household.activeProfile
        let visitID = try #require(coordinator.visitorID)

        let result: ProfileCoordinator.Transition
        if target == .owner {
            result = await coordinator.activateOwner(pin: "1234")
        } else {
            result = await coordinator.activateKid(secondKidID)
        }

        #expect(result == .storageFailed)
        #expect(!visitor.runtime.isActive)
        #expect(!FileManager.default.fileExists(atPath: visitors.path(for: visitID).path))
        #expect(coordinator.visitorID == nil)
        #expect(rig.household.activeProfile === rig.owner)
        #expect(!rig.owner.runtime.isActive)
        #expect(rig.selection.load() == .init(mode: .owner))
        #expect(coordinator.requiresOwnerUnlock)
        #expect(!coordinator.runtimeReady)
        #expect(sessions.selected == nil)
        }
    }

    private func makeRig() throws -> Rig {
        let defaultsName = "profile-library-sessions-\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defaults.removePersistentDomain(forName: defaultsName)
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        let trackers = WatchSync([])
        let owner = ProfileSession(
            identity: .existingOwner,
            store: ExistingProfileStore(library: LibraryModel(store: InMemoryLibraryStore()),
                                        episodeProgress: EpisodeProgressStore(defaults: defaults),
                                        watchSync: trackers,
                                        pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults), ownerPolicy: controls)
        let householdSync = LibraryLogSync(library: owner.library, http: LogEdge(), statePath: nil,
                                           secure: InMemorySecureStore(), defaults: defaults)
        owner.librarySync = householdSync
        let household = HouseholdModel(activeProfile: owner)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(defaultsName, isDirectory: true)
        return Rig(defaultsName: defaultsName, defaults: defaults, controls: controls, owner: owner,
                   household: household, householdSync: householdSync,
                   selection: ProfileSelectionStore(defaults: defaults), root: root,
                   fixtureOwners: SQLiteFixtureOwners(),
                   cleanup: {
                       defer { defaults.removePersistentDomain(forName: defaultsName) }
                       try removeSQLiteFixtureRoot(root)
                   })
    }

    private func directory(kidKey: String = "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=",
                           kidKeyVersion: Int = 1, kidAge: String = "12",
                           kidDeleted: Bool = false, ownerAge: String = "null", ownerUnknown: String = "allow",
                           secondKidAge: String? = nil) throws -> ProfileDirectory {
        let ownerKey = "ERERERERERERERERERERERERERERERERERERERERERE="
        let second = secondKidAge.map {
            ",\"\(secondKidID.rawValue)\":" + entry(.init(
                id: secondKidID.rawValue, role: "kid", name: "Kid 2",
                key: "REREREREREREREREREREREREREREREREREREREREREQ=", version: 1,
                age: $0, unknown: "block", deleted: false, clock: 20))
        } ?? ""
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID.rawValue)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID.rawValue)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{
          "\(ownerID.rawValue)":\(entry(.init(id: ownerID.rawValue, role: "owner", name: "Owner", key: ownerKey,
                                                   version: 1, age: ownerAge, unknown: ownerUnknown,
                                                   deleted: false, clock: 1))),
          "\(kidID.rawValue)":\(entry(.init(id: kidID.rawValue, role: "kid", name: "Kid", key: kidKey,
                                                 version: kidKeyVersion, age: kidAge, unknown: "block",
                                                 deleted: kidDeleted, clock: 10)))\(second)}}
        """
        return try ProfileDirectory.read(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    private struct EntryFixture {
        let id: String
        let role: String
        let name: String
        let key: String
        let version: Int
        let age: String
        let unknown: String
        let deleted: Bool
        let clock: Int
    }

    private func entry(_ value: EntryFixture) -> String {
        """
        {"id":"\(value.id)","role":"\(value.role)",
         "display":{"value":{"name":"\(value.name)"},"at":[\(value.clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":\(value.version),"key":"\(value.key)"},
                    "at":[\(value.clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(value.age),"unknownRatings":"\(value.unknown)"},
                   "at":[\(value.clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":\(value.deleted),"at":[\(value.clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    private struct Rig: SQLiteBackedTestFixture {
        let defaultsName: String
        let defaults: UserDefaults
        let controls: ParentalControls
        let owner: ProfileSession
        let household: HouseholdModel
        let householdSync: LibraryLogSync
        let selection: ProfileSelectionStore
        let root: URL
        let fixtureOwners: SQLiteFixtureOwners
        let cleanup: () throws -> Void

        var sqliteFixtureOwners: [AnyObject] {
            [owner, household, household.activeProfile, householdSync] + fixtureOwners.observed
        }

        var retireSQLiteFixture: () async -> Void {
            { [owner, household, householdSync, fixtureOwners] in
                let active = household.activeProfile
                await active.retireTestFixtureWork()
                if active !== owner { await owner.retireTestFixtureWork() }
                await householdSync.retireTestFixtureWork()
                await fixtureOwners.retire()
            }
        }

        var removeSQLiteFixture: () throws -> Void { cleanup }
    }

    private final class SnapshotSource {
        var snapshot: ProfileDirectorySnapshot

        init(_ snapshot: ProfileDirectorySnapshot) {
            self.snapshot = snapshot
        }
    }

    @MainActor
    private final class ApprovalSource {
        var answer: AuthenticatedKidTitleApprovals?
        init(_ answer: AuthenticatedKidTitleApprovals?) { self.answer = answer }
    }

    /// A household read whose caller is cancelled while it runs, answering what `LibraryLogSync` answers then.
    @MainActor
    private final class CancellingRead {
        var snapshot: ProfileDirectorySnapshot
        var cancelsCaller = false

        init(_ snapshot: ProfileDirectorySnapshot) {
            self.snapshot = snapshot
        }

        func next() -> ProfileDirectorySnapshot {
            guard cancelsCaller else { return snapshot }
            withUnsafeCurrentTask { $0?.cancel() }
            return ProfileDirectorySnapshot(state: .absent, generation: nil)
        }
    }
}

private actor ChangePollProbe {
    enum Lane: Hashable, Sendable { case household, profile }

    private var continuations: [Lane: CheckedContinuation<HeldPoll.Outcome, Never>] = [:]
    private var cancelled: Set<Lane> = []

    func wait(_ lane: Lane) async -> HeldPoll.Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || cancelled.contains(lane) {
                    continuation.resume(returning: .cancelled)
                } else {
                    continuations[lane] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(lane) }
        }
    }

    func bothStarted() -> Bool { continuations.count == 2 }

    func isWaiting(_ lane: Lane) -> Bool { continuations[lane] != nil }

    func finish(_ lane: Lane, _ outcome: HeldPoll.Outcome) {
        continuations.removeValue(forKey: lane)?.resume(returning: outcome)
    }

    func wasCancelled(_ lane: Lane) -> Bool { cancelled.contains(lane) }

    private func cancel(_ lane: Lane) {
        cancelled.insert(lane)
        continuations.removeValue(forKey: lane)?.resume(returning: .cancelled)
    }
}
