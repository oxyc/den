import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
struct ProfileSessionTests {
    @Test func activatingAnotherProfileCancelsRetainedWorkAndFencesLateApply() async {
        let owner = makeSession(identity: .existingOwner)
        let visitor = makeSession(identity: ProfileIdentity(rawValue: "visitor-test"))
        let household = HouseholdModel(activeProfile: owner)
        let gate = UncancellableProfileGate()
        var applied = false

        let stale = owner.runtime.replaceTask(named: "race") { fence in
            await gate.wait()
            fence.commit { applied = true }
        }
        await gate.started()

        household.activate(visitor)
        #expect(stale.isCancelled)
        #expect(household.activeProfile === visitor)

        gate.open()
        await stale.value
        #expect(!applied)
    }

    @Test func reactivatingSessionUsesANewRuntimeGeneration() async {
        let owner = makeSession(identity: .existingOwner)
        let visitor = makeSession(identity: ProfileIdentity(rawValue: "visitor-test"))
        let household = HouseholdModel(activeProfile: owner)
        let oldFence = owner.runtime.fence
        let oldAuthority = owner.runtimeAuthorityID

        household.activate(visitor)
        household.activate(owner)

        #expect(!oldFence.isCurrent)
        #expect(owner.runtime.fence.isCurrent)
        #expect(owner.runtimeAuthorityID != oldAuthority)
    }

    @Test func profileReplacementRefusesAssistantMutationAtSQLiteCommitBoundary() async throws {
        let defaultsName = "profile-session-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "profile-commit") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }, operation: { fixture in
        let root = fixture.root
        let database = root.appendingPathComponent("library.sqlite").path
        let gate = ProfileCommitBoundaryGate()
        let store = ProfileCommitBoundaryStore(backing: try SQLiteLibraryStore(path: database), gate: gate)
        fixture.observe(store)
        let library = LibraryModel(store: store)
        let item = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
        library.resolveDisplay = { _ in item }
        let defaults = UserDefaults(suiteName: defaultsName)!
        let trackers = WatchSync([])
        let owner = ProfileSession(identity: .existingOwner, store: ExistingProfileStore(
            library: library, episodeProgress: EpisodeProgressStore(defaults: defaults), watchSync: trackers,
            pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
        ), preferences: UserPreferences(defaults: defaults))
        let replacement = makeSession(identity: ProfileIdentity(rawValue: "replacement"))
        let household = HouseholdModel(activeProfile: owner)
        fixture.observe(owner)
        fixture.observe(replacement)
        fixture.observe(household)
        fixture.beforeReleasingOwners = {
            await household.activeProfile.retireTestFixtureWork()
            await owner.retireTestFixtureWork()
            await replacement.retireTestFixtureWork()
        }
        let authority = owner.runtime.fence
        let path = AssistantTapPath(library: library, episodes: owner.episodeProgress,
                                    isCurrent: { authority.isCurrent })

        let mutation = Task {
            await path.perform(.watchlistAdd(WireTitle(type: .movie, id: 550)), at: Date())
        }
        await gate.waitUntilEntered()
        household.activate(replacement)
        await gate.release()

        #expect(await mutation.value == nil)
        let reopened = try SQLiteLibraryStore(path: database)
        fixture.observe(reopened)
        #expect(await reopened.item(item.id) == nil,
                "the replaced profile's token is refused at the production SQLite commit boundary")
        #expect(try await reopened.trackerEvents().isEmpty)
        })
    }

    @Test func reopenedSameProfileHasADistinctRuntimeTaskIdentity() {
        let first = makeSession(identity: .existingOwner)
        let reopened = makeSession(identity: .existingOwner)

        #expect(first.identity == reopened.identity)
        #expect(first.runtimeInstanceID != reopened.runtimeInstanceID)
    }

    @Test func existingStoreProjectsTheSameInstances() {
        let defaults = UserDefaults(suiteName: "profile-session-\(UUID())")!
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: defaults)
        let trackers = WatchSync([])
        let outbox = PushOutbox(sync: trackers, requireJournal: true)

        let session = ProfileSession(identity: .existingOwner, store: ExistingProfileStore(
            library: library, episodeProgress: episodes,
            watchSync: trackers, pushOutbox: outbox), preferences: UserPreferences(defaults: defaults))

        #expect(session.library === library)
        #expect(session.episodeProgress === episodes)
        #expect(session.watchSync.isEmpty)
        #expect(session.pushOutbox === outbox)
    }

    @Test func libraryWritesStillUseTheExistingProjection() async {
        let defaults = UserDefaults(suiteName: "profile-session-\(UUID())")!
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: defaults)
        let trackers = WatchSync([])
        let session = ProfileSession(identity: .existingOwner, store: ExistingProfileStore(
            library: library, episodeProgress: episodes, watchSync: trackers,
            pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults))
        let id = MediaIdentifier(42, .movie)

        await session.library.addToWatchlist(MediaItem(
            identifier: id, title: "Owner title", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil))

        #expect(library.record(id)?.status.value == .watchlist)
    }

    @Test func existingOwnerKeepsLegacyPersistenceKeys() {
        #expect(ProfileIdentity.existingOwner.defaultsKey("den.lastTrackerSync.simkl")
                == "den.lastTrackerSync.simkl")
        #expect(ProfileIdentity(rawValue: "kid-a").defaultsKey("den.lastTrackerSync.simkl")
                == "den.lastTrackerSync.simkl.profile.kid-a")
    }

    @Test func householdSelectsOneUniformSessionWithoutSharingRetainedState() {
        let first = makeSession(identity: .existingOwner)
        let second = makeSession(identity: ProfileIdentity(rawValue: "kid-a"))
        let household = HouseholdModel(activeProfile: first)
        first.featuredSlide["home"] = 3

        household.activate(second)

        #expect(household.activeProfile === second)
        #expect(household.activeProfile.featuredSlide["home"] == nil)
        #expect(first.featuredSlide["home"] == 3)
    }

    @Test func streamContextFollowsProfileActivationAndReadsTheLivePreference() {
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-a"))
        owner.preferences.setPreferredAudioLanguage("en")
        kid.preferences.setPreferredAudioLanguage("fi")
        let household = HouseholdModel(activeProfile: owner)
        let context = ActiveStreamProfile(identity: .existingOwner, preferences: owner.preferences)
        household.observeProfileActivation { context.activate($0) }
        let ownerGeneration = context.authority.generation
        let firstAddon = URL(string: "https://token-a@example.test/manifest.json")!
        let secondAddon = URL(string: "https://token-b@example.test/manifest.json")!

        #expect(context.scope == StreamResolutionScope(profileID: "owner", preferredAudioLanguage: "en"))
        let ownerAuthority = context.availabilityAuthority(addons: [firstAddon])
        #expect(context.availabilityAuthority(addons: [firstAddon]) == ownerAuthority)
        household.activate(kid)
        #expect(context.scope == StreamResolutionScope(profileID: "kid-a", preferredAudioLanguage: "fi"))
        #expect(context.authority.generation == ownerGeneration + 1,
                "session replacement must move in-flight stream authority even when an id later returns")
        #expect(context.availabilityAuthority(addons: [firstAddon]) != ownerAuthority)
        #expect(context.availabilityAuthority(addons: [secondAddon])
                != context.availabilityAuthority(addons: [firstAddon]))

        household.activate(owner)
        let reactivatedOwnerGeneration = context.authority.generation
        owner.preferences.setPreferredAudioLanguage("sv")
        #expect(context.scope.preferredAudioLanguage == "sv",
                "the resolver context must not retain the language present at profile activation")
        #expect(context.authority.generation == reactivatedOwnerGeneration + 1,
                "A → B → A keeps one observer, so one audio edit performs one retirement")
    }

    @Test func pinSettingsUnlockAndTrailerHandoffDoNotCrossAProfileSwitch() {
        let secure = InMemorySecureStore()
        let controls = ParentalControls(secure: secure, defaults: UserDefaults(suiteName: "profile-session-\(UUID())")!)
        #expect(controls.setPIN("1234"))
        let handoff = TrailerHandoff()
        let id = MediaIdentifier(550, .movie)
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-a"),
                              contentPolicy: ProfileContentPolicy(maximumAge: 7, unknownRatings: .block))
        let household = HouseholdModel(activeProfile: owner)
        AppModel.resetSessionStateOnProfileChange(household: household, parentalControls: controls,
                                                  trailerHandoff: handoff)
        handoff.offer(id: id, url: URL(string: "https://trailer.example/a.mp4")!, at: 12)

        household.activate(kid)

        #expect(handoff.take(id) == nil, "the Owner billboard's trailer must not resume in the Kid session")

        #expect(controls.unlockSettings(pin: "1234"))
        household.activate(owner)
        #expect(!controls.settingsUnlocked, "Kid Settings opened with the PIN close with the Kid session")
    }

    @Test func fencedRecoveryAlsoEndsTheSessionsUnlocks() {
        let controls = ParentalControls(secure: InMemorySecureStore(),
                                        defaults: UserDefaults(suiteName: "profile-session-\(UUID())")!)
        let owner = makeSession(identity: .existingOwner)
        let household = HouseholdModel(activeProfile: makeSession(identity: ProfileIdentity(rawValue: "kid-a")))
        AppModel.resetSessionStateOnProfileChange(household: household, parentalControls: controls,
                                                  trailerHandoff: TrailerHandoff())
        #expect(controls.setPIN("1234"))
        #expect(controls.unlockSettings(pin: "1234"))

        household.quarantineForProfileRecovery(owner)

        #expect(!controls.settingsUnlocked)
    }

    @Test func playbackProgressTargetsTheAdmittingProfileAndNeverItsReplacement() {
        let owner = makeSession(identity: .existingOwner)
        let kid = makeSession(identity: ProfileIdentity(rawValue: "kid-a"))
        let household = HouseholdModel(activeProfile: owner)
        let ownerTarget = PlaybackProgressTarget(household.activeProfile)
        #expect(ownerTarget.episodes === owner.episodeProgress)
        #expect(ownerTarget.library === owner.library)

        household.activate(kid)

        #expect(ownerTarget.episodes == nil, "an Owner play that outlives the switch writes nothing to the Kid")
        #expect(ownerTarget.library == nil)
        #expect(PlaybackProgressTarget(household.activeProfile).episodes === kid.episodeProgress)
    }

    // Internal, not private: `ProfileCoordinatorTests.swift` extends this suite and shares these fixtures.
    func makeSession(identity: ProfileIdentity, policy: ParentalControls? = nil,
                     contentPolicy: ProfileContentPolicy? = nil) -> ProfileSession {
        let defaults = UserDefaults(suiteName: "profile-session-\(UUID())")!
        let trackers = WatchSync([])
        return ProfileSession(identity: identity, store: ExistingProfileStore(
            library: LibraryModel(store: InMemoryLibraryStore()),
            episodeProgress: EpisodeProgressStore(defaults: defaults),
            watchSync: trackers,
            pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults), contentPolicy: contentPolicy, ownerPolicy: policy)
    }

    func coordinatorRig(pin: String?, contentPolicy: ProfileContentPolicy? = nil) throws -> CoordinatorRig {
        let name = "profile-coordinator-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let secure = InMemorySecureStore()
        let controls = ParentalControls(secure: secure, defaults: defaults)
        if let pin { #expect(controls.setPIN(pin)) }
        let owner = makeSession(identity: .existingOwner, policy: controls, contentPolicy: contentPolicy)
        let household = HouseholdModel(activeProfile: owner)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let visitors = try VisitorProfileStorage(root: root, defaultsPrefix: name)
        return CoordinatorRig(defaults: defaults, secure: secure, controls: controls, owner: owner, household: household,
                              selection: ProfileSelectionStore(defaults: defaults), visitors: visitors,
                              cleanup: {
                                  defer { defaults.removePersistentDomain(forName: name) }
                                  try removeSQLiteFixtureRoot(root)
                              })
    }

    struct CoordinatorRig: SQLiteBackedTestFixture {
        let defaults: UserDefaults
        let secure: InMemorySecureStore
        let controls: ParentalControls
        let owner: ProfileSession
        let household: HouseholdModel
        let selection: ProfileSelectionStore
        let visitors: VisitorProfileStorage
        let cleanup: () throws -> Void

        var sqliteFixtureOwners: [AnyObject] { [owner, household, household.activeProfile] }

        var retireSQLiteFixture: () async -> Void {
            { [owner, household] in
                let active = household.activeProfile
                await active.retireTestFixtureWork()
                if active !== owner { await owner.retireTestFixtureWork() }
            }
        }

        var removeSQLiteFixture: () throws -> Void { cleanup }
    }
}

@MainActor
private final class UncancellableProfileGate {
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false

    func wait() async {
        didStart = true
        startContinuation?.resume()
        startContinuation = nil
        await withCheckedContinuation { waitContinuation = $0 }
    }

    func started() async {
        guard !didStart else { return }
        await withCheckedContinuation { startContinuation = $0 }
    }

    func open() {
        waitContinuation?.resume()
        waitContinuation = nil
    }
}

private actor ProfileCommitBoundaryGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

/// Holds immediately before the production store consumes its runtime token. Profile replacement must invalidate
/// that token before SQLite begins its transaction; recovery can then retry under the replacement authority.
private actor ProfileCommitBoundaryStore: RuntimeFencedLibraryStore {
    private let backing: SQLiteLibraryStore
    private let gate: ProfileCommitBoundaryGate

    init(backing: SQLiteLibraryStore, gate: ProfileCommitBoundaryGate) {
        self.backing = backing
        self.gate = gate
    }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await backing.upsert(item, fence: fence, token: token)
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try await backing.commit(item, events: events)
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        await gate.hold()
        return try await backing.commit(item, events: events, fence: fence, token: token)
    }
    func allActive() async -> [LibraryRecord] { await backing.allActive() }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
    func revision() async -> Int? { await backing.revision() }
    func durableRevision() async -> Int? { await backing.durableRevision() }
    func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
}
