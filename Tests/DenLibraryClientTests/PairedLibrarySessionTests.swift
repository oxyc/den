import CryptoKit
import Compression
import DenKit
@testable import DenLibraryClient
import Foundation
import SQLite3
import Synchronization
import Testing
// swiftlint:disable file_length

/// Counts calls from a `@Sendable` session callback.
private final class CallCount: Sendable {
    private let count = Mutex(0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

private final class PlaybackReceiptStartupHTTP: HTTPClient, @unchecked Sendable {
    private let edge: RuntimeEdge
    private let drainStatus: Int
    private let state = Mutex((drains: 0, dropboxPublishes: 0))

    init(edge: RuntimeEdge, drainStatus: Int) {
        self.edge = edge
        self.drainStatus = drainStatus
    }

    var drains: Int { state.withLock(\.drains) }
    var dropboxPublishes: Int { state.withLock(\.dropboxPublishes) }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        if url.path == "/runtime/assistant/dropbox" {
            state.withLock { $0.dropboxPublishes += 1 }
            return (Data(), HTTPURLResponse(
                url: url, statusCode: 503, httpVersion: nil, headerFields: nil
            )!)
        }
        guard url.path == "/runtime/playback/receipts/drain" else {
            return try await edge.data(for: request)
        }
        state.withLock { $0.drains += 1 }
        let body = drainStatus == 200
            ? try JSONSerialization.data(withJSONObject: ["messages": []])
            : Data()
        return (body, HTTPURLResponse(
            url: url, statusCode: drainStatus, httpVersion: nil, headerFields: nil
        )!)
    }
}

private final class MemberUpgradeHTTP: HTTPClient, @unchecked Sendable {
    private let edge: RuntimeEdge
    private let armed = Mutex(false)

    init(edge: RuntimeEdge) { self.edge = edge }

    func arm() { armed.withLock { $0 = true } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "PUT", request.url?.path.hasSuffix("/member") == true,
           armed.withLock({ value in defer { value = false }; return value }) {
            return (Data(), HTTPURLResponse(
                url: request.url!, statusCode: 426, httpVersion: nil, headerFields: nil
            )!)
        }
        return try await edge.data(for: request)
    }
}

@MainActor
@Suite("Paired library session coordinator")
// swiftlint:disable:next type_body_length
struct PairedLibrarySessionTests {
    private let key = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!
    private let mobile = "0000000000000001"
    private let television = "0000000000000003"
    let ownerID = ProfileDirectory.ProfileID(rawValue: "00112233445566778899aabbccddeeff")
    let kidID = ProfileDirectory.ProfileID(rawValue: "11112222333344445555666677778888")
    private let adultID = ProfileDirectory.ProfileID(rawValue: "22223333444455556666777788889999")
    private let sourceKidID = ProfileDirectory.ProfileID(rawValue: "3333444455556666777788889999aaaa")
    private let ownerKey = Data(repeating: 0x11, count: 32)
    private let kidKey = Data(repeating: 0x22, count: 32)

    @Test("live or recent remote playback uses the live cadence; no activity stays idle")
    func remotePlaybackSyncCadence() {
        #expect(PairedLibrarySession.remotePlaybackSyncInterval(hasRemoteActivity: true) == .seconds(5))
        #expect(PairedLibrarySession.remotePlaybackSyncInterval(hasRemoteActivity: false) == .seconds(30))
    }

    @Test("deactivation retires the mobile receipt notice generation and clears presentation")
    func deactivationRetiresReceiptNotice() async throws {
        let fixture = try await makeSession(edge: RuntimeEdge())
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let liveGeneration = fixture.paired.playbackReceiptNoticeGeneration

        fixture.paired.deactivate()

        #expect(fixture.paired.playbackReceiptNoticeGeneration > liveGeneration)
        #expect(fixture.paired.playbackReceiptRecovery == .idle)
    }

    @Test("startup receipt visibility follows receipt availability and the real queue")
    func startupReceiptVisibilityFollowsDrainOutcome() async throws {
        func assertStartup(_ status: Int, is expected: PlaybackReceiptRecoveryState) async throws {
            let edge = RuntimeEdge()
            let http = PlaybackReceiptStartupHTTP(edge: edge, drainStatus: status)
            let fixture = try await makeSession(edge: edge, http: http)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            await fixture.paired.start()
            await fixture.paired.playbackReceiptPollFinishedForTesting()

            #expect(http.drains == 1)
            #expect(http.dropboxPublishes == 0)
            #expect(fixture.paired.playbackReceiptRecovery == expected)
        }

        try await assertStartup(200, is: .idle)
        try await assertStartup(403, is: .idle)
        try await assertStartup(503, is: .failed)
    }

    @Test("a profile household opens a picker and never falls back to Owner")
    func profilePickerIsFailClosed() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.paired.start()

        #expect(fixture.paired.status == .profileSelectionRequired)
        #expect(fixture.paired.profileChoices.map(\.role) == [.owner, .kid, .visitor])
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
        #expect(!fixture.paired.canManageDevices)
        #expect(fixture.paired.devices.isEmpty)
    }

    @Test("Visitor is sticky local activity with no household administration or profile writes")
    func visitorIsIsolatedAndRetiresBeforeKid() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })

        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .activated)
        let active = try #require(fixture.paired.activeProfile)
        let visit = try #require(active.visitorNamespace)
        let library = try #require(fixture.paired.library)
        #expect(active.role == .visitor)
        #expect(!fixture.paired.canManageDevices)
        #expect(!fixture.paired.canManageTrackers)
        #expect(fixture.paired.settingsAuthorityIdentity == nil)
        #expect(fixture.paired.jobDownloads.isEmpty)
        #expect(fixture.paired.trackerConnections.isEmpty)
        #expect(fixture.paired.devices.isEmpty)

        await library.addToWatchlist(item(550, "Fight Club"))
        await fixture.paired.synchronize()
        #expect(library.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        let visitorDirectory = fixture.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
            .appending(path: "Visitors/\(visit.uuidString.lowercased())")
        #expect(FileManager.default.fileExists(atPath: visitorDirectory.path))
        let ownerKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: ownerKey))
        let kidKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: kidKey))
        #expect(!edge.containsDocument(named: "title:movie:550", keys: ownerKeys))
        #expect(!edge.containsDocument(named: "title:movie:550", keys: kidKeys))

        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        #expect(fixture.paired.activeProfile?.role == .kid)
        #expect(!FileManager.default.fileExists(atPath: visitorDirectory.path))
        let retired = visitorDirectory.deletingLastPathComponent().appending(path: "Retired")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: retired.path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test("Visitor cleanup failure keeps the exact visit active and permits retry")
    func visitorCleanupFailureIsVisibleAndRetryable() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(fixture.paired.activeProfile?.visitorNamespace)
        let visitorDirectory = fixture.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
            .appending(path: "Visitors/\(visit.uuidString.lowercased())")

        fixture.paired.failVisitorRetirementForTesting = true
        #expect(await fixture.paired.selectProfile(kidID) == .cleanupFailed)
        #expect(fixture.paired.activeProfile?.visitorNamespace == visit)
        #expect(FileManager.default.fileExists(atPath: visitorDirectory.path))

        fixture.paired.failVisitorRetirementForTesting = false
        fixture.paired.onVisitorRetirementWillCommit = { _ in
            throw PairedProfileActivityRuntimeFactory.OpenError.invalidProfileID
        }
        #expect(await fixture.paired.selectProfile(kidID) == .cleanupFailed)
        #expect(fixture.paired.activeProfile?.visitorNamespace == visit)
        #expect(FileManager.default.fileExists(atPath: visitorDirectory.path))

        fixture.paired.onVisitorRetirementWillCommit = nil
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        #expect(fixture.paired.activeProfile?.role == .kid)
        #expect(!FileManager.default.fileExists(atPath: visitorDirectory.path))
    }

    @Test("cancellation after Visitor staging restores the exact namespace for relaunch")
    func visitorRetirementCancellationRollsBack() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(fixture.paired.activeProfile?.visitorNamespace)
        let gate = RequestGate()
        fixture.paired.afterVisitorRetirementForTesting = { await gate.hold() }

        let selection = Task { await fixture.paired.selectProfile(self.kidID) }
        await gate.waitUntilEntered()
        fixture.paired.deactivate()
        await gate.release()
        #expect(await selection.value == .unavailable)

        let stateDirectory = fixture.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
        #expect(PairedProfileActivityRuntimeFactory(
            householdDirectory: stateDirectory, http: edge, edgeURL: edgeURL,
            deviceIdentity: { .init(id: mobile) }
        ).visitorExists(visit))

        let relaunched = try await makeSession(edge: edge, root: fixture.root)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()
        #expect(relaunched.paired.activeProfile?.visitorNamespace == visit)
    }

    @Test("Kid to Visitor requires fresh Owner PIN and creates no visit before authorization")
    func visitorFromKidRequiresOwnerPIN() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        let visitorRoot = fixture.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
            .appending(path: "Visitors")

        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .pinRequired)
        #expect(await fixture.paired.selectProfile(visitorOffer.id, ownerPIN: "9999") == .incorrectPIN)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: visitorRoot.path))?.isEmpty != false)
        #expect(await fixture.paired.selectProfile(visitorOffer.id, ownerPIN: "1234") == .activated)
        #expect(fixture.paired.activeProfile?.role == .visitor)
    }

    @Test("failed Visitor marker commit publishes nothing and removes the unopened visit")
    func visitorMarkerFailureLeavesNoOrphan() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        let visitorRoot = fixture.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
            .appending(path: "Visitors")

        fixture.paired.failVisitorMarkerSaveForTesting = true
        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .unavailable)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: visitorRoot.path))?.isEmpty != false)
    }

    @Test("Visitor marker resumes the same local namespace without remote profile authority")
    func visitorResumesExactNamespace() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        let visitorOffer = try #require(first.paired.profileChoices.first { $0.role == .visitor })
        #expect(await first.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(first.paired.activeProfile?.visitorNamespace)
        let library = try #require(first.paired.library)
        await library.addToWatchlist(item(550, "Fight Club"))
        let episodes = try #require(first.paired.episodes)
        _ = try await episodes.record(
            series: seriesDetail().asItem, season: 1, episode: 1, progress: 0.4, seconds: 900
        )
        first.paired.deactivate()

        let relaunched = try await makeSession(edge: edge, root: first.root)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()

        #expect(relaunched.paired.activeProfile?.visitorNamespace == visit)
        #expect(relaunched.paired.library?.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        #expect(await relaunched.paired.episodes?.episodeStates().first?.progress == 0.4)
        #expect(relaunched.paired.settingsAuthorityIdentity == nil)
        #expect(!relaunched.paired.canManageDevices)
        #expect(!relaunched.paired.canManageTrackers)
    }

    @Test("Visitor inherits the current Owner maturity policy without profile approvals")
    func visitorInheritsOwnerPolicy() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(ownerAge: 13, ownerUnknown: "block", into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let visitorOffer = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        #expect(visitorOffer.policy.maximumAge == 13)
        #expect(visitorOffer.policy.unknownRatings == .block)
        #expect(await fixture.paired.selectProfile(visitorOffer.id) == .activated)

        let library = try #require(fixture.paired.library)
        let unrated = item(991_529, "Unrated visitor title")
        await library.addToWatchlist(unrated)

        #expect(!library.permitsPresentation(unrated.identifier))
        #expect(!library.watchlist.contains(where: { $0.id == unrated.identifier }))
    }

    @Test("crash recovery commits an already-staged Visitor exit only to the exact live target")
    func visitorRetirementCrashRecoveryCommitsLiveTarget() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        let visitorOffer = try #require(first.paired.profileChoices.first { $0.role == .visitor })
        #expect(await first.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(first.paired.activeProfile?.visitorNamespace)
        first.paired.deactivate()

        let stateDirectory = first.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
        let receipt = UUID()
        let selection = try PairedProfileSelectionStore(stateDirectory: stateDirectory)
        try selection.beginRetiringVisitor(visit, target: kidID, receipt: receipt)
        let factory = PairedProfileActivityRuntimeFactory(
            householdDirectory: stateDirectory, http: edge, edgeURL: edgeURL,
            deviceIdentity: { .init(id: mobile) }
        )
        _ = try factory.retireVisitor(visit, receipt: receipt)

        let relaunched = try await makeSession(edge: edge, root: first.root)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()

        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(relaunched.paired.activeProfile?.role == .kid)
        #expect(selection.retirement() == .missing)
        #expect(!factory.visitorExists(visit))
    }

    @Test("crash recovery restores the exact Visitor when its staged replacement was revoked")
    func visitorRetirementCrashRecoveryRollsBackRevokedTarget() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        let visitorOffer = try #require(first.paired.profileChoices.first { $0.role == .visitor })
        #expect(await first.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(first.paired.activeProfile?.visitorNamespace)
        first.paired.deactivate()

        let stateDirectory = first.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
        let receipt = UUID()
        let selection = try PairedProfileSelectionStore(stateDirectory: stateDirectory)
        try selection.beginRetiringVisitor(visit, target: kidID, receipt: receipt)
        let factory = PairedProfileActivityRuntimeFactory(
            householdDirectory: stateDirectory, http: edge, edgeURL: edgeURL,
            deviceIdentity: { .init(id: mobile) }
        )
        _ = try factory.retireVisitor(visit, receipt: receipt)
        try injectProfiles(includeKid: false, into: edge)

        let relaunched = try await makeSession(edge: edge, root: first.root)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()

        #expect(relaunched.paired.activeProfile?.visitorNamespace == visit)
        #expect(selection.retirement() == .missing)
        #expect(factory.visitorExists(visit))
    }

    @Test("a corrupt Visitor retirement receipt fails closed without deleting staged activity")
    func corruptVisitorRetirementReceiptPreservesStagedActivity() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        let visitorOffer = try #require(first.paired.profileChoices.first { $0.role == .visitor })
        #expect(await first.paired.selectProfile(visitorOffer.id) == .activated)
        let visit = try #require(first.paired.activeProfile?.visitorNamespace)
        first.paired.deactivate()

        let stateDirectory = first.root
            .appending(path: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id)
        let receipt = UUID()
        let selection = try PairedProfileSelectionStore(stateDirectory: stateDirectory)
        try selection.beginRetiringVisitor(visit, target: kidID, receipt: receipt)
        let factory = PairedProfileActivityRuntimeFactory(
            householdDirectory: stateDirectory, http: edge, edgeURL: edgeURL,
            deviceIdentity: { .init(id: mobile) }
        )
        let staged = try factory.retireVisitor(visit, receipt: receipt)
        let table = try KeyValueTable(
            path: stateDirectory.appendingPathComponent("profile-selection.sqlite").path,
            table: "profile_selection"
        )
        try table.apply(put: [("visitor-retirement", Data("{".utf8))])

        let relaunched = try await makeSession(edge: edge, root: first.root)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()

        #expect(relaunched.paired.status == .unavailable)
        #expect(relaunched.paired.activeProfile == nil)
        #expect(FileManager.default.fileExists(atPath: staged.retired.path))
        #expect(selection.retirement() == .invalid)
    }

    @Test("Kid cannot acquire tracker management through profile settings")
    func kidTrackerManagementIsDenied() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge, simklClientID: "configured-client")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        let firstOwnerAuthority = try #require(fixture.paired.settingsAuthorityIdentity)
        #expect(fixture.paired.canManageTrackers)
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)

        #expect(!fixture.paired.canManageTrackers)
        #expect(await fixture.paired.beginSimklConnection(from: library) == nil)
        #expect(await fixture.paired.connectSimkl("kid-token", from: library) == .unavailable)
        #expect(!fixture.paired.trackerConnections.contains(where: { $0.provider == .simkl }))

        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        #expect(fixture.paired.canManageTrackers)
        #expect(try #require(fixture.paired.settingsAuthorityIdentity) != firstOwnerAuthority,
                "re-entering the same Owner must replace its Settings authority")
    }

    @Test("switching from an adult to a Kid, the Kid's first atlas requests already carry the Kid's policy and region")
    func adultToKidSwitchNeverAsksUnderTheAdultsRegion() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let asked = Mutex<[AtlasAccessPolicy]>([])
        let fixture = try await makeSession(edge: edge, resolveMaturity: { _, policy in
            asked.withLock { $0.append(policy.atlasAccessPolicy) }
            return nil
        })
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        // Only what is published while the Kid is the active profile: until then the Owner's own policy is current.
        let published = Mutex<[AtlasAccessPolicy?]>([])
        fixture.paired.onDiscoveryPolicyChanged = { [weak paired = fixture.paired] in
            guard paired?.activeProfile?.role == .kid else { return }
            let policy = paired?.discoveryPolicy
            published.withLock { $0.append(policy) }
        }
        await fixture.paired.start()

        // Each profile keeps its own region: the Kid watches in FI, the Owner in SE.
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        try #require(await fixture.paired.setWatchRegion("FI", from: try #require(fixture.paired.library)))
        await fixture.paired.synchronize()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        try #require(await fixture.paired.setWatchRegion("SE", from: try #require(fixture.paired.library)))
        await fixture.paired.synchronize()

        asked.withLock { $0 = [] }
        published.withLock { $0 = [] }
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        _ = await fixture.paired.resolvePresentationItem(MediaIdentifier(991_201, .movie), from: library)

        let kid = AtlasAccessPolicy(maximumAge: 9, unknownRatings: .block, region: "FI", kidAudience: .child)
        let lookups = asked.withLock { $0 }
        #expect(lookups.first == kid, "the Kid's first maturity request names the Kid's policy and region")
        #expect(lookups.allSatisfy { $0 == kid }, "no Kid lookup is asked under the Owner's region or policy")
        let discovery = published.withLock { $0 }.compactMap { $0 }
        #expect(discovery.first == kid, "the first policy published with the Kid is already the Kid's")
        #expect(!discovery.contains { $0.region == "SE" || !$0.isRestricted }, "never the Owner's region or policy")
    }

    @Test("discovery follows the active profile's policy, published in the turn the profile is")
    func discoveryFollowsProfilePolicy() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(ownerUnknown: "block", into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        let published = Mutex<[AtlasAccessPolicy?]>([])
        fixture.paired.onDiscoveryPolicyChanged = { [weak paired = fixture.paired] in
            let policy = paired?.discoveryPolicy
            published.withLock { $0.append(policy) }
        }
        await fixture.paired.start()
        #expect(fixture.paired.discoveryAccess == nil, "nothing is discoverable before a profile is chosen")

        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let kid = AtlasAccessPolicy(maximumAge: 9, unknownRatings: .block, kidAudience: .child)
        let device = Locale.current.region?.identifier
        #expect(fixture.paired.discoveryAccess == .eligibleOnly)
        #expect(fixture.paired.discoveryPolicy == kid.withRegion(device))
        #expect(published.withLock { $0.last } == kid.withRegion(device), "the Kid's policy is published with the Kid")

        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        #expect(fixture.paired.discoveryAccess == .everything)
        #expect(published.withLock { $0.last } == .unrestricted)

        // A Visitor carries the Owner's policy, which here refuses unrated titles: restricted by policy, not role.
        let visitor = try #require(fixture.paired.profileChoices.first { $0.role == .visitor })
        #expect(await fixture.paired.selectProfile(visitor.id) == .activated)
        #expect(fixture.paired.discoveryAccess == .eligibleOnly)
        #expect(fixture.paired.discoveryPolicy?.kidAudience == nil)
        #expect(fixture.paired.discoveryPolicy?.unknownRatings == .block)

        // The Kid's own watch region is named on its policy, as Den Web names it, and republished when it changes.
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        try #require(await fixture.paired.setWatchRegion("FI", from: library))
        #expect(fixture.paired.discoveryPolicy == kid.withRegion("FI"))
        #expect(fixture.paired.discoveryPolicy?.queryItems.map { "\($0.name)=\($0.value ?? "")" } == [
            "maximumAge=9", "unknownRatings=block", "region=FI", "kidAudience=child",
        ])
        #expect(published.withLock { $0.last } == kid.withRegion("FI"))
    }

    @Test("navigation disappearance at SIMKL poll cannot persist the authorized token")
    func cancelledSimklPollCannotCommit() async throws {
        let edge = RuntimeEdge()
        let http = GatedSimklHTTP(edge: edge, hold: .poll)
        let fixture = try await makeSession(
            edge: edge, http: http, simklClientID: "configured-client"
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let challenge = try #require(await fixture.paired.beginSimklConnection(from: library))
        let completion = Task { await fixture.paired.completeSimklConnection(challenge, from: library) }
        await http.waitUntilHeldRequestEntered()

        completion.cancel()
        await http.releaseHeldRequest()

        #expect(await completion.value == .unavailable)
        #expect(fixture.paired.trackerConnections.isEmpty)
    }

    @Test("navigation disappearance at SIMKL account verification cannot persist the token")
    func cancelledSimklAccountVerificationCannotCommit() async throws {
        let edge = RuntimeEdge()
        let http = GatedSimklHTTP(edge: edge, hold: .account)
        let fixture = try await makeSession(
            edge: edge, http: http, simklClientID: "configured-client"
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let challenge = try #require(await fixture.paired.beginSimklConnection(from: library))
        let completion = Task { await fixture.paired.completeSimklConnection(challenge, from: library) }
        await http.waitUntilHeldRequestEntered()

        completion.cancel()
        await http.releaseHeldRequest()

        #expect(await completion.value == .unavailable)
        #expect(fixture.paired.trackerConnections.isEmpty)
    }

    @Test("navigation disappearance after SIMKL settings edit rolls its receipt back")
    func cancelledSimklSettingsEditRollsBack() async throws {
        let editGate = RequestGate()
        let edge = RuntimeEdge()
        let http = GatedSimklHTTP(edge: edge, hold: nil)
        let fixture = try await makeSession(
            edge: edge, http: http, simklClientID: "configured-client"
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        fixture.paired.afterSimklSettingsEditForTesting = { await editGate.hold() }
        let challenge = try #require(await fixture.paired.beginSimklConnection(from: library))
        let completion = Task { await fixture.paired.completeSimklConnection(challenge, from: library) }
        await editGate.waitUntilEntered()

        completion.cancel()
        await editGate.release()

        #expect(await completion.value == .unavailable)
        #expect(fixture.paired.trackerConnections.isEmpty)
        fixture.paired.afterSimklSettingsEditForTesting = nil
        #expect(await fixture.paired.connectSimkl("late-token", from: library) == .changed,
                "the cancelled edit must be absent so the same token can be staged by a current operation")
        #expect(await fixture.paired.disconnectSimkl(from: library))
    }

    @Test("profile startup does not wait for or depend on the legacy activity log")
    func profileStartupIgnoresLegacyActivityRestoreFailure() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let session = try #require(HouseholdSession(
            host: "Living room", hostDeviceID: nil, linkKey: Data(repeating: 0x11, count: 32), libraryKey: key
        ))
        let root = FileManager.default.temporaryDirectory.appending(path: "paired-profile-fast-\(UUID())")
        let directory = root.appending(path: PairedLibrarySession.namespaceID(for: session))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A directory at the SQLite path makes legacy log restoration fail deterministically. Profile control and
        // its saved presentation must remain a separate startup dependency.
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("activity-log.sqlite"), withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let fixture = try await makeSession(edge: edge, root: root)
        await fixture.paired.start()

        #expect(fixture.paired.status == .profileSelectionRequired)
        #expect(fixture.paired.profileChoices.map(\.role) == [.owner, .kid, .visitor])
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "library.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "episodes.sqlite").path),
                "profile startup must not even begin unused legacy activity/episode I/O")
    }

    @Test("a sealed exact profile opens read-only offline before reconciliation")
    func cachedProfileOpensReadOnlyOffline() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let cached = item(991_000, "Cached Home row")
        try injectApprovals([cached.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let firstLibrary = try #require(first.paired.library)
        #expect(await first.paired.setInterfaceLanguage(.spanish, from: firstLibrary))
        #expect(first.paired.presentationInterfaceLanguage == .spanish)
        await first.paired.library?.addToWatchlist(cached)
        await first.paired.library?.refresh()
        #expect(first.paired.library?.watchlist.map(\.id) == [cached.identifier])
        await first.paired.scheduledSyncFinished()
        first.paired.deactivate()

        edge.setOffline(true)
        let relaunched = try await makeSession(edge: edge, root: first.root)
        let languageAtPublication = Mutex<InterfaceLanguage?>(nil)
        relaunched.paired.onPresentationPublished = {
            languageAtPublication.withLock { $0 = relaunched.paired.presentationInterfaceLanguage }
        }
        await relaunched.paired.start()
        #expect(relaunched.paired.status == .ready)
        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(relaunched.paired.library != nil)
        #expect(relaunched.paired.library?.watchlist.map(\.id) == [cached.identifier],
                "cached profile rows must paint before unavailable reconciliation")
        #expect(!relaunched.paired.canManageDevices)
        #expect(relaunched.paired.playbackPreferences == nil)
        #expect(relaunched.paired.presentationInterfaceLanguage == .spanish,
                "the sealed language must paint with the offline cached profile")
        #expect(languageAtPublication.withLock { $0 } == .spanish,
                "Spanish must be available in the same publication that makes cached content visible")
        #expect(relaunched.paired.playTargets.isEmpty)
        #expect(relaunched.paired.devices.isEmpty)

        let denied = item(991_001, "Offline write")
        await relaunched.paired.library?.addToWatchlist(denied)
        #expect(await relaunched.paired.library?.store.item(denied.identifier) == nil)
        let deniedSeries = MediaItem(
            identifier: MediaIdentifier(991_002, .tv), title: "Offline series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        await relaunched.paired.waitForCachedEpisodePresentation()
        let episodes = try #require(relaunched.paired.episodes)
        #expect(try await episodes.record(series: deniedSeries, season: 1, episode: 1, progress: 0.5) == false)
        #expect(await episodes.selections(for: deniedSeries.identifier).isEmpty)
    }

    @Test("a persisted control or activity 426 prevents cached profile publication after reconstruction",
          arguments: [4, 5])
    func persistedUpdateRequirementBlocksCachedProfile(refusedWire: Int) async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)

        let state = first.root.appending(path: first.paired.namespaceID)
        let receipt = state.appendingPathComponent("profile-authority-v2.json")
        let sealedReceipt = try Data(contentsOf: receipt)
        edge.setRefuseWireThrough(refusedWire)
        await first.paired.synchronize()
        #expect(first.paired.status == .updateRequired(minimum: nil))
        #expect(first.paired.library == nil)
        #expect(!FileManager.default.fileExists(atPath: receipt.path),
                "an explicit terminal close must clear its receipt even without a profile snapshot")

        // Model an upgrade from the reviewed build, which could leave this valid receipt beside the durable latch.
        // Reconstruction must consult both independently persisted logs before publishing any cached profile bytes.
        try sealedReceipt.write(to: receipt, options: .atomic)
        first.paired.deactivate()
        let relaunched = try await makeSession(edge: edge, root: first.root)
        let publications = Mutex(0)
        relaunched.paired.onPresentationPublished = { publications.withLock { $0 += 1 } }
        await relaunched.paired.start()

        #expect(relaunched.paired.status == .updateRequired(minimum: nil))
        #expect(relaunched.paired.library == nil)
        #expect(relaunched.paired.activeProfile == nil)
        #expect(publications.withLock { $0 } == 0,
                "neither the control nor profile-activity latch may permit optimistic publication")
        #expect(!FileManager.default.fileExists(atPath: receipt.path),
                "the stale authority receipt must be removed during reconstruction")
    }

    @Test("cached profile rows paint while fresh control reconciliation is still held")
    // swiftlint:disable:next function_body_length
    func cachedProfilePaintsBeforeControlReconciliation() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let cached = item(991_005, "Cached before control")
        try injectApprovals([cached.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }

        let firstStart = Task { await first.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await firstStart.value
        #expect(await first.paired.selectProfile(kidID) == .activated)
        await first.paired.library?.addToWatchlist(cached)
        await first.paired.library?.refresh()
        #expect(first.paired.library?.watchlist.map(\.id) == [cached.identifier])
        await first.paired.scheduledSyncFinished()
        first.paired.deactivate()

        await gate.arm()
        let relaunched = try await makeSession(edge: edge, root: first.root)
        let publications = Mutex(0)
        let metadataAuthorityChanges = Mutex(0)
        let publicationScopes = Mutex<[String]>([])
        relaunched.paired.onPresentationPublished = {
            publications.withLock { $0 += 1 }
            publicationScopes.withLock { $0.append(relaunched.paired.metadataPresentationScope) }
        }
        relaunched.paired.onMetadataAuthorityChanged = { metadataAuthorityChanges.withLock { $0 += 1 } }
        let reconciliation = Task { await relaunched.paired.start() }
        await gate.waitUntilEntered()

        // The request is suspended inside the first fresh control read. These facts therefore prove the saved
        // shell was mounted before reconciliation, rather than merely surviving an unsuccessful completed start.
        #expect(relaunched.paired.status == .ready)
        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(relaunched.paired.library?.watchlist.map(\.id) == [cached.identifier])
        #expect(!relaunched.paired.canManageDevices)
        #expect(relaunched.paired.recoveryAuthorizationID == nil)
        #expect(relaunched.paired.devices.isEmpty)
        #expect(relaunched.paired.playTargets.isEmpty)
        #expect(relaunched.paired.playbackPreferences == nil)
        #expect(publications.withLock { $0 } == 1,
                "the cached presentation callback must fire before the held network pass returns")
        #expect(metadataAuthorityChanges.withLock { $0 } == 1,
                "cached profile activation must publish its metadata authority before reconciliation")

        let denied = item(991_006, "Held-control write")
        await relaunched.paired.library?.addToWatchlist(denied)
        #expect(await relaunched.paired.library?.store.item(denied.identifier) == nil)

        await gate.release()
        await reconciliation.value
        #expect(relaunched.paired.status == .ready)
        #expect(publications.withLock { $0 } == 2)
        #expect(metadataAuthorityChanges.withLock { $0 } == 1,
                "unchanged reached-head metadata must not publish a redundant callback")
        #expect(Set(publicationScopes.withLock { $0 }).count == 1,
                "cached and freshly verified publication must share one stable presentation authority")
    }

    @Test("cached profile Home publishes before its episode collection opens")
    func cachedProfilePublishesBeforeEpisodes() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let cached = item(991_007, "Cached while episodes open")
        try injectApprovals([cached.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }

        let initialStart = Task { await first.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await initialStart.value
        #expect(await first.paired.selectProfile(kidID) == .activated)
        await first.paired.library?.addToWatchlist(cached)
        await first.paired.library?.refresh()
        first.paired.deactivate()

        let profileDirectory = first.root
            .appending(path: first.paired.namespaceID)
            .appending(path: "Profiles")
            .appending(path: kidID.rawValue)
        let episodePath = profileDirectory.appending(path: "episodes.sqlite")
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: episodePath.path + suffix)
        }
        try FileManager.default.createDirectory(at: episodePath, withIntermediateDirectories: true)

        await gate.arm()
        let relaunched = try await makeSession(edge: edge, root: first.root)
        let reconciliation = Task { await relaunched.paired.start() }
        await gate.waitUntilEntered()

        #expect(relaunched.paired.status == .ready)
        #expect(relaunched.paired.library?.watchlist.map(\.id) == [cached.identifier])
        #expect(relaunched.paired.episodes == nil,
                "episode SQLite restoration must begin only after cached Home is already publishable")

        await gate.release()
        await reconciliation.value
        #expect(relaunched.paired.library?.watchlist.map(\.id) == [cached.identifier])
    }

    @Test("missing selection or corrupt authority receipt never opens a cached profile")
    func cachedProfileRequiresBothSealedFacts() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        first.paired.deactivate()

        let state = first.root.appending(path: first.paired.namespaceID)
        try Data("not a sealed receipt".utf8).write(
            to: state.appendingPathComponent("profile-authority-v2.json"), options: .atomic
        )
        edge.setOffline(true)
        let corrupt = try await makeSession(edge: edge, root: first.root)
        await corrupt.paired.start()
        #expect(corrupt.paired.library == nil)
        #expect(corrupt.paired.activeProfile == nil)
        corrupt.paired.deactivate()

        edge.setOffline(false)
        let repaired = try await makeSession(edge: edge, root: first.root)
        await repaired.paired.start()
        #expect(repaired.paired.activeProfile?.id == kidID)
        repaired.paired.deactivate()

        let selectionTable = try KeyValueTable(
            path: state.appendingPathComponent("profile-selection.sqlite").path,
            table: "profile_selection"
        )
        let wrongMarker = try JSONSerialization.data(withJSONObject: [
            "version": 1, "mode": "persistent", "profileId": ownerID.rawValue,
        ])
        try selectionTable.apply(put: [(key: "active", value: wrongMarker)])
        edge.setOffline(true)
        let wrong = try await makeSession(edge: edge, root: first.root)
        await wrong.paired.start()
        #expect(wrong.paired.library == nil)
        #expect(wrong.paired.activeProfile == nil)
        wrong.paired.deactivate()

        try PairedProfileSelectionStore(stateDirectory: state).clear()
        let missing = try await makeSession(edge: edge, root: first.root)
        await missing.paired.start()
        #expect(missing.paired.library == nil)
        #expect(missing.paired.activeProfile == nil)
    }

    @Test("fresh profile revocation closes an optimistic cached profile")
    func freshRevocationClosesCachedProfile() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        first.paired.deactivate()

        try injectProfiles(includeKid: false, into: edge)
        let relaunched = try await makeSession(edge: edge, root: first.root)
        await relaunched.paired.start()
        #expect(relaunched.paired.status == .profileSelectionRequired)
        #expect(relaunched.paired.activeProfile == nil)
        #expect(relaunched.paired.library == nil)
        #expect(relaunched.paired.profileChoices.map(\.role) == [.owner, .visitor])
    }

    @Test("fresh revocation retires both retained activity stores")
    func freshRevocationSuspendsAllWrites() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)

        try injectProfiles(includeKid: false, into: edge)
        await fixture.paired.synchronize()
        #expect(fixture.paired.library == nil)

        let denied = item(991_003, "Revoked write")
        await library.addToWatchlist(denied)
        #expect(await library.store.item(denied.identifier) == nil)
        let deniedSeries = MediaItem(
            identifier: MediaIdentifier(991_004, .tv), title: "Revoked series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        #expect(try await episodes.record(series: deniedSeries, season: 1, episode: 1, progress: 0.25) == false)
        #expect(await episodes.selections(for: deniedSeries.identifier).isEmpty)
        #expect(!fixture.paired.canManageDevices)
        #expect(fixture.paired.playTargets.isEmpty)
    }

    /// An away-from-home iPad: the profile was activated and is playing, then a foreground pass's control pull times
    /// out. That pass once closed the profile (library and profile cleared), which fired the playback fence and
    /// stopped the player with "Profile changed"; the next pass then reopened the same profile as a new library.
    @Test("a timed-out control pass keeps the activated profile and its playback authority")
    func controlOutageKeepsActivatedProfile() async throws {
        let edge = RuntimeEdge()
        let queued = item(991_005, "Queued while away")
        try injectProfiles(into: edge)
        try injectApprovals([queued.identifier], kid: kidID, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let profile = try #require(fixture.paired.activeProfile)
        let revision = fixture.paired.metadataAuthorityRevision
        let authorityChanges = CallCount()
        fixture.paired.onPlaybackSourceAuthorityWillChange = { authorityChanges.increment() }

        edge.setOffline(true)
        await fixture.paired.synchronize()
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.library === library, "an outage must not replace the playing profile's library")
        #expect(fixture.paired.activeProfile == profile)
        #expect(fixture.paired.metadataAuthorityRevision == revision)
        #expect(authorityChanges.value == 0, "an outage is not a playback authority change")

        let batches = edge.batchCount()
        await library.addToWatchlist(queued)
        #expect(await library.store.item(queued.identifier) != nil, "the same profile keeps writing locally")
        await fixture.paired.synchronize()
        #expect(edge.batchCount() == batches, "no activity leaves before the same profile is proven again")

        edge.setOffline(false)
        await fixture.paired.synchronize()
        #expect(fixture.paired.library === library, "the recovered pass keeps the same profile mounted")
        #expect(fixture.paired.activeProfile == profile)
        #expect(authorityChanges.value == 0)
        #expect(edge.batchCount() > batches, "the queued write is delivered once the profile is re-proven")

        try injectProfiles(includeKid: false, into: edge)
        await fixture.paired.synchronize()
        #expect(fixture.paired.library == nil, "a real revocation after the outage still closes the profile")
        #expect(authorityChanges.value > 0)
    }

    @Test("a replayed authority receipt from another restored generation is rejected")
    func staleGenerationReceiptIsRejected() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let state = first.root.appending(path: first.paired.namespaceID)
        let receipt = state.appendingPathComponent("profile-authority-v2.json")
        let stale = try Data(contentsOf: receipt)

        edge.replaceGeneration(with: "gen2")
        try injectProfiles(into: edge)
        await first.paired.synchronize()
        await first.paired.synchronize()
        first.paired.deactivate()
        try stale.write(to: receipt, options: .atomic)

        edge.setOffline(true)
        let relaunched = try await makeSession(edge: edge, root: first.root)
        await relaunched.paired.start()
        #expect(relaunched.paired.library == nil)
        #expect(relaunched.paired.activeProfile == nil)
    }

    @Test("legacy activity hydrates bare records through the injected display resolver")
    func legacyDisplayResolution() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge, resolveDisplay: resolvedItem)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let bare = listedRecord(550)

        try await library.store.upsert(bare)
        await library.refresh(waitForDisplay: true)

        let stored = await library.store.item(bare.id)
        #expect(stored?.title == "Title 550")
        #expect(stored?.posterPath == "/550.jpg")
    }

    @Test("a legacy maturity ceiling admits no over-ceiling title to the iPhone library or to playback")
    func legacyCeilingIsEnforced() async throws {
        let edge = RuntimeEdge()
        try injectSettings(name: "prefs", values: ["den.maturityCeiling": .string("pg13")], into: edge)
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: resolvedItem,
            resolveDetail: { id in Self.ratedDetail(id, ratings: id.id.rawValue == 550 ? ["US": "R"] : ["US": "PG"]) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        #expect(fixture.paired.playbackPreferences?.maturityCeiling == "pg13")

        try await library.store.upsert(listedRecord(550))
        try await library.store.upsert(listedRecord(551))
        await library.refresh(waitForDisplay: true)

        let allowed = MediaIdentifier(551, .movie)
        let blocked = MediaIdentifier(550, .movie)
        #expect(library.permitsPresentation(allowed))
        #expect(library.presentationLease(for: allowed) != nil)
        #expect(!library.permitsPresentation(blocked), "an R title is over a PG-13 ceiling")
        #expect(library.presentationLease(for: blocked) == nil, "no lease means no detail, play or download")
        #expect(await fixture.paired.resolvePresentationItem(blocked, from: library) == .denied)
        #expect(await fixture.paired.resolvePresentationItem(allowed, from: library) != .denied)
    }

    @Test("a legacy household without a ceiling is unrestricted")
    func legacyWithoutCeilingIsUnrestricted() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: resolvedItem,
            resolveDetail: { id in Self.ratedDetail(id, ratings: ["US": "R"]) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        try await library.store.upsert(listedRecord(550))
        await library.refresh(waitForDisplay: true)
        #expect(library.permitsPresentation(MediaIdentifier(550, .movie)))
    }

    @Test("a legacy ceiling blocks a title whose ratings can't be read")
    func legacyCeilingFailsClosed() async throws {
        let edge = RuntimeEdge()
        try injectSettings(name: "prefs", values: ["den.maturityCeiling": .string("r")], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: resolvedItem, resolveDetail: { _ in nil })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        try await library.store.upsert(listedRecord(550))
        await library.refresh(waitForDisplay: true)
        #expect(!library.permitsPresentation(MediaIdentifier(550, .movie)))
    }

    nonisolated private static func ratedDetail(_ id: MediaIdentifier, ratings: [String: String]) -> MediaDetail {
        MediaDetail(
            identifier: id, title: "Title \(id.id.rawValue)", overview: "", tagline: nil,
            posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil, seasons: [], certifications: ratings
        )
    }

    @Test("a fresh legacy household has generation-bound recovery authority without a profile")
    func legacyRecoveryAuthority() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()

        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.canManageDevices)
        let authority = try #require(fixture.paired.recoveryAuthorizationID)
        #expect(authority.contains(":legacy:"))
        #expect(fixture.paired.recoveryCodes() != nil)

        fixture.paired.deactivate()
        #expect(fixture.paired.recoveryAuthorizationID == nil)
        #expect(fixture.paired.recoveryCodes() == nil)
    }

    @Test("profile switching reuses the resolver and fences the old profile's late hydration")
    func profileDisplayResolutionAndSwitchFence() async throws {
        let edge = RuntimeEdge()
        let displayGate = RequestGate()
        try injectProfiles(sourceKidAge: 5, into: edge)
        let fixture = try await makeSession(
            edge: edge,
            resolveDisplay: { id in
                await displayGate.hold()
                return resolvedItem(id)
            },
            resolveMaturity: { _, _ in
                maturityEvidence(minimumAge: 5, eligible: true)
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let oldSettingsAuthority = try #require(fixture.paired.settingsAuthorityIdentity)
        let oldLibrary = try #require(fixture.paired.library)
        let oldBare = listedRecord(550)
        try await oldLibrary.store.upsert(oldBare)

        await oldLibrary.refresh()
        await displayGate.waitUntilEntered()
        #expect(await fixture.paired.selectProfile(sourceKidID) == .activated)
        let newLibrary = try #require(fixture.paired.library)
        #expect(newLibrary !== oldLibrary)
        #expect(try #require(fixture.paired.settingsAuthorityIdentity) != oldSettingsAuthority,
                "a replacement profile must retire settings feedback from the old authority")
        await displayGate.release()
        await Task.yield()

        #expect(await oldLibrary.store.item(oldBare.id)?.posterPath == nil,
                "the replaced profile cannot persist a resolver result that arrived after deactivation")

        let newBare = listedRecord(603)
        try await newLibrary.store.upsert(newBare)
        await newLibrary.refresh(waitForDisplay: true)
        #expect(await newLibrary.store.item(newBare.id)?.posterPath == "/603.jpg",
                "each newly opened profile model receives the same safe resolver")
    }

    @Test("Kid activation is two-pass, sticky, and cannot manage household devices")
    func kidActivationAndRestore() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        try injectDevices(["\(television).name": .string("Living room")], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()

        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.activeProfile?.id == kidID)
        #expect(fixture.paired.library != nil)
        #expect(!fixture.paired.canManageDevices)
        #expect(fixture.paired.devices.contains { $0.id == television })
        #expect(!(await fixture.paired.renameLocalDevice("Nope")))
        #expect(!(await fixture.paired.removeDevice(television)))

        fixture.paired.deactivate()
        let restored = try await makeSession(edge: edge, root: fixture.root)
        await restored.paired.start()
        #expect(restored.paired.status == .ready)
        #expect(restored.paired.activeProfile?.id == kidID)
        #expect(restored.paired.library != nil)
    }

    @Test("a linked plugin is automatic, while Kid still cannot administer it")
    func kidCannotAdministerAutoApprovedAddon() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        try injectSettings(
            name: "plugins", values: ["https://plugin.example/manifest.json": .bool(true)], into: edge
        )
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let installed = try #require(fixture.paired.installedAddons.first)
        #expect(fixture.paired.pendingAddonApprovals.isEmpty)
        #expect(await fixture.paired.selectProfile(kidID) == .activated)

        #expect(!fixture.paired.canManageDevices)
        #expect(!(await fixture.paired.revokeAddon(installed.id)))
        #expect(fixture.paired.installedAddons == [installed])
    }

    private func sessionWithPlugin(_ edge: RuntimeEdge) async throws -> (paired: PairedLibrarySession, root: URL) {
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        try injectSettings(
            name: "plugins", values: ["https://plugin.example/manifest.json": .bool(true)], into: edge
        )
        let fixture = try await makeSession(edge: edge)
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        await fixture.paired.synchronize()
        return fixture
    }

    @Test("a sync that reconciles the same approved add-ons keeps addonRevision")
    func unchangedSyncKeepsAddonRevision() async throws {
        let fixture = try await sessionWithPlugin(RuntimeEdge())
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(fixture.paired.installedAddons.count == 1)
        let revision = fixture.paired.addonRevision
        let callbacks = Mutex(0)
        fixture.paired.onAddonAuthorityChanged = { callbacks.withLock { $0 += 1 } }

        await fixture.paired.synchronize()
        await fixture.paired.synchronize()

        #expect(fixture.paired.addonRevision == revision)
        #expect(callbacks.withLock { $0 } == 0, "an unchanged approved set must not emit an add-on callback")
        #expect(fixture.paired.installedAddons.count == 1)
    }

    @Test("a real add-on change advances addonRevision once")
    func addonChangeAdvancesRevision() async throws {
        let edge = RuntimeEdge()
        let fixture = try await sessionWithPlugin(edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let revision = fixture.paired.addonRevision

        try injectSettings(
            name: "plugins",
            values: ["https://plugin.example/manifest.json": .bool(true),
                     "https://second.example/manifest.json": .bool(true)],
            now: Date(timeIntervalSince1970: 2), into: edge
        )
        await fixture.paired.synchronize()
        #expect(fixture.paired.installedAddons.count == 2)
        #expect(fixture.paired.addonRevision == revision &+ 1)

        let installed = try #require(fixture.paired.installedAddons.first)
        #expect(await fixture.paired.revokeAddon(installed.id))
        #expect(fixture.paired.installedAddons.count == 1)
        #expect(fixture.paired.addonRevision == revision &+ 2, "a local revocation is a real change too")

        let last = try #require(fixture.paired.installedAddons.first)
        #expect(await fixture.paired.revokeAddon(last.id))
        #expect(fixture.paired.installedAddons.isEmpty)
        #expect(fixture.paired.addonRevision == revision &+ 3, "revoking the last add-on still advances")
    }

    @Test("a source lookup in flight across a no-op sync keeps its authority")
    func lookupAcrossNoOpSyncKeepsAuthority() async throws {
        let fixture = try await sessionWithPlugin(RuntimeEdge())
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let library = try #require(fixture.paired.library)
        let gate = RequestGate()
        let authority = fixture.paired.addonRevision
        let paired = fixture.paired
        let lookup = Task {
            await paired.withApprovedPlaybackAddons(
                for: MediaIdentifier(603, .movie), from: library
            ) { manifests, _ in
                await gate.hold()
                return manifests.count
            }
        }
        await gate.waitUntilEntered()

        await paired.synchronize()
        await gate.release()

        #expect(await lookup.value == 1, "the lookup survives a sync that changed nothing")
        #expect(paired.addonRevision == authority, "so a caller fenced on the revision is not told it changed")
    }

    @Test("exact-title approval replacement keeps the global metadata authority warm")
    func approvalReplacementKeepsGlobalMetadataAuthority() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let approved = item(991_008, "Approved before replacement")
        try injectApprovals([approved.identifier], kid: kidID, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let callbacks = Mutex(0)
        fixture.paired.onMetadataAuthorityChanged = { callbacks.withLock { $0 += 1 } }
        let revision = fixture.paired.metadataAuthorityRevision
        let savedWrite = fixture.paired.savedPresentationWriteLease()

        try injectApprovals(Set<MediaIdentifier>(), kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(!savedWrite.isCurrent,
                "production saved-presentation writers must retire on an exact approval replacement")
        #expect(fixture.paired.metadataAuthorityRevision == revision)
        #expect(callbacks.withLock { $0 } == 0,
                "per-title epochs must not retire unrelated metadata/source work")

        await fixture.paired.synchronize()
        #expect(fixture.paired.metadataAuthorityRevision == revision)
        #expect(callbacks.withLock { $0 } == 0,
                "an unchanged reached-head authority must not emit a metadata callback")
    }

    @Test("session closure retires saved presentation writes when preferences are already nil")
    func sessionClosureRetiresSavedWritesWithNilPreferences() async throws {
        let fixture = try await makeSession(edge: RuntimeEdge())
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(fixture.paired.playbackPreferences == nil)
        let savedWrite = fixture.paired.savedPresentationWriteLease()

        fixture.paired.deactivate()

        #expect(!savedWrite.isCurrent,
                "session lifetime retirement must fence a final rename even when nil preferences do not change")
    }

    @Test("retained Detail revalidates a same-profile policy replacement and recovers")
    // swiftlint:disable:next function_body_length
    func retainedDetailRevalidatesPolicyReplacement() async throws {
        let edge = RuntimeEdge()
        let displayGate = RequestGate()
        let maturityCalls = Mutex(0)
        let displayCalls = Mutex(0)
        let title = item(991_009, "Policy title")
        try injectProfiles(into: edge)
        try injectApprovals([title.identifier], kid: kidID, into: edge)
        let fixture = try await makeSession(
            edge: edge,
            resolveDisplay: { id in
                displayCalls.withLock { $0 += 1 }
                await displayGate.hold()
                return id == title.identifier ? title : nil
            },
            resolveMaturity: { id, _ in
                maturityCalls.withLock { $0 += 1 }
                return id == title.identifier ? maturityEvidence(minimumAge: 16) : nil
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)

        await displayGate.arm(after: Int.max)
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .authorized(title))
        let permissiveLease = try #require(library.presentationLease(for: title.identifier))
        let permissiveRevision = library.presentationRevision
        #expect(library.permitsPresentation(permissiveLease))
        #expect(await library.store.item(title.identifier) == nil,
                "the production Detail path must cover a status-none route without creating activity")

        try injectApprovals([], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(fixture.paired.library === library, "a same-profile edit retains the mounted library")
        #expect(library.presentationRevision == permissiveRevision + 1)
        #expect(!library.permitsPresentation(permissiveLease),
                "the old Detail capability must retire synchronously with the stricter control projection")
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .denied)

        try injectApprovals([title.identifier], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .authorized(title))
        let restoredLease = try #require(library.presentationLease(for: title.identifier))
        #expect(library.permitsPresentation(restoredLease))

        await displayGate.arm()
        let late = Task { await fixture.paired.resolvePresentationItem(title.identifier, from: library) }
        await displayGate.waitUntilEntered()
        try injectApprovals([], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        await displayGate.release()
        #expect(await late.value == .retryable,
                "display metadata returned after the policy await fence must not be admitted or published")
        #expect(!library.permitsPresentation(restoredLease))

        try injectApprovals([title.identifier], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .authorized(title))
        #expect(maturityCalls.withLock { $0 } == 1,
                "exact approvals bypass maturity I/O; only the denied unapproved retry asks Atlas")
        #expect(displayCalls.withLock { $0 } == 4,
                "the denied pass must stop before display I/O; each allowed retry performs one fresh lookup")
    }

    @Test("identical restricted refresh preserves a maturity admission without I/O or rebuild")
    func identicalRestrictedRefreshKeepsAdmissionWarm() async throws {
        let edge = RuntimeEdge()
        let maturityCalls = Mutex(0)
        let displayCalls = Mutex(0)
        let title = item(991_010, "Age-allowed title")
        try injectProfiles(into: edge)
        try injectApprovals([], kid: kidID, into: edge)
        let fixture = try await makeSession(
            edge: edge,
            resolveDisplay: { id in
                displayCalls.withLock { $0 += 1 }
                return id == title.identifier ? title : nil
            },
            resolveMaturity: { id, _ in
                maturityCalls.withLock { $0 += 1 }
                return id == title.identifier ? maturityEvidence(minimumAge: 7, eligible: true) : nil
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)

        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .authorized(title))
        let lease = try #require(library.presentationLease(for: title.identifier))
        let authority = library.presentationAuthorityRevision(for: title.identifier)
        let presentationRevision = library.presentationRevision
        let collectionBuilds = library.collectionBuilds
        let episodeRevision = fixture.paired.episodeRevision
        #expect(maturityCalls.withLock { $0 } == 1)
        #expect(displayCalls.withLock { $0 } == 1)

        await fixture.paired.synchronize()

        #expect(library.permitsPresentation(lease))
        #expect(library.presentationAuthorityRevision(for: title.identifier) == authority)
        #expect(library.presentationRevision == presentationRevision)
        #expect(library.collectionBuilds == collectionBuilds)
        #expect(fixture.paired.episodeRevision == episodeRevision,
                "an identical reached-head Kid pass must not rebuild the episode projection")
        #expect(maturityCalls.withLock { $0 } == 1)
        #expect(displayCalls.withLock { $0 } == 1,
                "an identical control pass must not restart the retained Detail lookup")
    }

    @Test("a non-episode profile activity write does not rebuild episode collections")
    func nonEpisodeActivityKeepsEpisodeRevisionStable() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        try injectApprovals([], kid: kidID, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let episodeRevision = fixture.paired.episodeRevision
        let savedWrite = fixture.paired.savedPresentationWriteLease()

        #expect(await fixture.paired.setInterfaceLanguage(.spanish, from: library))
        await fixture.paired.scheduledSyncFinished()

        #expect(!savedWrite.isCurrent,
                "a preference replacement must retire Home discovery writers before it is published")
        #expect(fixture.paired.presentationInterfaceLanguage == .spanish)
        #expect(fixture.paired.episodeRevision == episodeRevision,
                "playback settings can advance the activity log without changing episode projection authority")
    }

    @Test("an unrelated approval edit retains another title without lookup or collection rebuild")
    func unrelatedApprovalEditIsTitleSelective() async throws {
        let edge = RuntimeEdge()
        let displayCalls = Mutex<[MediaIdentifier]>([])
        let retained = item(991_011, "Retained title")
        let unrelated = item(991_012, "Other title")
        try injectProfiles(into: edge)
        try injectApprovals([retained.identifier], kid: kidID, into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { id in
            displayCalls.withLock { $0.append(id) }
            return id == retained.identifier ? retained : unrelated
        })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        #expect(await fixture.paired.resolvePresentationItem(retained.identifier, from: library)
                == .authorized(retained))
        let lease = try #require(library.presentationLease(for: retained.identifier))
        let authority = library.presentationAuthorityRevision(for: retained.identifier)
        let builds = library.collectionBuilds
        let episodeRevision = fixture.paired.episodeRevision

        try injectApprovals([retained.identifier, unrelated.identifier], kid: kidID, into: edge)
        await fixture.paired.synchronize()

        #expect(library.permitsPresentation(lease))
        #expect(library.presentationAuthorityRevision(for: retained.identifier) == authority)
        #expect(library.collectionBuilds == builds)
        #expect(fixture.paired.episodeRevision == episodeRevision,
                "an unrelated approval with no episode metadata change must not rebuild every series")
        #expect(displayCalls.withLock { $0 } == [retained.identifier])
        #expect(library.presentationLease(for: unrelated.identifier) != nil)

        try injectApprovals([retained.identifier], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(library.permitsPresentation(lease))
        #expect(library.presentationLease(for: unrelated.identifier) == nil)
        #expect(library.collectionBuilds == builds)
        #expect(fixture.paired.episodeRevision == episodeRevision)
        #expect(displayCalls.withLock { $0 } == [retained.identifier])
    }

    @Test("retained Detail distinguishes policy denial from a retryable display failure")
    func retainedDetailResolutionIsTyped() async throws {
        let edge = RuntimeEdge()
        let allowed = MediaIdentifier(991_013, .movie)
        let denied = MediaIdentifier(991_014, .movie)
        try injectProfiles(into: edge)
        try injectApprovals([allowed], kid: kidID, into: edge)
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: { _ in nil },
            resolveMaturity: { _, _ in maturityEvidence(minimumAge: 16) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)

        #expect(await fixture.paired.resolvePresentationItem(allowed, from: library) == .retryable)
        #expect(await fixture.paired.resolvePresentationItem(denied, from: library) == .denied)
    }

    @Test("a revoked paired dismissal lease cannot persist, while a fresh retry survives reopen")
    func pairedDismissalLeaseIsDurablyFenced() async throws {
        let edge = RuntimeEdge()
        let series = MediaItem(
            identifier: MediaIdentifier(991_015, .tv), title: "Continue series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        try injectProfiles(into: edge)
        try injectApprovals([series.identifier], kid: kidID, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let retained = try #require(library.presentationLease(for: series.identifier))
        #expect(await fixture.paired.recordEpisodePlayback(
            series: series, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.4,
            seconds: 900, schedulesImmediately: false, in: episodes, from: library
        ))

        try injectApprovals([], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        #expect(!(await fixture.paired.dismissFromContinueWatching(
            series.identifier, in: episodes, from: library, whilePresenting: retained
        )))
        let episodePath = fixture.root
            .appending(path: fixture.paired.namespaceID)
            .appending(path: "Profiles")
            .appending(path: kidID.rawValue)
            .appending(path: "episodes.sqlite")
        let beforeRetry = try EpisodeLibraryModel(path: episodePath.path, deviceID: mobile)
        #expect(await beforeRetry.titleExtras()[series.identifier]?.dismissedAt == nil)
        #expect(await beforeRetry.continueWatching(library: []).first?.id == series.identifier)

        try injectApprovals([series.identifier], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        let fresh = try #require(library.presentationLease(for: series.identifier))
        #expect(await fixture.paired.dismissFromContinueWatching(
            series.identifier, in: episodes, from: library, whilePresenting: fresh
        ))
        let afterRetry = try EpisodeLibraryModel(path: episodePath.path, deviceID: mobile)
        #expect(await afterRetry.titleExtras()[series.identifier]?.dismissedAt != nil)
        #expect(await afterRetry.continueWatching(library: []).isEmpty)
    }

    @Test("periodic unchanged paused episode playback skips SQLite writes, revision bumps, and sync scheduling")
    func pairedPeriodicPausedEpisodePlaybackIsANoOp() async throws {
        let edge = RuntimeEdge()
        let series = MediaItem(
            identifier: MediaIdentifier(991_016, .tv), title: "Paused series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let coord = EpisodeCoord(season: 1, episode: 1)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)

        #expect(await fixture.paired.recordEpisodePlayback(
            series: series, coord: coord, progress: 0.4, seconds: 900, playing: true,
            schedulesImmediately: false, in: episodes, from: library
        ))
        #expect(await fixture.paired.recordEpisodePlayback(
            series: series, coord: coord, progress: 0.4, seconds: 900, playing: false,
            schedulesImmediately: true, in: episodes, from: library
        ))
        await fixture.paired.scheduledSyncFinished()
        let pausedEpisodeRevision = fixture.paired.episodeRevision
        let pausedContentRevision = await episodes.contentRevision
        let pausedStamp = try #require(await episodes.playbackReceipt(for: series.identifier, coord: coord)?.updatedAt)
        let pushesBefore = edge.batchCount()

        // Periodic unchanged paused tick returns true without writing, bumping revisions, or scheduling sync.
        #expect(await fixture.paired.recordEpisodePlayback(
            series: series, coord: coord, progress: 0.4, seconds: 900, playing: false,
            expectedViewing: 0, schedulesImmediately: false, in: episodes, from: library
        ))
        await fixture.paired.scheduledSyncFinished()
        #expect(fixture.paired.episodeRevision == pausedEpisodeRevision)
        #expect(await episodes.contentRevision == pausedContentRevision)
        #expect(await episodes.playbackReceipt(for: series.identifier, coord: coord)?.updatedAt == pausedStamp)
        #expect(edge.batchCount() == pushesBefore)

        // Wrong expectedViewing still refuses even on a periodic paused tick.
        #expect(!(await fixture.paired.recordEpisodePlayback(
            series: series, coord: coord, progress: 0.4, seconds: 900, playing: false,
            expectedViewing: 5, schedulesImmediately: false, in: episodes, from: library
        )))
        #expect(fixture.paired.episodeRevision == pausedEpisodeRevision)

        // Explicit pause/exit restamp still commits once and schedules immediately.
        #expect(await fixture.paired.recordEpisodePlayback(
            series: series, coord: coord, progress: 0.4, seconds: 900, playing: false,
            expectedViewing: 0, schedulesImmediately: true, in: episodes, from: library
        ))
        await fixture.paired.scheduledSyncFinished()
        #expect(fixture.paired.episodeRevision == pausedEpisodeRevision + 1)
        #expect(await episodes.contentRevision == pausedContentRevision + 1)
        #expect(try #require(await episodes.playbackReceipt(for: series.identifier, coord: coord)?.updatedAt) > pausedStamp)
    }

    @Test("Kid episode metadata requires its fresh authenticated exact-title approval")
    func kidEpisodeMetadataApproval() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        try injectApprovals([MediaIdentifier(1396, .tv)], kid: kidID, into: edge)
        let detailCalls = Mutex<[MediaIdentifier]>([])
        let fixture = try await makeSession(edge: edge, resolveDetail: { id in
            detailCalls.withLock { $0.append(id) }
            return id == MediaIdentifier(1396, .tv) ? seriesDetail() : nil
        })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let stamp = Date(timeIntervalSince1970: 4_000_000_000)
        #expect(await episodes.merge(episodes: [
            EpisodeState(series: MediaIdentifier(1396, .tv), season: 1, episode: 1,
                         progress: 0.4, progressAt: stamp),
            EpisodeState(series: MediaIdentifier(999, .tv), season: 1, episode: 1,
                         progress: 0.4, progressAt: stamp),
        ], extras: [:]))

        #expect(await fixture.paired.hydrateEpisodeMetadata(
            MediaIdentifier(1396, .tv), in: episodes, from: library
        ))
        #expect(!(await fixture.paired.hydrateEpisodeMetadata(
            MediaIdentifier(999, .tv), in: episodes, from: library
        )))
        #expect(detailCalls.withLock { $0 } == [MediaIdentifier(1396, .tv)])
        let rows = await episodes.continueWatching(library: [])
        #expect(rows.first(where: { $0.id == MediaIdentifier(1396, .tv) })?.series.title == "Breaking Bad")
        #expect(rows.first(where: { $0.id == MediaIdentifier(999, .tv) })?.series.title == "TV #999")
    }

    @Test("normal Kid restore retries after failure and durably purges revoked episode metadata")
    // swiftlint:disable:next function_body_length
    func normalKidRestorePurgesRevokedMetadata() async throws {
        let edge = RuntimeEdge()
        let detail = seriesDetail()
        try injectProfiles(into: edge)
        try injectApprovals([detail.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let firstLibrary = try #require(first.paired.library)
        let firstEpisodes = try #require(first.paired.episodes)
        #expect(await first.paired.setInterfaceLanguage(.english, from: firstLibrary))
        await firstLibrary.addToWatchlist(detail.asItem)
        #expect(await first.paired.noteEpisodeDetail(detail, in: firstEpisodes, from: firstLibrary))
        #expect(await first.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.4,
            seconds: 900, schedulesImmediately: false, in: firstEpisodes, from: firstLibrary
        ))
        #expect(firstLibrary.searchableItems.contains { $0.identifier == detail.identifier })
        first.paired.deactivate()

        // Keep the selected profile and its SQLite stores but remove the optimistic authority receipt so the
        // relaunch must use the ordinary two-pass activation path.
        let state = first.root.appending(path: first.paired.namespaceID)
        try FileManager.default.removeItem(
            at: state.appendingPathComponent("profile-authority-v2.json")
        )
        try injectApprovals([], kid: kidID, into: edge)
        edge.setOffline(true)
        let relaunched = try await makeSession(edge: edge, root: first.root)
        await relaunched.paired.start()
        #expect(relaunched.paired.activeProfile == nil)
        #expect(relaunched.paired.library == nil,
                "failed revalidation must not expose the retained profile stores")

        edge.setOffline(false)
        await relaunched.paired.start()
        let library = try #require(relaunched.paired.library)
        let episodes = try #require(relaunched.paired.episodes)
        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(!library.searchableItems.contains { $0.identifier == detail.identifier },
                "revoked raw title metadata must not remain searchable")
        let entry = try #require(await episodes.continueEntry(for: detail.identifier, library: []))
        #expect(entry.series.title == "TV #1396")
        #expect(entry.series.posterPath == nil)
        #expect(entry.target.resumeFraction == 0.4, "metadata purge must preserve authorized progress rows")
        #expect(await relaunched.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.6,
            seconds: 1_200, schedulesImmediately: false, in: episodes, from: library
        ), "a successful Retry must restore mutation authority without restoring forbidden display metadata")
        relaunched.paired.deactivate()

        edge.setOffline(true)
        let durable = try await makeSession(edge: edge, root: first.root)
        await durable.paired.start()
        await durable.paired.waitForCachedEpisodePresentation()
        let durableEpisodes = try #require(durable.paired.episodes)
        let durableEntry = try #require(await durableEpisodes.continueEntry(for: detail.identifier, library: []))
        #expect(durableEntry.series.title == "TV #1396")
        #expect(durableEntry.series.posterPath == nil)
        #expect(durableEntry.target.resumeFraction == 0.6)
    }

    @Test("cached Kid relaunch purges read-only metadata and fences cancellation and replacement")
    // swiftlint:disable:next function_body_length
    func cachedKidRelaunchPurgesAndFencesOldAuthority() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let detail = seriesDetail()
        try injectProfiles(sourceKidAge: 5, into: edge)
        try injectApprovals([detail.identifier], kid: kidID, into: edge)
        try injectApprovals([], kid: sourceKidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }
        let opening = Task { await first.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let firstLibrary = try #require(first.paired.library)
        let firstEpisodes = try #require(first.paired.episodes)
        #expect(await first.paired.setInterfaceLanguage(.english, from: firstLibrary))
        #expect(await first.paired.noteEpisodeDetail(detail, in: firstEpisodes, from: firstLibrary))
        #expect(await first.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.4,
            seconds: 900, schedulesImmediately: false, in: firstEpisodes, from: firstLibrary
        ))
        await first.paired.scheduledSyncFinished()
        first.paired.deactivate()

        try injectApprovals([], kid: kidID, into: edge)
        await gate.arm()
        let relaunched = try await makeSession(edge: edge, root: first.root)
        let reconciliation = Task { await relaunched.paired.start() }
        await gate.waitUntilEntered()
        await relaunched.paired.waitForCachedEpisodePresentation()
        let cachedLibrary = try #require(relaunched.paired.library)
        let cachedEpisodes = try #require(relaunched.paired.episodes)
        let cachedEntry = try #require(await cachedEpisodes.continueEntry(for: detail.identifier, library: []))
        #expect(cachedEntry.series.title == "TV #1396",
                "the sealed Kid authority must purge rich episode metadata before fresh control returns")
        #expect(cachedEntry.series.posterPath == nil)
        #expect(!(await relaunched.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.5,
            seconds: 1_000, schedulesImmediately: false, in: cachedEpisodes, from: cachedLibrary
        )), "the authorization purge must not open cached presentation to viewer writes")

        reconciliation.cancel()
        await gate.release()
        await reconciliation.value
        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(!(await relaunched.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.5,
            seconds: 1_000, schedulesImmediately: false, in: cachedEpisodes, from: cachedLibrary
        )), "cancelled revalidation must leave optimistic presentation read-only")

        await relaunched.paired.synchronize()
        #expect(await relaunched.paired.recordEpisodePlayback(
            series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1), progress: 0.6,
            seconds: 1_200, schedulesImmediately: false, in: cachedEpisodes, from: cachedLibrary
        ))
        #expect(!cachedLibrary.searchableItems.contains { $0.identifier == detail.identifier })
        await relaunched.paired.scheduledSyncFinished()

        #expect(await relaunched.paired.selectProfile(sourceKidID) == .activated)
        #expect(relaunched.paired.episodes !== cachedEpisodes)
        let staleResolver = PairedTitleMetadataResolver()
        let staleScope = staleResolver.activateUnrestricted(identity: "retired-kid")
        await #expect(throws: EpisodeLibraryModel.MetadataAuthorizationError.staleAuthority) {
            try await cachedEpisodes.authorizeMetadata(scope: staleScope)
        }
        #expect(!(try await cachedEpisodes.record(
            series: detail.asItem, season: 1, episode: 2, progress: 0.5
        )))
        #expect(relaunched.paired.activeProfile?.id == sourceKidID)
    }

    @Test("Owner requires the fresh PIN and gains device authority only after activation")
    func ownerPINAndDeviceAuthority() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()

        #expect(await fixture.paired.selectProfile(ownerID) == .pinRequired)
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "9999") == .incorrectPIN)
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        #expect(fixture.paired.activeProfile?.role == .owner)
        #expect(fixture.paired.canManageDevices)
        #expect(await fixture.paired.renameLocalDevice("Pocket Den"))
    }

    @Test("a Kid's blocked title approved with the Owner PIN is one synced Owner approval; a wrong PIN writes nothing")
    func ownerPINApprovesBlockedKidTitle() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let title = item(991_101, "Over the limit")
        let fixture = try await makeSession(
            edge: edge,
            resolveDisplay: { id in id == title.identifier ? title : nil },
            resolveMaturity: { id, _ in id == title.identifier ? maturityEvidence(minimumAge: 16) : nil }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        #expect(fixture.paired.canApproveKidTitles, "a Kid in a household with an Owner PIN is offered it")
        let library = try #require(fixture.paired.library)
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .denied)

        let batches = edge.batchCount()
        #expect(await fixture.paired.approveKidTitle(title.identifier, ownerPIN: "9999") == .incorrectPIN)
        #expect(edge.batchCount() == batches, "a wrong PIN writes nothing")
        #expect(try storedApprovals(in: edge).isEmpty)
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .denied)

        #expect(await fixture.paired.approveKidTitle(title.identifier, ownerPIN: "1234") == .approved)
        // The TV reads the household row through the same validation (`LibraryLog.approvedTitles`).
        #expect(try storedApprovals(in: edge) == [title.identifier])
        #expect(await fixture.paired.resolvePresentationItem(title.identifier, from: library) == .authorized(title),
                "the shared admission ladder admits the approved title")
        #expect(await fixture.paired.approveKidTitle(title.identifier, ownerPIN: "1234") == .approved,
                "an approval already held answers approved")
    }

    @Test("a bodyless Kid-creation 426 durably retires the paired household authority")
    func kidCreationUpgradeRetiresSession() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        edge.setRefuseWireThrough(5)

        #expect(await fixture.paired.createKidProfile(name: "New Kid", maximumAge: 8, ownerPIN: "1234") == .unavailable)
        #expect(fixture.paired.status == .updateRequired(minimum: nil))
        #expect(fixture.paired.library == nil)
        let requests = edge.requestCount()
        await fixture.paired.synchronize()
        #expect(edge.requestCount() == requests)
    }

    @Test("a Kid-policy 426 retires the session before another administration route")
    func kidPolicyUpgradeRetiresSession() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        edge.setRefuseWireThrough(5)

        #expect(await fixture.paired.setKidProfilePolicy(
            kidID, maximumAge: 7, unknownRatings: .block, ownerPIN: "1234"
        ) == .unavailable)
        #expect(fixture.paired.status == .updateRequired(minimum: nil))
        #expect(fixture.paired.library == nil)
    }

    @Test("profile key rotation requires the active Owner and a freshly observed matching PIN")
    func profileRotationAuthority() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let secure = InMemorySecureStore()
        let fixture = try await makeSession(edge: edge, secureStore: secure, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()

        #expect(await fixture.paired.rotateHouseholdKey(ownerPIN: "1234") == .unavailable,
                "profile selection is required before administration")
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        #expect(await fixture.paired.rotateHouseholdKey(ownerPIN: "1234") == .unavailable)
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        #expect(await fixture.paired.rotateHouseholdKey(ownerPIN: "9999") == .incorrectPIN)
        #expect(secure.read(.profileKeyResetJournal) == .missing)
    }

    @Test("a legacy destination scratch-log refusal retires its paired owner")
    func legacyRotationUpgradeRetiresSession() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        edge.setRefuseMemberRoutes(true)

        #expect(await fixture.paired.rotateHouseholdKey() == .unavailable)
        #expect(fixture.paired.status == .updateRequired(minimum: nil))
        #expect(fixture.paired.library == nil)
        let requests = edge.requestCount()
        await fixture.paired.synchronize()
        #expect(edge.requestCount() == requests,
                "promotion through the old owner must suppress every later request")
    }

    @Test("a late legacy scratch refusal cannot retire a newer paired generation")
    func staleLegacyRotationUpgradeCannotRetireReplacement() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let staleAuthority = fixture.paired.legacyRotationPromotionAuthority
        await fixture.paired.start()

        await fixture.paired.rememberUpdateRequired(
            nil, for: fixture.paired.namespaceID, rotationAuthority: staleAuthority
        )

        #expect(fixture.paired.status != .updateRequired(minimum: nil))
        let requests = edge.requestCount()
        await fixture.paired.synchronize()
        #expect(edge.requestCount() > requests,
                "the replacement generation must remain able to synchronize")
    }

    @Test("a profile-reset member 426 retires the paired authority and remains bodyless")
    func profileRotationUpgradeRetiresSession() async throws {
        let edge = RuntimeEdge()
        let http = MemberUpgradeHTTP(edge: edge)
        try injectProfiles(into: edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)], into: edge)
        let fixture = try await makeSession(edge: edge, http: http, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        http.arm()

        #expect(await fixture.paired.rotateHouseholdKey(ownerPIN: "1234") == .unavailable)
        #expect(fixture.paired.status == .updateRequired(minimum: nil))
        #expect(fixture.paired.library == nil)
    }

    @Test("an unreadable legacy move journal blocks a replacement reset and remains preserved")
    func unreadableLegacyRotationJournal() async throws {
        let edge = RuntimeEdge()
        let secure = InMemorySecureStore()
        let fixture = try await makeSession(edge: edge, secureStore: secure, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(secure.set("not-json", for: .libraryKeyPending))

        #expect(await fixture.paired.rotateHouseholdKey() == .unavailable)
        #expect(fixture.paired.libraryKeyRotationRecovery == .unavailable)
        #expect(secure.read(.libraryKeyPending) == .value("not-json"))
    }

    @Test("a remote profile reset marker is exposed even though control cannot reach its head")
    func remoteProfileRotationMarker() async throws {
        let edge = RuntimeEdge(existing: true)
        edge.setProfileSetupInProgress(true)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.paired.start()

        #expect(fixture.paired.status == .unavailable)
        #expect(fixture.paired.libraryKeyRotationRecovery == .interruptedProfile)
    }

    @Test("an already-installed held successor is reported as a completed reset after relaunch")
    func installedHeldSuccessorCompletesRotation() async throws {
        let secure = InMemorySecureStore()
        let old = Data(repeating: 0x41, count: 32)
        let move = LegacyLibraryMove(
            from: old.base64EncodedString(), to: key.base64EncodedString(), joining: false
        )
        #expect(LegacyLibraryMoveJournal(secure: secure).keepHeld([move]))
        let fixture = try await makeSession(edge: RuntimeEdge(existing: true), secureStore: secure, persistSession: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        #expect(await fixture.paired.adoptHeldHouseholdKeyRotation() == .reset)
        #expect(!LegacyLibraryMoveJournal(secure: secure).hasHeld)
    }

    @Test("every active profile can use a valid TV capability without gaining device administration")
    func profilePlaybackAuthorityIsSeparateFromAdministration() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)

        #expect(!fixture.paired.canManageDevices)
        #expect(fixture.paired.devices.contains { $0.id == television })
        #expect(fixture.paired.playTargets.map(\.id) == [television])
        #expect(Set(Mirror(reflecting: try #require(fixture.paired.playTargets.first)).children.compactMap(\.label))
            == ["id", "name", "kind", "seen", "format", "pendingCount", "controlVersion", "played"])

        let mobileID = mobile
        let wrongLibrary = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: mobileID) })
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)
        #expect(await fixture.paired.sendPlay(push, to: television, from: wrongLibrary) == .unavailable)
        #expect(edge.inboxAppendCount() == 0)
        let library = try #require(fixture.paired.library)
        #expect(await fixture.paired.sendPlay(push, to: television, from: library) == .sent)
        #expect(edge.inboxAppendCount() == 1)
    }

    @Test("a TV's results are awaited only when it advertises them, and never for a request it does not own")
    func playResultsAreWatchedOnlyForATVThatReportsThem() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)

        #expect(fixture.paired.reportsPlayResults(targetID: television) == false)
        #expect(fixture.paired.reportsPlayResults(targetID: "nobody") == false)
        var shown: [PlayResult] = []
        let ended = await fixture.paired.watchPlayResults(
            requestID: PlayResultWatcher.newRequestID(), targetID: television, from: library
        ) { shown.append($0) }
        #expect(ended == false && shown.isEmpty, "a TV that reports no results is never read or called unconfirmed")
    }

    @Test("a TV advertising control 2 reports results")
    func playResultsAreAdvertisedByControlTwo() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(2),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(fixture.paired.reportsPlayResults(targetID: television))
    }

    @Test("transport is bound to the exact safe post-Play receipt")
    func transportUsesExactRemotePlayback() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 1396, mediaType: .tv, title: "Breaking Bad", season: 2, episode: 3)

        #expect(await fixture.paired.sendPlay(push, to: television, from: library) == .sent)
        #expect(fixture.paired.remotePlayback == nil,
                "queue acceptance must not manufacture live playback or transport controls")
        let playback = try publishRemotePlayback(push, in: fixture.paired, library: library)
        #expect(playback.target.id == television)
        #expect(playback.identifier == MediaIdentifier(1396, .tv))
        #expect(playback.title == "Breaking Bad")
        #expect(playback.season == 2)
        #expect(playback.episode == 3)
        #expect(Set(Mirror(reflecting: playback).children.compactMap(\.label))
            == ["target", "identifier", "title", "season", "episode", "fraction", "seconds", "moving",
                "lastObservedAt", "appliedOver", "confirmation"])

        #expect(await fixture.paired.sendTransport(.skip, offsetSeconds: 601,
                                                   for: playback, from: library) == .unavailable)
        #expect(edge.inboxAppendCount() == 1, "an out-of-bounds seek must make no request")
        #expect(await fixture.paired.sendTransport(.pause, for: playback, from: library) == .sent)
        #expect(edge.inboxAppendCount() == 2)
        let paused = try #require(fixture.paired.remotePlayback)
        #expect(paused.moving == false)
        #expect(paused.isPlaying() == false)

        let implicitEpisode = PlayPush(
            tmdbId: 1396, mediaType: .tv, title: "Breaking Bad", season: nil, episode: nil
        )
        #expect(await fixture.paired.sendPlay(implicitEpisode, to: television, from: library) == .sent)
        #expect(fixture.paired.remotePlayback == nil,
                "the TV chooses the episode, so the sender cannot safely expose exact transport controls")
        #expect(edge.inboxAppendCount() == 3)

        let mobileID = mobile
        let wrongLibrary = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: mobileID) })
        #expect(await fixture.paired.sendTransport(.play, for: playback, from: wrongLibrary) == .unavailable)
        #expect(edge.inboxAppendCount() == 3)
    }

    /// Pause on the Lock Screen, then Play: a pull between the two that still carries the TV's pre-pause write must
    /// not put "playing" back, or the second press is resolved against it (and the app shows the TV playing).
    @Test("a sent transport holds until the TV writes after it")
    func sentTransportHoldsUntilANewerTelevisionWrite() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let movie = MediaIdentifier(550, .movie)
        let written = Date().addingTimeInterval(-5)
        func publish(_ positions: [RemotePlays.Position]) {
            var plays = RemotePlays()
            plays.saw(positions)
            fixture.paired.publishRemotePlaybackForTesting(plays, titles: [movie: "Fight Club"], in: library)
        }
        let beforePause = RemotePlays.Position(device: television, at: written, identifier: movie,
                                               fraction: 0.4, seconds: 900, playing: true)
        publish([beforePause])
        let playing = try #require(fixture.paired.remotePlayback)
        #expect(playing.isPlaying())

        #expect(await fixture.paired.sendTransport(.pause, for: playing, from: library) == .sent)
        publish([beforePause])
        let held = try #require(fixture.paired.remotePlayback)
        #expect(held.moving == false, "the TV's pre-pause write must not undo the pause this phone sent")
        #expect(held.appliedOver == written)

        #expect(await fixture.paired.sendTransport(.play, for: held, from: library) == .sent)
        publish([beforePause])
        let resumed = try #require(fixture.paired.remotePlayback)
        #expect(resumed.moving, "a second command chains over the same TV write")
        #expect(resumed.appliedOver == written)

        let tvPaused = RemotePlays.Position(device: television, at: written.addingTimeInterval(2), identifier: movie,
                                            fraction: 0.4, seconds: 902, playing: false)
        publish([beforePause, tvPaused])
        let confirmed = try #require(fixture.paired.remotePlayback)
        #expect(confirmed.moving == false, "a newer TV write is the truth, even one that disagrees")
        #expect(confirmed.appliedOver == nil)
    }

    /// The decision behind every surface: a command is shown as requested, without a running clock, only until its
    /// deadline; after it the TV's last report comes back, marked unanswered. A newer TV write always wins.
    @Test("a sent transport is held only until its confirmation deadline")
    func sentTransportExpiresAtItsDeadline() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let movie = MediaIdentifier(550, .movie)
        let written = Date().addingTimeInterval(-5)
        var plays = RemotePlays()
        plays.saw([RemotePlays.Position(device: television, at: written, identifier: movie,
                                        fraction: 0.4, seconds: 900, playing: false)])
        fixture.paired.publishRemotePlaybackForTesting(plays, titles: [movie: "Fight Club"], in: library)
        let paused = try #require(fixture.paired.remotePlayback)
        #expect(!paused.isPlaying())

        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        let held = try #require(fixture.paired.remotePlayback)
        let deadline = try #require(held.confirmationDeadline)
        #expect(held.requestedPlaying == true)
        #expect(!held.isPlaying(), "an unconfirmed Play must not run a clock")
        #expect(abs(deadline.timeIntervalSince(held.lastObservedAt)
                    - PairedLibrarySession.RemotePlayback.awakeConfirmation) < 0.01)

        typealias Playback = PairedLibrarySession.RemotePlayback
        #expect(Playback.reconciled(paused, holding: held, now: deadline.addingTimeInterval(-0.1)) == held)
        let expired = Playback.reconciled(paused, holding: held, now: deadline)
        #expect(expired.isUnanswered)
        #expect(expired.moving == false && expired.seconds == 900, "the TV's own last report is shown again")
        #expect(expired.requestedPlaying == nil && !expired.isPlaying())
        #expect(Playback.reconciled(paused, holding: expired, now: deadline.addingTimeInterval(60)) == expired,
                "an unanswered command stays reported until the TV writes")

        var later = plays
        later.saw([RemotePlays.Position(device: television, at: written.addingTimeInterval(4), identifier: movie,
                                        fraction: 0.41, seconds: 904, playing: true)])
        fixture.paired.publishRemotePlaybackForTesting(later, titles: [movie: "Fight Club"], in: library)
        let answered = try #require(fixture.paired.remotePlayback)
        #expect(Playback.reconciled(answered, holding: expired) == answered)
        #expect(answered.confirmation == nil && answered.isPlaying())
    }

    /// The owner's report: the TV sat at its screensaver, Play on the Live Activity started the card's clock, and the
    /// TV never played. Driven through the real paths: the TV writes its paused position into the shared log, the
    /// phone pulls it, sends Play (queued), and the TV never drains or writes again.
    @Test("a Play the TV never answers reverts to the TV's paused report")
    func unansweredPlayRevertsToTelevisionReport() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { [self] id in resolvedItem(id) },
                                            confirmation: (awake: 1, waking: 2))
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false, syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)
        #expect(!paused.isPlaying())

        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        #expect(edge.inboxAppendCount() == 1)
        #expect(fixture.paired.remotePlayback?.requestedPlaying == true)
        await fixture.paired.transportConfirmed(within: .seconds(10))

        let reverted = try #require(fixture.paired.remotePlayback)
        #expect(reverted.isUnanswered, "\(String(describing: reverted.confirmation))")
        #expect(!reverted.moving, "the TV's last report was paused")
        #expect(!reverted.isPlaying())
        #expect(reverted.seconds == 900)
    }

    /// A TV that is not listening (asleep, or Den not in front) gets nothing queued unless something can wake it, and
    /// the phone says so instead of re-showing the TV's last "playing" write as if it still played.
    @Test("no listening TV and no wake controller: nothing is sent and the TV is reported unanswered")
    func sleepingTelevisionWithoutControllerIsUnanswered() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { [self] id in resolvedItem(id) })
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: true, syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let playing = try #require(fixture.paired.remotePlayback)
        #expect(playing.isPlaying())

        edge.setListening(false)
        #expect(await fixture.paired.sendTransport(.pause, for: playing, from: library) == .failed)
        #expect(edge.inboxAppendCount() == 0, "a TV no controller can wake is not queued a command it would run later")
        let unanswered = try #require(fixture.paired.remotePlayback)
        #expect(unanswered.isUnanswered)
        #expect(!unanswered.isPlaying(), "a TV that is not listening is not shown playing")
    }

    /// With a wake controller registered for the TV's lane, the command is queued (den-edge's wake trigger) and shown
    /// as waking; once the TV listens again it is sent once more, and the TV's write confirms it.
    @Test("a sleeping TV with a wake controller is woken, retried once and confirmed by its write")
    func sleepingTelevisionIsWokenAndConfirmed() async throws {
        let edge = RuntimeEdge()
        let playKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(playKey),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { [self] id in resolvedItem(id) },
                                            confirmation: (awake: 2, waking: 15), wakingHoldInterval: 0.05)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false, syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)

        edge.setListening(false)
        edge.setWakeableLanes([Pairing.assistantLane(try #require(Pairing.playKey(playKey)))])
        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        #expect(edge.inboxAppendCount() == 1, "the queued command is what makes den-edge wake the TV")
        let waking = try #require(fixture.paired.remotePlayback)
        guard case .waking = waking.confirmation else {
            Issue.record("expected waking, got \(String(describing: waking.confirmation))")
            return
        }
        #expect(waking.requestedPlaying == true && !waking.isPlaying())

        edge.setListening(true)
        let woke = ContinuousClock.now
        while edge.inboxAppendCount() < 2, ContinuousClock.now - woke < .seconds(8) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(edge.inboxAppendCount() == 2, "sent once more when the TV listens again")
        #expect(await tv.library.updateProgress(film, to: 0.41, timeSeconds: 905, playing: true, syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.transportConfirmed(within: .seconds(10))

        let confirmed = try #require(fixture.paired.remotePlayback)
        #expect(confirmed.confirmation == nil)
        #expect(confirmed.isPlaying())
        #expect(edge.inboxAppendCount() == 2, "retried once, not on every pass")
    }

    /// A device-directory replacement may reuse the writer's display id, but its play key is distinct authority.
    /// The waking receipt must retire instead of sending the one retry to that replacement's listening queue.
    @Test("a waking retry is cancelled when the exact writer play key is replaced")
    func wakingRetryRejectsSameIDPlayKeyReplacement() async throws {
        let edge = RuntimeEdge()
        let originalPlayKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(originalPlayKey),
            "\(television).control": .int(1),
        ], into: edge)
        // The waking window is far longer than this test runs, so the replaced authority, not the deadline, ends the
        // watch. A deadline that passed first would publish the TV's own report as unanswered before the authority
        // check runs, which is the deadline path, not the one under test.
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: { [self] id in resolvedItem(id) }, confirmation: (awake: 1, waking: 30),
            wakingHoldInterval: 0.05
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false,
                                                syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)

        edge.setListening(false)
        let original = try #require(Pairing.playKey(originalPlayKey))
        edge.setWakeableLanes([Pairing.assistantLane(original)])
        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        #expect(edge.inboxAppendCount() == 1)
        guard case .waking = fixture.paired.remotePlayback?.confirmation else {
            Issue.record("expected a waking confirmation")
            return
        }

        let replacementPlayKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(replacementPlayKey),
            "\(television).control": .int(1),
        ], into: edge, now: Date(timeIntervalSince1970: 2))
        edge.setListening(true)
        await fixture.paired.synchronize()
        await fixture.paired.transportConfirmed(within: .seconds(10))

        #expect(fixture.paired.playTargets.map(\.id) == [television])
        #expect(fixture.paired.remotePlayback == nil, "the replaced waking authority is retired")
        #expect(edge.inboxAppendCount() == 1,
                "a listening same-id replacement must not receive the original writer's retry")
    }

    /// A Live Activity intent has a bounded run: the wait ends at its limit even while the TV's confirmation window
    /// is still open, and the watch itself keeps running for the card.
    @Test("waiting for a transport confirmation returns at its limit, leaving the watch running")
    func transportConfirmedReturnsAtItsLimit() async throws {
        let edge = RuntimeEdge()
        let playKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(playKey),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: { [self] id in resolvedItem(id) }, confirmation: (awake: 1, waking: 30),
            wakingHoldInterval: 0.05
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false,
                                                syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)

        edge.setListening(false)
        edge.setWakeableLanes([Pairing.assistantLane(try #require(Pairing.playKey(playKey)))])
        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)

        let started = ContinuousClock.now
        await fixture.paired.transportConfirmed(within: .milliseconds(300))
        let waited = ContinuousClock.now - started

        // The window is 30 s; anything near the limit proves the wait was bounded by it.
        #expect(waited < .seconds(10), "waited \(waited) for a 300 ms limit")
        guard case .waking = fixture.paired.remotePlayback?.confirmation else {
            Issue.record("the watch must keep its waking state after the caller stops waiting")
            return
        }
    }

    @Test("a cancelled waking listener cannot erase a newer command")
    func supersededWakingListeningCannotEraseNewerCommand() async throws {
        let listeningGate = RequestGate()
        await listeningGate.arm(after: 1)
        let edge = RuntimeEdge(listeningGate: listeningGate)
        let playKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(playKey),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: { [self] id in resolvedItem(id) }, confirmation: (awake: 10, waking: 15),
            wakingHoldInterval: 0.05
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false,
                                                syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)

        edge.setListening(false)
        edge.setWakeableLanes([Pairing.assistantLane(try #require(Pairing.playKey(playKey)))])
        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        let waking = try #require(fixture.paired.remotePlayback)
        edge.setListening(true)
        await listeningGate.waitUntilEntered()
        let oldConfirmation = Task { await fixture.paired.transportConfirmed(within: .seconds(10)) }
        await Task.yield()

        #expect(await fixture.paired.sendTransport(.pause, for: waking, from: library) == .sent)
        let newer = try #require(fixture.paired.remotePlayback)
        #expect(newer.moving == false)
        await listeningGate.release()
        await oldConfirmation.value

        #expect(fixture.paired.remotePlayback == newer,
                "the cancelled listener belongs to the old applied receipt and cannot clear its replacement")
        #expect(edge.inboxAppendCount() == 2, "the cancelled old attempt must not add its retry")
    }

    @Test("a cancelled waking retry cannot erase a newer command")
    func supersededWakingRetryCannotEraseNewerCommand() async throws {
        let retryGate = RequestGate()
        await retryGate.arm(after: 1)
        let edge = RuntimeEdge(inboxGate: retryGate)
        let playKey = Pairing.newPlayKey()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(playKey),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(
            edge: edge, resolveDisplay: { [self] id in resolvedItem(id) }, confirmation: (awake: 10, waking: 15),
            wakingHoldInterval: 0.05
        )
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let film = MediaIdentifier(550, .movie)
        let tv = try makeTelevision(edge: edge)
        defer { try? FileManager.default.removeItem(atPath: tv.path) }
        #expect(await tv.library.updateProgress(film, to: 0.4, timeSeconds: 900, playing: false,
                                                syncsSoon: false))
        #expect(await tv.sync.sync() != .inactive)
        await fixture.paired.synchronize()
        let library = try #require(fixture.paired.library)
        let paused = try #require(fixture.paired.remotePlayback)

        edge.setListening(false)
        edge.setWakeableLanes([Pairing.assistantLane(try #require(Pairing.playKey(playKey)))])
        #expect(await fixture.paired.sendTransport(.play, for: paused, from: library) == .sent)
        let waking = try #require(fixture.paired.remotePlayback)
        edge.setListening(true)
        await retryGate.waitUntilEntered()
        let oldConfirmation = Task { await fixture.paired.transportConfirmed(within: .seconds(10)) }
        await Task.yield()

        #expect(await fixture.paired.sendTransport(.pause, for: waking, from: library) == .sent)
        let newer = try #require(fixture.paired.remotePlayback)
        #expect(newer.moving == false)
        await retryGate.release()
        await oldConfirmation.value

        #expect(fixture.paired.remotePlayback == newer,
                "the cancelled retry belongs to the old applied receipt and cannot clear its replacement")
        #expect(edge.inboxAppendCount() == 3,
                "the accepted old retry and the newer command are each appended exactly once")
    }

    /// The Live Activity is fed only by `remotePlayback`. Drive it from the TV's real write path: a control-v1 TV
    /// records a playing movie position into the shared log, and the phone's ordinary pull must turn that into an
    /// exact, controllable receipt.
    @Test("a TV's synced playing position becomes a controllable remote playback receipt")
    func syncedTelevisionPositionPublishesRemotePlayback() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { [self] id in resolvedItem(id) })
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.remotePlayback == nil)

        let televisionID = television
        let televisionPath = FileManager.default.temporaryDirectory
            .appending(path: "television-log-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: televisionPath) }
        let televisionLibrary = LibraryModel(store: InMemoryLibraryStore(),
                                             deviceIdentity: { .init(id: televisionID) })
        let televisionSync = try RemoteLibrarySync(
            library: televisionLibrary, http: edge, edgeURL: edgeURL, libraryKey: key,
            deviceIdentity: { .init(id: televisionID) }, statePath: televisionPath, wireVersion: 5
        )
        let film = MediaIdentifier(550, .movie)
        #expect(await televisionLibrary.updateProgress(film, to: 0.4, timeSeconds: 900, playing: true,
                                                       syncsSoon: false))
        #expect(await televisionSync.sync() != .inactive)

        await fixture.paired.synchronize()

        let playback = try #require(fixture.paired.remotePlayback,
                                    "remoteActivity: \(fixture.paired.remoteActivity.map(\.identifier))")
        #expect(playback.target.id == television)
        #expect(playback.identifier == film)
        #expect(playback.title == "Title 550")
        #expect(playback.seconds == 900)
        #expect(playback.isControllable())
        #expect(playback.isPlaying())
    }

    /// While the phone is open, a TV starting a play shows at once: the live loop holds a read on the log and syncs
    /// the moment the TV's position lands, not on its next 30 s tick.
    @Test("an open phone shows a TV's play within moments of the TV's write")
    func heldReadShowsTelevisionPlayAtOnce() async throws {
        let heldRead = RequestGate()
        let edge = RuntimeEdge(heldChangesGate: heldRead)
        defer { Task { await heldRead.release() } }
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { [self] id in resolvedItem(id) })
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        fixture.paired.setPresentationActive(true)
        await fixture.paired.scheduledSyncFinished()
        await heldRead.waitUntilEntered()
        #expect(fixture.paired.remotePlayback == nil)

        let televisionID = television
        let televisionPath = FileManager.default.temporaryDirectory
            .appending(path: "television-held-log-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: televisionPath) }
        let televisionLibrary = LibraryModel(store: InMemoryLibraryStore(),
                                             deviceIdentity: { .init(id: televisionID) })
        let televisionSync = try RemoteLibrarySync(
            library: televisionLibrary, http: edge, edgeURL: edgeURL, libraryKey: key,
            deviceIdentity: { .init(id: televisionID) }, statePath: televisionPath, wireVersion: 5
        )
        let film = MediaIdentifier(550, .movie)
        #expect(await televisionLibrary.updateProgress(film, to: 0.4, timeSeconds: 900, playing: true))
        #expect(await televisionSync.sync() != .inactive)
        let written = ContinuousClock.now
        await heldRead.release()

        while fixture.paired.remotePlayback == nil, ContinuousClock.now - written < .seconds(5) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let playback = try #require(fixture.paired.remotePlayback, "not shown within 5 s of the TV's write")
        #expect(playback.identifier == film)
        #expect(playback.isPlaying())
        #expect(playback.isPlaying(now: playback.lastObservedAt.addingTimeInterval(70)),
                "one lost 30 s save still leaves the held-read publication live until its replacement is observable")
        #expect(!playback.isPlaying(now: playback.lastObservedAt.addingTimeInterval(
            RemotePlays.liveRetention + 1
        )), "an abandoned publication still retires")
        #expect(ContinuousClock.now - written < .seconds(3), "\(ContinuousClock.now - written)")
    }

    /// The same proof for a profile household on a warm relaunch, which first paints the sealed profile with no
    /// play targets and then reconciles: the TV's position must still reach `remotePlayback` afterwards.
    @Test("a warm profile relaunch publishes the TV's synced position as a remote playback receipt")
    func cachedProfileRelaunchPublishesRemotePlayback() async throws {
        let edge = RuntimeEdge()
        let film = MediaIdentifier(550, .movie)
        try injectProfiles(into: edge)
        try injectApprovals([film], kid: kidID, into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let resolve: PairedLibrarySession.DisplayResolver = { [self] id in resolvedItem(id) }
        let first = try await makeSession(edge: edge, resolveDisplay: resolve)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let firstLibrary = try #require(first.paired.library)
        // The iOS shell writes the interface language on launch, which is what seals the warm-launch receipt.
        #expect(await first.paired.setInterfaceLanguage(.english, from: firstLibrary))
        first.paired.deactivate()

        let televisionID = television
        let televisionPath = FileManager.default.temporaryDirectory
            .appending(path: "television-profile-log-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: televisionPath) }
        let televisionLibrary = LibraryModel(store: InMemoryLibraryStore(),
                                             deviceIdentity: { .init(id: televisionID) })
        let televisionSync = try RemoteLibrarySync(
            library: televisionLibrary, http: edge, edgeURL: edgeURL, libraryKey: kidKey,
            deviceIdentity: { .init(id: televisionID) }, statePath: televisionPath, wireVersion: 4
        )
        #expect(await televisionLibrary.updateProgress(film, to: 0.4, timeSeconds: 900, playing: true,
                                                       syncsSoon: false))
        #expect(await televisionSync.sync() != .inactive)

        let relaunched = try await makeSession(edge: edge, root: first.root, resolveDisplay: resolve)
        defer { relaunched.paired.deactivate() }
        let publications = Mutex(0)
        relaunched.paired.onPresentationPublished = { publications.withLock { $0 += 1 } }
        await relaunched.paired.start()
        #expect(publications.withLock { $0 } == 2, "the sealed profile paints first, then the verified one")
        relaunched.paired.setPresentationActive(true)
        await relaunched.paired.synchronize()

        #expect(relaunched.paired.status == .ready)
        #expect(relaunched.paired.activeProfile?.id == kidID)
        #expect(relaunched.paired.playTargets.map(\.id) == [television])
        let playback = try #require(relaunched.paired.remotePlayback,
                                    "remoteActivity: \(relaunched.paired.remoteActivity.map(\.identifier))")
        #expect(playback.target.id == television)
        #expect(playback.identifier == film)
        #expect(playback.isControllable())
    }

    /// A TV finishes an episode and auto-advances while the phone is closed. The relaunched phone's first profile
    /// sync reads those rows before the profile's stores are writable; they must still reach the episode store,
    /// because the log's cursor moves past them and no later pull reads them again.
    @Test("episodes a TV finished while the phone was closed reach the relaunched profile")
    func cachedProfileRelaunchAppliesTelevisionEpisodes() async throws {
        let edge = RuntimeEdge()
        let detail = seriesDetail()
        let series = detail.identifier
        try injectProfiles(into: edge)
        try injectApprovals([series], kid: kidID, into: edge)
        let resolve: PairedLibrarySession.DisplayResolver = { [self] id in resolvedItem(id) }

        let televisionID = television
        let televisionPath = FileManager.default.temporaryDirectory
            .appending(path: "television-episodes-log-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: televisionPath) }
        let televisionEpisodes = try EpisodeLibraryModel(path: ":memory:", deviceID: televisionID)
        let televisionSync = try RemoteLibrarySync(
            library: LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: televisionID) }),
            http: edge, edgeURL: edgeURL, libraryKey: kidKey,
            deviceIdentity: { .init(id: televisionID) }, statePath: televisionPath,
            episodes: televisionEpisodes, wireVersion: 4
        )
        let start = Date().addingTimeInterval(-600)
        #expect(try await televisionEpisodes.record(series: detail.asItem, season: 1, episode: 1, progress: 0.5,
                                                    seconds: 1440, playing: false, at: start))
        #expect(await televisionSync.sync() != .inactive)

        let first = try await makeSession(edge: edge, resolveDisplay: resolve)
        defer { try? FileManager.default.removeItem(at: first.root) }
        await first.paired.start()
        #expect(await first.paired.selectProfile(kidID) == .activated)
        let firstLibrary = try #require(first.paired.library)
        #expect(await first.paired.setInterfaceLanguage(.english, from: firstLibrary))
        let firstEpisodes = try #require(first.paired.episodes)
        #expect(await firstEpisodes.selections(for: series).first { $0.coord.episode == 1 }?.progress == 0.5,
                "the activation's own sync must apply the TV's halfway position")
        first.paired.deactivate()

        // The natural end, then the next episode paused just after it started.
        #expect(try await televisionEpisodes.record(series: detail.asItem, season: 1, episode: 1, progress: 1,
                                                    seconds: 2860, playing: false,
                                                    at: start.addingTimeInterval(300)))
        #expect(try await televisionEpisodes.record(series: detail.asItem, season: 1, episode: 2, progress: 0.004,
                                                    seconds: 11, playing: false,
                                                    at: start.addingTimeInterval(320)))
        #expect(await televisionSync.sync() != .inactive)

        let relaunched = try await makeSession(edge: edge, root: first.root, resolveDisplay: resolve)
        defer { relaunched.paired.deactivate() }
        await relaunched.paired.start()
        #expect(relaunched.paired.activeProfile?.id == kidID)
        let episodes = try #require(relaunched.paired.episodes)
        let selections = await episodes.selections(for: series)
        #expect(selections.first { $0.coord.episode == 1 }?.isWatched == true, "\(selections)")

        let library = try #require(relaunched.paired.library)
        #expect(await relaunched.paired.noteEpisodeDetail(detail, in: episodes, from: library))
        let entry = try #require(await episodes.continueEntry(for: series, library: []))
        #expect(entry.target.episode == EpisodeCoord(season: 1, episode: 2))
    }

    @Test("a play-only TV never publishes a transport receipt")
    func legacyTargetHasNoTransport() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)

        #expect(await fixture.paired.sendPlay(
            PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil),
            to: television, from: library
        ) == .sent)
        #expect(fixture.paired.remotePlayback == nil)
        #expect(edge.inboxAppendCount() == 1)
    }

    @Test("a second exact unknown writer suppresses the live control projection")
    func ambiguousRemotePlaybackFailsClosed() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let title = MediaIdentifier(550, .movie)
        var plays = RemotePlays()
        plays.saw([
            .init(device: television, at: now, identifier: title),
            .init(device: "ffeeddccbbaa9988", at: now + 1, identifier: title),
        ])
        let target = LibraryDeviceDirectory.Device(
            id: television, name: "Living room", kind: "tv", seen: now,
            controlVersion: 2
        )
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            plays, targets: [target], now: now + 2
        ) == nil)

        var one = RemotePlays()
        one.saw([.init(device: television, at: now, identifier: title)])
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            one, targets: [target], now: now + 2
        )?.device == television)
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            one, targets: [target], now: now + RemotePlays.controlRetention
        )?.device == television, "a paused exact target remains receiver-guarded at the ten-minute boundary")
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            one, targets: [target], now: now + RemotePlays.controlRetention + 1
        ) == nil)

        var activeWins = RemotePlays()
        activeWins.saw([
            .init(device: television, at: now, identifier: title),
            .init(device: "ffeeddccbbaa9988", at: now - RemotePlays.gap - 1, identifier: title),
        ])
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            activeWins, targets: [target], now: now + 1
        )?.device == television)

        var dormant = RemotePlays()
        dormant.saw([
            .init(device: television, at: now - RemotePlays.gap - 1, identifier: title),
            .init(device: "ffeeddccbbaa9988", at: now - RemotePlays.gap - 2, identifier: title),
        ])
        #expect(PairedLibrarySession.unambiguousRemoteControlPlay(
            dormant, targets: [target], now: now
        ) == nil, "multiple paused candidates remain ambiguous")
    }

    @Test("all authorized live writers remain visible when controls are ambiguous")
    func multipleRemoteActivityRemainsVisible() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let now = Date()
        var positions = RemotePlays()
        positions.saw([
            .init(device: television, at: now, identifier: MediaIdentifier(550, .movie),
                  fraction: 0.2, seconds: 300),
            .init(device: "browser", at: now + 0.1, identifier: MediaIdentifier(603, .movie),
                  fraction: 0.4, seconds: 700),
        ])
        fixture.paired.publishRemotePlaybackForTesting(
            positions,
            titles: [MediaIdentifier(550, .movie): "Fight Club", MediaIdentifier(603, .movie): "The Matrix"],
            in: library
        )

        #expect(fixture.paired.remoteActivity.map(\.identifier).count == 2)
        #expect(Set(fixture.paired.remoteActivity.map(\.identifier))
            == Set([MediaIdentifier(550, .movie), MediaIdentifier(603, .movie)]))
        #expect(fixture.paired.remotePlayback == nil,
                "multiple live writers remain visible but never produce an ambiguous command target")
    }

    @Test("episode writes require the exact active projection and repair title parity")
    func episodeMutationAuthority() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let detail = seriesDetail()
        let initialRevision = fixture.paired.episodeRevision

        #expect(await fixture.paired.noteEpisodeDetail(detail, in: episodes, from: library))
        #expect(await fixture.paired.markSeriesWatched(detail, in: episodes, from: library))
        #expect(library.isWatched(detail.identifier))
        #expect(fixture.paired.episodeRevision > initialRevision)
        #expect(await episodes.seriesState(for: detail.identifier)?.isComplete == true)

        let retired = try EpisodeLibraryModel(path: ":memory:", deviceID: mobile)
        #expect(!(await fixture.paired.unwatchSeries(detail.identifier, in: retired, from: library)))
        #expect(await episodes.seriesState(for: detail.identifier)?.isComplete == true)

        #expect(await fixture.paired.unwatchSeries(detail.identifier, in: episodes, from: library))
        #expect(!library.isWatched(detail.identifier))
        #expect(await episodes.seriesState(for: detail.identifier)?.watchedCount == 0)

        let remoteDate = Date(timeIntervalSince1970: 4_000_000_000)
        #expect(await episodes.merge(episodes: [
            EpisodeState(series: detail.identifier, season: 1, episode: 1,
                         progress: 1, progressAt: remoteDate),
            EpisodeState(series: detail.identifier, season: 1, episode: 2,
                         progress: 1, progressAt: remoteDate),
        ], extras: [:]))
        let libraryPath = fixture.root.appending(path: fixture.paired.namespaceID)
            .appending(path: "library.sqlite").path
        #expect(await executeSQLite(
            "CREATE TRIGGER reject_hydrated_title BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'hydrated title refused'); END;",
            path: libraryPath, after: fixture.paired
        ))
        #expect(!(await fixture.paired.noteEpisodeDetail(detail, in: episodes, from: library)),
                "hydration must report a refused title-level parity write")
        #expect(!library.isWatched(detail.identifier))
        #expect(await executeSQLite("DROP TRIGGER reject_hydrated_title;", path: libraryPath, after: fixture.paired))
        #expect(await fixture.paired.noteEpisodeDetail(detail, in: episodes, from: library))
        #expect(library.isWatched(detail.identifier),
                "retry must repair title parity even when metadata is already cached")

        #expect(await executeSQLite(
            "CREATE TRIGGER reject_title_reset BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'title reset refused'); END;",
            path: libraryPath, after: fixture.paired
        ))
        #expect(!(await fixture.paired.unwatchSeries(detail.identifier, in: episodes, from: library)),
                "episode success plus a refused title write must remain visibly retryable")
        #expect(library.isWatched(detail.identifier))
        #expect(await episodes.seriesState(for: detail.identifier)?.watchedCount == 0,
                "the first attempt may have durably cleared episodes")
        #expect(await executeSQLite("DROP TRIGGER reject_title_reset;", path: libraryPath, after: fixture.paired))
        #expect(await fixture.paired.unwatchSeries(detail.identifier, in: episodes, from: library),
                "Retry must finish the desired title state after the partial episode commit")
        #expect(!library.isWatched(detail.identifier))

        #expect(await fixture.paired.markSeriesWatched(detail, in: episodes, from: library))
        #expect(library.isWatched(detail.identifier))

        #expect(await episodes.merge(episodes: [
            EpisodeState(series: detail.identifier, season: 1, episode: 2,
                         unwatchedAt: remoteDate.addingTimeInterval(1)),
        ], extras: [:]))
        #expect(await fixture.paired.noteEpisodeDetail(detail, in: episodes, from: library))
        #expect(library.isWatched(detail.identifier),
                "passive metadata hydration must preserve explicit title-level watched intent")
    }

    /// The same rule tvOS follows (SeriesWatchedCascadeTests, "seasons follow completeness").
    @Test("season marks follow completeness: the last season completes the series, any unwatch clears it")
    func seasonMarksFollowCompleteness() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let base = seriesDetail()
        let detail = MediaDetail(
            identifier: base.identifier, title: base.title, overview: "", tagline: nil,
            posterPath: base.posterPath, backdropPath: nil, voteAverage: 9, releaseDate: nil,
            genres: [], runtime: 48, status: "Ended", homepage: nil,
            seasons: base.seasons + [Season(id: TMDBID(2), seasonNumber: 2, name: "Season 2", overview: "",
                                            posterPath: nil, episodeCount: 2, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 2, episode: 2)
        )

        #expect(await fixture.paired.markSeasonWatched(1, detail: detail, in: episodes, from: library))
        #expect(!library.isWatched(detail.identifier))
        #expect(await fixture.paired.markSeasonWatched(2, detail: detail, in: episodes, from: library))
        #expect(library.isWatched(detail.identifier), "every aired episode is watched, so the series is")

        #expect(await fixture.paired.unwatchSeason(2, detail: detail, in: episodes, from: library))
        #expect(!library.isWatched(detail.identifier), "unwatching a season clears the series flag")
        #expect(await episodes.selections(for: detail.identifier)
            .filter { $0.coord.season == 1 }.allSatisfy { $0.progress >= 1 })
    }

    // Each refusal, its observable partial state and its retry stay together in one session.
    @Test("episode and season mutations retry a refused title-level parity write")
    // swiftlint:disable:next function_body_length
    func episodeMutationRetriesPartialTitleWrite() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let detail = seriesDetail()
        let path = fixture.root.appending(path: fixture.paired.namespaceID)
            .appending(path: "library.sqlite").path
        func ddl(_ sql: String) async -> Bool { await executeSQLite(sql, path: path, after: fixture.paired) }
        #expect(await fixture.paired.noteEpisodeDetail(detail, in: episodes, from: library))

        #expect(await fixture.paired.setEpisodeWatched(
            true, series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 1),
            in: episodes, from: library
        ))
        #expect(await ddl(
            "CREATE TRIGGER reject_episode_title BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'title parity refused'); END;"
        ))
        #expect(!(await fixture.paired.setEpisodeWatched(
            true, series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 2),
            in: episodes, from: library
        )), "the final episode may commit, but a refused title Seen write remains retryable")
        #expect(await episodes.seriesState(for: detail.identifier)?.isComplete == true)
        #expect(!library.isWatched(detail.identifier))
        #expect(await ddl("DROP TRIGGER reject_episode_title;"))
        #expect(await fixture.paired.setEpisodeWatched(
            true, series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 2),
            in: episodes, from: library
        ), "Retry completes title parity even when the episode row already has the desired state")
        #expect(library.isWatched(detail.identifier))

        #expect(await ddl(
            "CREATE TRIGGER reject_episode_unwatch BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'title unwatch refused'); END;"
        ))
        #expect(!(await fixture.paired.setEpisodeWatched(
            false, series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 2),
            in: episodes, from: library
        )), "an incomplete series cannot report success while its title remains Seen")
        #expect(await episodes.seriesState(for: detail.identifier)?.isComplete == false)
        #expect(library.isWatched(detail.identifier))
        #expect(await ddl("DROP TRIGGER reject_episode_unwatch;"))
        #expect(await fixture.paired.setEpisodeWatched(
            false, series: detail.asItem, coord: EpisodeCoord(season: 1, episode: 2),
            in: episodes, from: library
        ))
        #expect(!library.isWatched(detail.identifier))

        #expect(await fixture.paired.unwatchSeries(detail.identifier, in: episodes, from: library))
        #expect(await ddl(
            "CREATE TRIGGER reject_season_title BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'season title refused'); END;"
        ))
        #expect(!(await fixture.paired.markSeasonWatched(
            1, detail: detail, in: episodes, from: library
        )), "bulk season success includes its title-level completeness write")
        #expect(await episodes.seriesState(for: detail.identifier)?.isComplete == true)
        #expect(!library.isWatched(detail.identifier))
        #expect(await ddl("DROP TRIGGER reject_season_title;"))
        #expect(await fixture.paired.markSeasonWatched(
            1, detail: detail, in: episodes, from: library
        ))
        #expect(library.isWatched(detail.identifier))
    }

    @Test("periodic episode playback saves schedule household convergence")
    func periodicEpisodePlaybackSchedulesSync() async throws {
        let edge = RuntimeEdge()
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let episodes = try #require(fixture.paired.episodes)
        let batchesBeforePlayback = edge.batchCount()

        #expect(await fixture.paired.recordEpisodePlayback(
            series: seriesDetail().asItem, coord: EpisodeCoord(season: 1, episode: 1),
            progress: 0.4, seconds: 900, schedulesImmediately: false,
            in: episodes, from: library
        ))
        // The debounced sync itself, not a deadline: under load the sync could outlast a fixed wait.
        await fixture.paired.scheduledSyncFinished()

        #expect(edge.batchCount() > batchesBeforePlayback,
                "periodic progress must leave the device instead of waiting for dismissal")
    }

    @Test("profile switching cancels a suspended transport and clears its receipt")
    func profileSwitchCancelsTransport() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(inboxGate: gate)
        try injectProfiles(sourceKidAge: 12, into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(sourceKidID) == .activated)
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 1396, mediaType: .tv, title: "Breaking Bad", season: 2, episode: 3)
        let play = Task { await fixture.paired.sendPlay(push, to: television, from: library) }
        await gate.waitUntilEntered()
        await gate.release()
        #expect(await play.value == .sent)
        let playback = try publishRemotePlayback(push, in: fixture.paired, library: library)

        // The current quiet-sync path no longer emits two preparatory inbox requests here; suspend the transport
        // request itself so the profile switch can prove it cancels that exact in-flight dispatch.
        await gate.arm()
        let transport = Task { await fixture.paired.sendTransport(.pause, for: playback, from: library) }
        await gate.waitUntilEntered()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        await gate.release()

        #expect(await transport.value == .unavailable)
        #expect(fixture.paired.remotePlayback == nil)
        #expect(fixture.paired.library !== library)
    }

    @Test("caller cancellation suppresses a suspended transport completion")
    func callerCancellationCancelsTransport() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(inboxGate: gate)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)
        let play = Task { await fixture.paired.sendPlay(push, to: television, from: library) }
        await gate.waitUntilEntered()
        await gate.release()
        #expect(await play.value == .sent)
        let playback = try publishRemotePlayback(push, in: fixture.paired, library: library)

        await gate.arm()
        let transport = Task { await fixture.paired.sendTransport(.play, for: playback, from: library) }
        await gate.waitUntilEntered()
        transport.cancel()
        await gate.release()

        #expect(await transport.value == .unavailable)
        #expect(fixture.paired.remotePlayback == playback,
                "cancelling one command does not invent evidence that the TV stopped the title")
    }

    @Test("target removal cancels an in-flight dispatch and suppresses stale success")
    func targetRemovalCancelsDispatch() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(inboxGate: gate)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)
        let dispatch = Task { await fixture.paired.sendPlay(push, to: television, from: library) }
        await gate.waitUntilEntered()

        #expect(await fixture.paired.removeDevice(television))
        await gate.release()
        #expect(await dispatch.value == .unavailable)
        #expect(fixture.paired.playTargets.isEmpty)
        #expect(edge.inboxAppendCount() == 1,
                "the already-authorized append may have begun, but removal must cancel its local completion")
    }

    @Test("deactivation cancels an in-flight dispatch and clears every target")
    func deactivationCancelsDispatch() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(inboxGate: gate)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)
        let dispatch = Task { await fixture.paired.sendPlay(push, to: television, from: library) }
        await gate.waitUntilEntered()

        fixture.paired.deactivate()
        await gate.release()
        #expect(await dispatch.value == .unavailable)
        #expect(fixture.paired.playTargets.isEmpty)
    }

    @Test("same-profile revocation fences an in-flight remote play completion")
    func policyRevocationFencesRemoteDispatch() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(inboxGate: gate)
        let title = MediaIdentifier(550, .movie)
        try injectProfiles(into: edge)
        try injectApprovals([title], kid: kidID, into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let lease = try #require(library.presentationLease(for: title))
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)

        await gate.arm()
        let dispatch = Task {
            await fixture.paired.sendPlay(
                push, to: television, from: library, whilePresenting: lease
            )
        }
        await gate.waitUntilEntered()
        try injectApprovals([], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        await gate.release()

        #expect(await dispatch.value == .unavailable)
        #expect(fixture.paired.remotePlayback == nil)
        #expect(!library.permitsPresentation(lease))
    }

    @Test("approval revocation clears retained remote playback before a held activity sync")
    func policyRevocationSynchronouslyClearsRemotePlayback() async throws {
        let edge = RuntimeEdge()
        let title = MediaIdentifier(550, .movie)
        try injectProfiles(into: edge)
        try injectApprovals([title], kid: kidID, into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        let push = PlayPush(tmdbId: 550, mediaType: .movie, title: "Fight Club", season: nil, episode: nil)
        _ = try publishRemotePlayback(push, in: fixture.paired, library: library)
        #expect(fixture.paired.remotePlayback?.identifier == title)
        #expect(fixture.paired.remoteActivity.map(\.identifier) == [title])
        let activityRetirements = Mutex(0)
        fixture.paired.onRemotePlaybackAuthorityChanged = { activityRetirements.withLock { $0 += 1 } }

        let authorizationGate = RequestGate()
        fixture.paired.afterPresentationAuthorizationForTesting = {
            await authorizationGate.hold()
        }
        try injectApprovals([], kid: kidID, into: edge)
        let syncing = Task { await fixture.paired.synchronize() }
        await authorizationGate.waitUntilEntered()

        #expect(!library.permitsPresentation(title), "the narrowed authority is installed at this held point")
        #expect(fixture.paired.remotePlayback == nil,
                "Live Activity authority must retire in the authorization turn, before activity I/O resumes")
        #expect(fixture.paired.remoteActivity.isEmpty)
        #expect(activityRetirements.withLock { $0 } == 1,
                "the mobile shell receives an immediate ActivityKit retirement signal")
        await authorizationGate.release()
        await syncing.value
        fixture.paired.afterPresentationAuthorizationForTesting = nil
        #expect(fixture.paired.remotePlayback == nil)
        #expect(fixture.paired.remoteActivity.isEmpty)
    }

    @Test("revocation during remote title resolution cannot republish playback")
    func policyRevocationFencesRemotePublicationAwait() async throws {
        let displayGate = RequestGate()
        let edge = RuntimeEdge()
        let title = MediaIdentifier(550, .movie)
        try injectProfiles(into: edge)
        try injectApprovals([title], kid: kidID, into: edge)
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).control": .int(1),
        ], into: edge)
        let fixture = try await makeSession(edge: edge, resolveDisplay: { id in
            await displayGate.hold()
            return MediaItem(
                identifier: id, title: "Old authorized title", overview: "", posterPath: "/old.jpg",
                backdropPath: nil, voteAverage: 0, releaseDate: nil
            )
        })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let library = try #require(fixture.paired.library)
        var positions = RemotePlays()
        positions.saw([.init(
            device: television, at: Date(), identifier: title, fraction: 0.4, seconds: 900
        )])

        let publishing = Task {
            await fixture.paired.publishRemotePlaybackThroughProductionPathForTesting(
                positions, in: library
            )
        }
        await displayGate.waitUntilEntered()
        try injectApprovals([], kid: kidID, into: edge)
        await fixture.paired.synchronize()
        await displayGate.release()
        await publishing.value

        #expect(fixture.paired.remotePlayback == nil)
        #expect(fixture.paired.remoteActivity.isEmpty,
                "metadata returned after revocation must not recreate visible playback or an ActivityKit receipt")
    }

    @Test("selection returns busy instead of overlapping an owned control pass")
    func selectionDoesNotOverlapControl() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()

        #expect(await fixture.paired.selectProfile(kidID) == .busy)
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .profileSelectionRequired)
    }

    @Test("profile selection cannot race a suspended legacy activity opening")
    func selectionCannotOpenFromLegacyTopology() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let initial = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await initial.value
        #expect(fixture.paired.status == .ready)

        await gate.arm()
        let reopening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        // The latest control client may reach the network during the control recheck or during legacy activity.
        // Either state is closed to selection; a control pass reports busy, while the legacy pass reports unavailable.
        #expect(fixture.paired.status == .checkingHousehold || fixture.paired.status == .syncingLegacyLibrary)
        let selection = await fixture.paired.selectProfile(kidID)
        #expect(selection == .busy || selection == .unavailable)
        await gate.release()
        await reopening.value
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.activeProfile == nil)
    }

    @Test("a changed profile fingerprint at the second control pass is never published or saved")
    func secondPassFingerprintFence() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .profileSelectionRequired)

        await gate.arm(after: 1)
        let selecting = Task { await fixture.paired.selectProfile(kidID) }
        await gate.waitUntilEntered()
        try injectProfiles(kidLibraryKey: Data(repeating: 0x33, count: 32), into: edge)
        await gate.release()

        #expect(await selecting.value == .unavailable)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
        fixture.paired.deactivate()
        let relaunched = try await makeSession(edge: edge, root: fixture.root)
        await relaunched.paired.start()
        #expect(relaunched.paired.status == .profileSelectionRequired,
                "the rejected candidate must not leave a sticky marker")
    }

    @Test("Owner PIN authority is reverified at the second control pass")
    func secondPassPINFence() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let oldPIN = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 7, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(oldPIN)], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value

        await gate.arm(after: 2)
        let selecting = Task { await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") }
        await gate.waitUntilEntered()
        let newPIN = ParentalPINCredential.hashPIN("5678", salt: Data(repeating: 8, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(newPIN)],
                           now: Date(timeIntervalSince1970: 2), into: edge)
        await gate.release()

        #expect(await selecting.value == .incorrectPIN)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
    }

    @Test("a PIN created after the sole-Owner exception must authorize the second pass")
    func secondPassRevokesSoleOwnerPINException() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(includeKid: false, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value

        await gate.arm(after: 2)
        let selecting = Task { await fixture.paired.selectProfile(ownerID) }
        await gate.waitUntilEntered()
        let stored = ParentalPINCredential.hashPIN("5678", salt: Data(repeating: 8, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(stored)],
                           now: Date(timeIntervalSince1970: 2), into: edge)
        await gate.release()

        #expect(await selecting.value == .pinRequired)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
    }

    @Test("the no-PIN Owner exception is recounted at the second pass")
    func secondPassRecountsSoleOwner() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(includeKid: false, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value

        await gate.arm(after: 2)
        let selecting = Task { await fixture.paired.selectProfile(ownerID) }
        await gate.waitUntilEntered()
        try injectProfiles(includeKid: false, includeAdult: true, into: edge)
        await gate.release()

        #expect(await selecting.value == .pinRequired)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
    }

    @Test("a Kid source policy cannot drift into an ungated relaxation on the second pass")
    func secondPassFencesKidSourcePolicy() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(sourceKidAge: 12, into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(await fixture.paired.selectProfile(sourceKidID) == .activated)

        await gate.arm(after: 2)
        let selecting = Task { await fixture.paired.selectProfile(kidID) }
        await gate.waitUntilEntered()
        try injectProfiles(sourceKidAge: 5, into: edge)
        await gate.release()

        #expect(await selecting.value == .unavailable)
        #expect(fixture.paired.activeProfile == nil)
        #expect(fixture.paired.library == nil)
    }

    @Test("safe device projection and mutations converge through the shared session")
    func devicesAndMutations() async throws {
        let edge = RuntimeEdge()
        try injectDevices([
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).seen": .int(2_000),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(television).pending": .stringArray(["https://private.example/addon?key=secret"]),
            "\(television).future": .string("preserve until removed"),
        ], into: edge)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.paired.start()
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.localDeviceID == mobile)
        let televisionProjection = try #require(fixture.paired.devices.first { $0.id == television })
        #expect(televisionProjection.name == "Living room")
        #expect(televisionProjection.pendingCount == 1)

        #expect(await fixture.paired.renameLocalDevice("  Pocket Den  "))
        #expect(fixture.paired.devices.first?.name == "Pocket Den")
        #expect(!(await fixture.paired.removeDevice(mobile)))
        #expect(await fixture.paired.removeDevice(television))
        #expect(!fixture.paired.devices.contains { $0.id == television })
        await fixture.paired.synchronize()
        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.devices.first?.name == "Pocket Den")
        #expect(!fixture.paired.devices.contains { $0.id == television })
    }

    @Test("an activity-time topology change closes legacy activity before write")
    func closesOnTopologyChange() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .ready)
        let model = try #require(fixture.paired.library)
        await model.addToWatchlist(item(550, "Fight Club"))

        await gate.arm(after: 1) // let control confirm legacy, then hold the activity pull
        await gate.waitUntilEntered()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let invalid = try LibraryWire.seal(Data(#"{"format":4,"kind":"profiles","schema":1}"#.utf8),
                                           name: "profiles", keys: keys)
        edge.inject(k: invalid.k, v: invalid.v)
        await gate.release()
        await fixture.paired.synchronize()

        #expect(fixture.paired.status == .invalidProfileDirectory)
        #expect(fixture.paired.library == nil)
        #expect(!edge.containsDocument(named: "title:movie:550", keys: keys),
                "the queued legacy edit must not cross a changed topology")
    }

    @Test("changes coalesce while the control pull is held")
    func singleFlight() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .ready)

        await gate.arm()
        let model = try #require(fixture.paired.library)
        await model.addToWatchlist(item(550, "Fight Club"))
        await gate.waitUntilEntered()
        await model.addToWatchlist(item(603, "The Matrix"))
        await gate.release()
        await fixture.paired.synchronize()

        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        #expect(fixture.paired.status == .ready)
        #expect(edge.containsDocument(named: "title:movie:550", keys: keys))
        #expect(edge.containsDocument(named: "title:movie:603", keys: keys))
    }

    @Test("concurrent synchronize callers share one owned pass")
    func concurrentSynchronizeIsSingleFlight() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .ready)

        await gate.arm()
        let first = Task { await fixture.paired.synchronize() }
        await gate.waitUntilEntered()
        let second = Task { await fixture.paired.synchronize() }
        await gate.release()
        await first.value
        await second.value

        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.library != nil)
    }

    @Test("assistant Web return joins the root foreground pass instead of queuing another")
    func foregroundSynchronizationIsSingleFlight() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        #expect(fixture.paired.status == .ready)
        // Startup owns one independent playback-receipt drain. Join it before measuring only the foreground owner.
        await fixture.paired.playbackReceiptPollFinishedForTesting()

        let baselineBefore = edge.changesRequestCount()
        await gate.arm()
        fixture.paired.syncOnForeground()
        await gate.waitUntilEntered()
        await gate.release()
        await fixture.paired.scheduledSyncFinished()
        let onePassRequests = edge.changesRequestCount() - baselineBefore
        #expect(onePassRequests > 0)

        let joinedBefore = edge.changesRequestCount()
        await gate.arm()
        fixture.paired.syncOnForeground()
        await gate.waitUntilEntered()
        let surface = Task { await fixture.paired.synchronizeWithForeground() }
        await Task.yield()
        await gate.release()
        await surface.value

        #expect(fixture.paired.status == .ready)
        #expect(fixture.paired.library != nil)
        #expect(edge.changesRequestCount() - joinedBefore == onePassRequests,
                "joining from the mounted assistant surface must not add a second foreground pass")
    }

    @Test("coming to the front makes one pass: the presentation change, the wake and the root's refresh share it")
    func foregroundTransitionIsOnePass() async throws {
        // The live playback poll's held read stays held, so it never asks for a pass of its own.
        let heldRead = RequestGate()
        let edge = RuntimeEdge(heldChangesGate: heldRead)
        defer { Task { await heldRead.release() } }
        let fixture = try await makeSession(edge: edge)
        defer { fixture.paired.deactivate(); try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.paired.start()
        #expect(fixture.paired.status == .ready)
        await fixture.paired.scheduledSyncFinished()

        // MobileRootView, coming to the front: presentation turns active, the remote-activity wake joins its pass,
        // then the root refreshes. Each return to the front is one pass, the second included.
        for _ in 0..<2 {
            let before = fixture.paired.scheduledPassesForTesting
            fixture.paired.setPresentationActive(true)
            await fixture.paired.synchronizeWithForeground()
            fixture.paired.syncOnForeground()
            await fixture.paired.scheduledSyncFinished()
            #expect(fixture.paired.scheduledPassesForTesting - before == 1, "one return to the front is one pass")
            fixture.paired.setPresentationActive(false)
        }
    }

    @Test("settings remain published while a replacement sync is in flight")
    func settingsDoNotFlashDefaultsDuringSync() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let opening = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await opening.value
        let published = try #require(fixture.paired.playbackPreferences)

        await gate.arm()
        let syncing = Task { await fixture.paired.synchronize() }
        await gate.waitUntilEntered()
        #expect(fixture.paired.playbackPreferences == published,
                "controls must not render defaults while authenticated settings are revalidated")
        await gate.release()
        await syncing.value
        #expect(fixture.paired.playbackPreferences == published)
    }

    @Test("a superseded control pass cannot republish PIN authority")
    func supersededControlCannotPublishAuthority() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let fixture = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let older = Task { await fixture.paired.start() }
        await gate.waitUntilEntered()
        let newer = Task { await fixture.paired.start() }
        await newer.value
        #expect(fixture.paired.status == .unavailable)
        await gate.release()
        await older.value

        #expect(fixture.paired.status == .unavailable)
        #expect(fixture.paired.ownerPINVerification("") == .unavailable)
    }

    private func publishRemotePlayback(
        _ push: PlayPush, in session: PairedLibrarySession, library: LibraryModel
    ) throws -> PairedLibrarySession.RemotePlayback {
        var positions = RemotePlays()
        positions.saw([.init(
            device: television, at: Date(), identifier: push.identifier,
            season: push.season, episode: push.episode, fraction: 0.4, seconds: 900
        )])
        session.publishRemotePlaybackForTesting(positions, titles: [push.identifier: push.title], in: library)
        return try #require(session.remotePlayback)
    }

    func makeSession(edge: RuntimeEdge, root suppliedRoot: URL? = nil,
                     http suppliedHTTP: (any HTTPClient)? = nil,
                     resolveDisplay: PairedLibrarySession.DisplayResolver? = nil,
                     resolveDetail: PairedLibrarySession.DetailResolver? = nil,
                     resolveMaturity: PairedLibrarySession.MaturityResolver? = nil,
                     secureStore: any SecureStore = InMemorySecureStore(),
                     simklClientID: String = "",
                     jobsHTTP: (any HTTPClient)? = nil,
                     persistSession: Bool = false,
                     confirmation: (awake: TimeInterval, waking: TimeInterval) = (
                         PairedLibrarySession.RemotePlayback.awakeConfirmation,
                         PairedLibrarySession.RemotePlayback.wakingConfirmation
                     ),
                     wakingHoldInterval: TimeInterval = 3)
        async throws -> (paired: PairedLibrarySession, root: URL) {
        let session = try #require(HouseholdSession(
            host: "Living room", hostDeviceID: nil, linkKey: Data(repeating: 0x11, count: 32), libraryKey: key
        ))
        let root = suppliedRoot ?? FileManager.default.temporaryDirectory.appending(path: "paired-session-\(UUID())")
        let directory = root.appending(path: PairedLibrarySession.namespaceID(for: session))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if persistSession { #expect(HouseholdSessionStore(secure: secureStore).save(session)) }
        let http = suppliedHTTP ?? edge
        return (try await PairedLibrarySession(
            session: session, http: http, edgeURL: edgeURL, stateDirectory: directory,
            deviceIdentity: .init(id: mobile), deviceName: "iPhone", resolveDisplay: resolveDisplay,
            resolveDetail: resolveDetail, resolveMaturity: resolveMaturity, secureStore: secureStore,
            simklClientID: simklClientID,
            jobsHTTP: jobsHTTP,
            // The scheduled sync's 350 ms debounce elapses at once: no test here is about its length, and every
            // activity change would otherwise wait it out for real.
            sleep: { _ in await Task.yield() }, transportConfirmation: confirmation,
            wakingHoldInterval: wakingHoldInterval
        ), root)
    }

    /// A control-v1 TV writing its positions into the same shared log through the real sync path.
    private struct Television {
        let library: LibraryModel
        let sync: RemoteLibrarySync
        let path: String
    }

    private func makeTelevision(edge: RuntimeEdge) throws -> Television {
        let televisionID = television
        let path = FileManager.default.temporaryDirectory.appending(path: "television-log-\(UUID()).sqlite").path
        let library = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: televisionID) })
        let sync = try RemoteLibrarySync(
            library: library, http: edge, edgeURL: edgeURL, libraryKey: key,
            deviceIdentity: { .init(id: televisionID) }, statePath: path, wireVersion: 5
        )
        return Television(library: library, sync: sync, path: path)
    }

    private func listedRecord(_ id: Int) -> LibraryRecord {
        let base = LibraryRecord(
            id: MediaIdentifier(id, .movie), addedAt: Date(timeIntervalSince1970: 1),
            at: Date(timeIntervalSince1970: 1)
        )
        return LibraryStateMachine.addToWatchlist(base, at: Date(timeIntervalSince1970: 2))
    }

    nonisolated private func resolvedItem(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Title \(id.id.rawValue)", overview: "",
                  posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil,
                  voteAverage: 8, releaseDate: nil)
    }

    private func injectDevices(_ values: [String: ConfigValue], into edge: RuntimeEdge,
                               now: Date = Date(timeIntervalSince1970: 1)) throws {
        try injectSettings(name: "devices", values: values, now: now, into: edge)
    }

    func injectSettings(name: String, values: [String: ConfigValue],
                        now: Date = Date(timeIntervalSince1970: 1),
                        into edge: RuntimeEdge) throws {
        let row = SettingsRow(name: name, managed: values.mapValues(Optional.some),
                              device: television, known: nil, now: now)
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let sealed = try LibraryWire.seal(.settings(row), keys: keys)
        edge.inject(k: sealed.k, v: sealed.v)
    }

    func injectProfiles(kidLibraryKey: Data? = nil, includeKid: Bool = true,
                        includeAdult: Bool = false, sourceKidAge: Int? = nil,
                        ownerAge: Int? = nil, ownerUnknown: String = "allow",
                        into edge: RuntimeEdge) throws {
        let currentKidKey = kidLibraryKey ?? kidKey
        let owner = profileEntry(id: ownerID.rawValue, role: "owner", name: "Alex", key: ownerKey,
                                 age: ownerAge.map(String.init) ?? "null", unknown: ownerUnknown, clock: 1)
        var profiles = "\"\(ownerID.rawValue)\":\(owner)"
        if includeKid {
            let kid = profileEntry(id: kidID.rawValue, role: "kid", name: "Kids", key: currentKidKey,
                                   age: "9", unknown: "block", clock: 10)
            profiles += ",\"\(kidID.rawValue)\":\(kid)"
        }
        if includeAdult {
            let adult = profileEntry(id: adultID.rawValue, role: "adult", name: "Guest",
                                     key: Data(repeating: 0x33, count: 32),
                                     age: "null", unknown: "allow", clock: 20)
            profiles += ",\"\(adultID.rawValue)\":\(adult)"
        }
        if let sourceKidAge {
            let sourceKid = profileEntry(id: sourceKidID.rawValue, role: "kid", name: "Teens",
                                         key: Data(repeating: 0x44, count: 32),
                                         age: String(sourceKidAge), unknown: "block", clock: 30)
            profiles += ",\"\(sourceKidID.rawValue)\":\(sourceKid)"
        }
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID.rawValue)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID.rawValue)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{\(profiles)}}
        """
        let source = Data(json.utf8)
        var compressed = [UInt8](repeating: 0, count: max(4_096, source.count * 2))
        let written = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count,
                                      bytes.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                      nil, COMPRESSION_ZLIB)
        }
        try #require(written > 0)
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let sealed = try LibraryWire.seal(Data([0]) + compressed.prefix(written), name: "profiles", keys: keys)
        edge.inject(k: sealed.k, v: sealed.v)
    }

    func injectApprovals(_ ids: Set<MediaIdentifier>, kid: ProfileDirectory.ProfileID,
                         into edge: RuntimeEdge) throws {
        let approvals = ids.reduce(into: [String: JSONValue]()) { values, id in
            values["\(id.mediaType.rawValue):\(id.id.rawValue)"] = .object([
                "value": .string("allow"),
                "at": .array([.number(50), .number(0), .string("a1b2c3d4e5f60718")]),
            ])
        }
        let document = JSONValue.object([
            "format": .number(4), "kind": .string("kid-title-approvals"),
            "schema": .number(1), "kid": .string(kid.rawValue), "approvals": .object(approvals),
        ])
        let source = try JSONEncoder().encode(document)
        var compressed = [UInt8](repeating: 0, count: max(4_096, source.count * 2))
        let written = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count,
                                      bytes.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                      nil, COMPRESSION_ZLIB)
        }
        try #require(written > 0)
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let sealed = try LibraryWire.seal(
            Data([0]) + compressed.prefix(written), name: KidTitleApprovals.logicalName(kid: kid.rawValue), keys: keys
        )
        edge.inject(k: sealed.k, v: sealed.v)
    }

    /// The Kid's approved titles as the household log holds them, read through den-core's validation.
    private func storedApprovals(in edge: RuntimeEdge) throws -> Set<MediaIdentifier> {
        let opened = edge.opened(keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)))
        let directory = try #require(opened.lazy.compactMap { entry -> ProfileDirectory? in
            if case .profileDirectory(let directory) = entry { return directory }
            return nil
        }.first)
        var allowed = Set<MediaIdentifier>()
        for case .kidTitleApprovals(let kid, let document) in opened where kid == kidID.rawValue {
            allowed.formUnion(try KidTitleApprovals.read(document, directory: directory).allowed)
        }
        return allowed
    }

    // swiftlint:disable:next function_parameter_count
    private func profileEntry(id: String, role: String, name: String, key: Data,
                              age: String, unknown: String, clock: Int) -> String {
        let encodedKey = key.base64EncodedString()
        return """
        {"id":"\(id)","role":"\(role)",
         "display":{"value":{"name":"\(name)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(encodedKey)"},
                    "at":[\(clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},
                   "at":[\(clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    func item(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: "/\(id).jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
    }

    nonisolated private func maturityEvidence(minimumAge: Int?, eligible: Bool? = nil) -> AtlasTitleMaturity {
        AtlasTitleMaturity(minimumAge: minimumAge, ratings: [], eligible: eligible)
    }

    /// Every mutation schedules the session's sync, which writes this database. A trigger change from a second
    /// connection while that sync holds the write lock is refused (SQLITE_BUSY), so it waits for the sync first.
    private func executeSQLite(_ sql: String, path: String, after session: PairedLibrarySession) async -> Bool {
        await session.scheduledSyncFinished()
        return executeSQLite(sql, path: path)
    }

    nonisolated private func executeSQLite(_ sql: String, path: String) -> Bool {
        var database: OpaquePointer?
        guard sqlite3_open(path, &database) == SQLITE_OK else {
            sqlite3_close(database)
            return false
        }
        defer { sqlite3_close(database) }
        return sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK
    }

    nonisolated private func seriesDetail() -> MediaDetail {
        MediaDetail(
            identifier: MediaIdentifier(1396, .tv), title: "Breaking Bad", overview: "", tagline: nil,
            posterPath: "/1396.jpg", backdropPath: nil, voteAverage: 9, releaseDate: nil,
            genres: [], runtime: 48, status: "Ended", homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 2, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 2)
        )
    }
}

private actor GatedSimklHTTP: HTTPClient {
    enum HeldRequest: Sendable, Equatable { case poll, account }

    private let edge: RuntimeEdge
    private let heldRequest: HeldRequest?
    private var heldRequestEntered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestWaiter: CheckedContinuation<Void, Never>?

    init(edge: RuntimeEdge, hold heldRequest: HeldRequest?) {
        self.edge = edge
        self.heldRequest = heldRequest
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.host == "api.simkl.com" else { return try await edge.data(for: request) }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil
        ))
        if url.path == "/oauth/pin" {
            return (Data(#"{"user_code":"ABCD","verification_url":"https://simkl.com/pin","interval":1,"expires_in":600}"#.utf8), response)
        }
        if url.path.hasPrefix("/oauth/pin/") {
            if heldRequest == .poll { await holdIgnoringCancellation() }
            return (Data(#"{"result":"OK","access_token":"late-token"}"#.utf8), response)
        }
        if url.path == "/users/settings" {
            if heldRequest == .account { await holdIgnoringCancellation() }
            return (Data(#"{"account":{"id":"account-1"}}"#.utf8), response)
        }
        return (Data(), try #require(HTTPURLResponse(
            url: url, statusCode: 404, httpVersion: nil, headerFields: nil
        )))
    }

    private func holdIgnoringCancellation() async {
        heldRequestEntered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        await withCheckedContinuation { requestWaiter = $0 }
    }

    func waitUntilHeldRequestEntered() async {
        if heldRequestEntered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func releaseHeldRequest() {
        requestWaiter?.resume()
        requestWaiter = nil
    }
}

private final class DownloadCancelProtocol: URLProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var pending: DownloadCancelProtocol?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let waiters = Self.state.withLock { state in
            state.pending = self
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
    }

    static func waitUntilEntered() async {
        if state.withLock({ $0.pending != nil }) { return }
        await withCheckedContinuation { continuation in
            state.withLock { state in
                if state.pending != nil { continuation.resume() } else { state.waiters.append(continuation) }
            }
        }
    }

    static func finish() {
        state.withLock { state in
            defer { state.pending = nil }
            state.pending?.finishLoading()
        }
    }

    private func finishLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: 204, httpVersion: nil, headerFields: nil
              ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class DownloadRemovalProtocol: URLProtocol, @unchecked Sendable {
    private static let requests = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: 204, httpVersion: nil, headerFields: nil
              ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static var requestCount: Int { requests.withLock { $0 } }
    static func reset() { requests.withLock { $0 = 0 } }
}
