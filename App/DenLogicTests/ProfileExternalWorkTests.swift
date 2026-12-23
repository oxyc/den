import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
struct ProfileExternalWorkTests {
    @Test func externalWriterCapabilitiesStayExplicitForEveryProfileKind() {
        #expect(ProfileCapabilities.owner.writesTrackers)
        #expect(ProfileCapabilities.owner.acceptsAssistantWrites)
        #expect(ProfileCapabilities.owner.managesDownloads)

        #expect(!ProfileCapabilities.visitor.writesTrackers)
        #expect(!ProfileCapabilities.visitor.acceptsAssistantWrites)
        #expect(!ProfileCapabilities.visitor.managesDownloads)
        #expect(!ProfileCapabilities.previewKid.writesTrackers)
        #expect(!ProfileCapabilities.previewKid.acceptsAssistantWrites)
        #expect(!ProfileCapabilities.previewKid.managesDownloads)
        #expect(!ProfileCapabilities.persistentKid.writesTrackers)
        #expect(!ProfileCapabilities.persistentKid.acceptsAssistantWrites)
        #expect(!ProfileCapabilities.persistentKid.managesDownloads)

        #expect(!ProfileCapabilities.persistentOwner.writesTrackers,
                "persistent Owner stays tracker-off until its profile-scoped transport is wired")
        #expect(ProfileCapabilities.persistentOwner.acceptsAssistantWrites)
        #expect(ProfileCapabilities.persistentOwner.managesDownloads)
    }

    @Test func noProfileCompanionActivityKeepsTargetingOwnerWhileRestricted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-external-work-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "profile-external-work-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let owner = session(.existingOwner, mode: .owner, capabilities: .owner, defaults: defaults)
        let kid = session(ProfileIdentity(rawValue: "kid"), mode: .kid,
                          capabilities: .persistentKid, defaults: defaults)
        let household = HouseholdModel(activeProfile: owner)
        let coordinator = ProfileCoordinator(
            enabled: true, household: household, owner: owner,
            controls: ParentalControls(secure: InMemorySecureStore(), defaults: defaults),
            selection: ProfileSelectionStore(defaults: defaults),
            visitors: try VisitorProfileStorage(root: root), kid: kid)

        #expect(coordinator.switchToKid() == .activated)
        #expect(household.activeProfile === kid)
        #expect(coordinator.ownerActivityLibrary === owner.library)
        #expect(coordinator.ownerActivityLibrary !== kid.library)

        #expect(coordinator.switchToVisitor() == .activated)
        #expect(household.activeProfile.mode == .visitor)
        #expect(coordinator.ownerActivityLibrary === owner.library)
    }

    @Test func assistantTVWritesAdmitOnlyOwnerCapableProfiles() {
        let suite = "profile-assistant-writes-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let owner = session(.existingOwner, mode: .owner, capabilities: .owner, defaults: defaults)
        let kid = session(ProfileIdentity(rawValue: "kid"), mode: .kid,
                          capabilities: .persistentKid, defaults: defaults)
        let visitor = session(ProfileIdentity(rawValue: "visitor"), mode: .visitor,
                              capabilities: .visitor, defaults: defaults)
        let household = HouseholdModel(activeProfile: owner)

        #expect(ProfileAssistantWriteAuthorization(profile: owner) != nil)
        #expect(ProfileAssistantWriteAuthorization(profile: kid) == nil)
        #expect(ProfileAssistantWriteAuthorization(profile: visitor) == nil)

        household.activate(kid)
        #expect(ProfileAssistantWriteAuthorization(profile: household.activeProfile) == nil)
        household.activate(visitor)
        #expect(ProfileAssistantWriteAuthorization(profile: household.activeProfile) == nil)
    }

    @Test func assistantTVWriteResolvedUnderOwnerCannotCommitAfterProfileSwitch() async throws {
        let suite = "profile-assistant-race-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let owner = session(.existingOwner, mode: .owner, capabilities: .owner, defaults: defaults)
        let kid = session(ProfileIdentity(rawValue: "kid"), mode: .kid,
                          capabilities: .persistentKid, defaults: defaults)
        let household = HouseholdModel(activeProfile: owner)
        let authorization = try #require(ProfileAssistantWriteAuthorization(profile: owner))
        let gate = AssistantWriteResolutionGate()
        var applied = false

        let pending = Task { @MainActor in
            let value = await authorization.resolved {
                await gate.wait()
                return "resolved play"
            }
            authorization.commit { applied = true }
            return value
        }
        await gate.started()
        household.activate(kid)
        household.activate(owner)
        gate.open()

        #expect(await pending.value == nil)
        #expect(!applied, "switching through Kid and back to Owner cannot revive the first Owner generation")
        #expect(!authorization.isCurrent)
    }

    private func session(_ identity: ProfileIdentity, mode: ProfileMode,
                         capabilities: ProfileCapabilities, defaults: UserDefaults) -> ProfileSession {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let trackers = WatchSync([])
        return ProfileSession(
            identity: identity, mode: mode,
            store: ExistingProfileStore(
                library: library, episodeProgress: EpisodeProgressStore(defaults: defaults),
                watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults), capabilities: capabilities)
    }
}

@MainActor
private final class AssistantWriteResolutionGate {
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
