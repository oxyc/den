import AppIntents
@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile system command authority", .serialized)
@MainActor
struct MobileSystemCommandTests {
    @Test("held command search cannot write or navigate after authority replacement",
          arguments: ["profileB", "kid", "language", "provider", "local", "forgotten", "cancelled", "session"])
    // swiftlint:disable:next cyclomatic_complexity
    func pendingCommandRejectsReplacement(_ replacement: String) async throws {
        let fixture = try await MobileCommandFixture.open(
            addonManifest: replacement == "provider" ? URL(string: "https://plugin.example/manifest.json") : nil
        )
        defer { fixture.close() }
        let original = try #require(fixture.state.library)
        await fixture.edge.holdSearch()
        let command = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        switch replacement {
        case "profileB":
            #expect(await fixture.state.pairedLibrarySession?.selectProfile(MobileCommandFixture.otherKid) == .activated)
        case "kid":
            #expect(await fixture.state.pairedLibrarySession?.selectProfile(MobileCommandFixture.kid) == .activated)
        case "language": fixture.state.setInterfaceLanguage(.spanish)
        case "provider":
            let session = try #require(fixture.state.pairedLibrarySession)
            let installed = try #require(session.installedAddons.first)
            #expect(await session.revokeAddon(installed.id))
        case "local":
            fixture.state.continueLocally()
            for _ in 0..<100 where fixture.state.library == nil { try await Task.sleep(for: .milliseconds(10)) }
            try #require(fixture.state.library != nil)
        case "forgotten": fixture.state.forgetHousehold()
        case "cancelled": command.cancel()
        case "session": await fixture.state.retry()
        default: Issue.record("unexpected replacement")
        }
        await fixture.edge.releaseSearch()
        #expect(await command.value == false)
        #expect(fixture.runtime.consumePendingURL() == nil, "old commands must not navigate the replacement profile")
        #expect(await original.store.item(MobileCommandFixture.titleID) == nil)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(try await fixture.read(MobileCommandFixture.otherKid).isEmpty)
        #expect(try await fixture.read(MobileCommandFixture.kid).isEmpty)
        #expect(await fixture.state.library?.store.item(MobileCommandFixture.titleID) == nil)
        if replacement == "local" {
            let reopened = try SQLiteLibraryStore(path: fixture.localDirectory.appending(path: "library.sqlite").path)
            #expect(await reopened.item(MobileCommandFixture.titleID) == nil)
        }
    }

    @Test("Play adapter rejects an old resolver without navigating the replacement Kid")
    func playCommandRejectsReplacement() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        await fixture.edge.holdSearch()
        let command = Task { try await PlayDenMobileIntent(title: "Command Movie").perform().value }
        await fixture.edge.waitForSearch()
        #expect(await fixture.state.pairedLibrarySession?.selectProfile(MobileCommandFixture.kid) == .activated)
        await fixture.edge.releaseSearch()
        #expect(try await command.value == false)
        #expect(fixture.runtime.consumePendingURL() == nil)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(try await fixture.read(MobileCommandFixture.kid).isEmpty)
    }

    @Test("a newer Kid command survives the old Owner resolution and remains one durable write")
    func newerProfileCommandSurvivesOldResolution() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        await session.synchronize()
        try #require(await session.selectProfile(MobileCommandFixture.owner, ownerPIN: "1234") == .activated)
        await fixture.edge.holdSearch()
        let oldCommand = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        try #require(await session.selectProfile(MobileCommandFixture.kid) == .activated)
        let newerCommand = await DenSystemCommandCenter.perform(.addToWatchlist("Movie"))
        #expect(newerCommand)
        #expect(fixture.runtime.consumePendingURL() != nil)
        await fixture.edge.releaseSearch()
        #expect(await oldCommand.value == false)
        #expect(fixture.runtime.consumePendingURL() == nil)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(try await fixture.events(MobileCommandFixture.kid).count == 1)
        #expect(try await fixture.read(MobileCommandFixture.kid).first?.status.value == .watchlist)
    }

    @Test("unchanged Owner commits once and survives reopening the actual SQLite store")
    func ownerCommandPersistsOnce() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        await fixture.edge.holdSearch()
        let command = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        await fixture.edge.releaseSearch()
        #expect(await command.value)
        let records = try await fixture.read(MobileCommandFixture.owner)
        #expect(records.count == 1)
        #expect(records.first?.id == MobileCommandFixture.titleID)
        #expect(records.first?.status.value == .watchlist)
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
        #expect(await fixture.edge.discoveryRequests == 2)
        #expect(fixture.runtime.consumePendingURL()?.host == "search")
    }

    @Test("repeated unchanged Owner commands reuse one successful provider answer")
    func repeatedOwnerCommandReusesSearch() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        await fixture.edge.delaySearch(by: .milliseconds(50))
        let clock = ContinuousClock()
        let coldStart = clock.now
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")))
        let cold = coldStart.duration(to: clock.now)
        #expect(await fixture.edge.discoveryRequests == 2, "cold search includes the deliberate plural variant")
        let warmStart = clock.now
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")))
        let warm = warmStart.duration(to: clock.now)
        print("command search matched timing cold=\(cold) warm=\(warm)")
        #expect(await fixture.edge.discoveryRequests == 2, "the warm command must not repeat provider work")
        #expect(warm < cold, "the controlled provider delay makes the matched warm command faster")
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
    }

    @Test("concurrent unchanged Owner commands share one in-flight provider search")
    func concurrentOwnerCommandsShareSearch() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        await fixture.edge.holdSearch()
        let first = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        let second = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        for _ in 0..<100 where fixture.runtime.commandSearchWaiterCount < 2 { await Task.yield() }
        try #require(fixture.runtime.commandSearchWaiterCount == 2,
                     "both commands must join the held flight before its provider answer is released")
        await fixture.edge.releaseSearch()
        #expect(await first.value)
        #expect(await second.value)
        #expect(await fixture.edge.discoveryRequests == 2)
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
    }

    @Test("a command cancelled before search starts does not launch provider work")
    func preCancelledCommandDoesNotSearch() async {
        let session = NSObject(), library = NSObject()
        let owner = MobileCommandSearchOwner()
        let authority = MobileCommandSearchOwner.Authority(
            session: ObjectIdentifier(session), library: ObjectIdentifier(library),
            profilePolicy: "owner", policyRevision: 1, providerRevision: 1, language: .english
        )
        var searches = 0
        let result = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await owner.results(
                for: "Command Movie", authority: authority, authorityIsCurrent: { true },
                operation: {
                    searches += 1
                    return []
                }
            )
        }.value
        await Task.yield()
        #expect(result == nil)
        #expect(searches == 0)
    }

    @Test("profile ABA cancels the obsolete command flight and cannot reuse its late answer")
    func profileABACancelsCommandSearch() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        await fixture.edge.holdSearch()
        let completion = MobileCommandCompletion()
        let flightCompletion = MobileCommandCompletion()
        fixture.runtime.onCommandSearchCompletion { await flightCompletion.finish(true) }
        let old = Task {
            let result = await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie"))
            await completion.finish(result)
            return result
        }
        await fixture.edge.waitForSearch()
        try #require(await session.selectProfile(MobileCommandFixture.kid) == .activated)
        try #require(await session.selectProfile(MobileCommandFixture.owner, ownerPIN: "1234") == .activated)
        #expect(await completion.wait() == false, "authority replacement should settle before the held response")
        await fixture.edge.releaseSearch()
        #expect(await old.value == false)
        _ = await flightCompletion.wait()
        let obsoleteRequests = await fixture.edge.discoveryRequests
        #expect(obsoleteRequests == 1,
                "the cancelled underlying flight must finish without starting its plural variant")
        fixture.runtime.onCommandSearchCompletion(nil)
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")))
        #expect(await fixture.edge.discoveryRequests - obsoleteRequests == 2,
                "the separate restored-profile phase must run a fresh primary and plural-variant search")
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
        #expect(try await fixture.events(MobileCommandFixture.kid).isEmpty)
    }

    @Test("Kid absent-title commands make no unrestricted discovery requests")
    func kidAbsentTitleDoesNotDiscover() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let searched = try await SearchDenMobileIntent(query: "Absent Movie").perform()
        #expect(searched.value == true)
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Absent Movie")) == false)
        #expect(await DenSystemCommandCenter.perform(.playTitle("Absent Movie", target: nil)) == false)
        #expect(await fixture.edge.discoveryRequests == 0)
        #expect(try await fixture.events(MobileCommandFixture.kid).isEmpty)
    }

    @Test("Kid screen and command search cannot rediscover denied rich metadata retained in its store")
    func kidDeniedSyncedTitleDoesNotResolve() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true, deniedTitle: true)
        defer { fixture.close() }
        let library = try #require(fixture.state.library)
        #expect(library.record(MobileCommandFixture.deniedID)?.title == "Restricted Movie")
        #expect(!library.watched.contains { $0.id == MobileCommandFixture.deniedID })
        let results = try await fixture.state.search(
            "Restricted Movie", scope: .all, access: fixture.state.searchAccess(for: library)
        )
        #expect(results.isEmpty)
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Restricted Movie")) == false)
        #expect(await fixture.edge.discoveryRequests == 0)
        #expect(try await fixture.events(MobileCommandFixture.kid).isEmpty)
        #expect(try await fixture.read(MobileCommandFixture.kid)
            .first { $0.id == MobileCommandFixture.deniedID }?.status.value == .watched)
    }

    @Test("Kid allowed synced movie resolves locally and commits once")
    func kidSyncedTitlePersistsOnce() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")))
        let records = try await fixture.read(MobileCommandFixture.kid)
        #expect(records.count == 1)
        #expect(records.first?.status.value == .watchlist)
        #expect(try await fixture.events(MobileCommandFixture.kid).count == 1)
        #expect(await fixture.edge.discoveryRequests == 0)
    }

    @Test("Kid approval revocation after command resolution rejects the retained title write")
    func kidApprovalRevocationAfterResolutionRejectsWrite() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        var replaced = false
        fixture.runtime.commandDidResolve = {
            guard !replaced else { return }
            replaced = true
            try? await fixture.replaceKidTitleApprovals([])
            await session.synchronize()
        }

        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) == false)
        #expect(replaced)
        #expect(fixture.runtime.consumePendingURL() == nil)
        #expect(try await fixture.events(MobileCommandFixture.kid).isEmpty)
        #expect(try await fixture.read(MobileCommandFixture.kid).first?.status.value == .watched,
                "the formerly approved retained result must not be changed to Watchlist")
    }

    @Test("actual SQLite refusal is failure and a retry commits once after storage recovers")
    func persistenceFailureAndRetry() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        try fixture.rejectWrites(true)
        let refused = try await AddDenWatchlistIntent(title: "Command Movie").perform()
        #expect(refused.value == false)
        #expect(fixture.state.library?.lastError != nil)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(try await fixture.events(MobileCommandFixture.owner).isEmpty)
        try fixture.rejectWrites(false)
        let accepted = try await AddDenWatchlistIntent(title: "Command Movie").perform()
        #expect(accepted.value == true)
        #expect(fixture.state.library?.lastError == nil)
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
    }

    @Test("failed search reports failure without a write and a retry can succeed")
    func searchFailureAndRetry() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        await fixture.edge.holdSearch(status: 400)
        let failing = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        await fixture.edge.releaseSearch()
        #expect(await failing.value == false)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(await fixture.edge.discoveryRequests == 1, "a failed primary does not start the plural variant")
        await fixture.edge.holdSearch()
        let retry = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()
        await fixture.edge.releaseSearch()
        #expect(await retry.value)
        #expect(await fixture.edge.discoveryRequests == 3, "a failed answer must not be cached")
        #expect(try await fixture.events(MobileCommandFixture.owner).count == 1)
    }
}

private actor MobileCommandCompletion {
    private var value: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func finish(_ value: Bool) {
        guard self.value == nil else { return }
        self.value = value
        waiters.forEach { $0.resume(returning: value) }
        waiters.removeAll()
    }

    func wait() async -> Bool {
        if let value { return value }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
