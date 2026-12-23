@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import SwiftUI
import Testing
import UIKit

@MainActor
extension MobilePresentationActivityTests {
    @Test("detail shelf and Downloads chains transfer route ownership and restore it on pop")
    func nestedProductionRouteOwnershipTransfer() async throws {
        let harness = MobileRouteOwnershipHarness()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteOwnershipHarnessView(harness: harness))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var settled = await waitUntilAsync { harness.activity[0] == true }
        #expect(settled)
        harness.path.append(1)
        settled = await waitUntilAsync { harness.activity[0] == false && harness.activity[1] == true }
        #expect(settled)
        harness.path.append(2)
        settled = await waitUntilAsync { harness.activity[1] == false && harness.activity[2] == true }
        #expect(settled)
        harness.path.removeLast()
        settled = await waitUntilAsync { harness.activity[1] == true && harness.activity[2] == false }
        #expect(settled)
        harness.path.removeLast()
        settled = await waitUntilAsync { harness.activity[0] == true && harness.activity[1] == false }
        #expect(settled)
    }

    @Test("route registry bounds ownership across repeated push and pop")
    func routeRegistryReleasesOwnershipBookkeeping() {
        let registry = MobilePresentationRouteRegistry()
        let root = UUID()
        registry.claim(root, depth: 1)
        #expect(registry.retainedOwnershipCount == 1)

        for _ in 0..<1_000 {
            let pushed = UUID()
            registry.claim(pushed, depth: 2)
            #expect(registry.ownsPresentation(pushed))
            registry.release(pushed)
            #expect(registry.ownsPresentation(root))
            #expect(registry.retainedOwnershipCount == 1)
        }

        registry.release(root)
        #expect(registry.retainedOwnershipCount == 0)
    }

    private func waitUntilAsync(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await condition()) {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private func personCoverSession(
        state: MobileAppState, library: LibraryModel, item: MediaItem
    ) -> MobileNativePlayerSession {
        let source = MobilePlaybackSource(id: "person-route-cover", label: "Person route cover")
        let candidate = StreamCandidate(
            id: source.id, origin: .addon, url: URL(string: "https://example.invalid/cover.mp4")!,
            title: source.label, container: .mp4
        )
        let seam = MobilePersonCoverBackend()
        let backend = MobilePlaybackBackend(implementation: seam, replacementFactory: { _ in seam })
        return MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: source, candidate: candidate), item: item, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: PairedPlaybackPreferences(), backend: backend
        )
    }

    @Test("actual hidden Search revisions publish nothing and recover the newest request once")
    func actualShellHiddenSearchRevision() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let state = fixture.state
        let library = try #require(state.library)
        let router = MobileRouter()
        router.showSearch(MobileSearchRoute(query: "Command", scope: .all))
        let harness = MobileRouteShellHarness()

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(await waitUntil {
            events.contains { $0.operation == .publish && $0.surface == "search" }
        })
        try await Task.sleep(for: .milliseconds(250))
        let initialResolves = events.filter { $0.operation == .resolve && $0.surface == "search" }.count
        let initialPublications = events.filter { $0.operation == .publish && $0.surface == "search" }.count
        #expect(initialResolves > 0)

        router.compactSelection = .settings
        try await Task.sleep(for: .milliseconds(100))
        let oldRevision = library.contentRevision
        let oldSearchableRevision = library.searchableContentRevision
        for index in 1...3 {
            #expect(await library.updateProgress(
                MobileCommandFixture.titleID, to: Double(index) / 10, timeSeconds: Double(index * 100)
            ))
        }
        #expect(library.contentRevision > oldRevision)
        #expect(library.searchableContentRevision == oldSearchableRevision,
                "progress-only writes must not restart a Search whose card projection is unchanged")
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "search" }.count == initialResolves)
        #expect(events.filter { $0.operation == .publish && $0.surface == "search" }.count == initialPublications,
                "retained Search must not publish a local-library revision while covered by Settings")

        let lease = try #require(library.presentationLease(for: MobileCommandFixture.titleID))
        for (index, reaction) in [Reaction.dislike, .like, .love].enumerated() {
            let revised = MediaItem(
                identifier: MobileCommandFixture.titleID, title: "Command Movie \(index + 1)", overview: "",
                posterPath: "/command.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil
            )
            #expect(await library.react(revised, reaction, whilePresenting: lease))
        }
        #expect(library.searchableContentRevision > oldSearchableRevision,
                "display changes must advance the exact raw Search projection key")
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "search" }.count == initialResolves)
        #expect(events.filter { $0.operation == .publish && $0.surface == "search" }.count == initialPublications,
                "hidden searchable revisions must queue without publishing")

        router.compactSelection = .search
        #expect(await waitUntil {
            events.filter { $0.operation == .resolve && $0.surface == "search" }.count == initialResolves + 1
        })
        #expect(await waitUntil {
            events.filter { $0.operation == .publish && $0.surface == "search" }.count > initialPublications
        })
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "search" }.count == initialResolves + 1,
                "three hidden revisions must collapse into one newest Search request")
    }

    @Test("mounted Search and Detail retire and restore an exact Kid approval in place")
    // swiftlint:disable:next function_body_length
    func actualShellExactApprovalRetirementRecovery() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let state = fixture.state
        let session = try #require(state.pairedLibrarySession)
        let library = try #require(state.library)
        let item = try #require(library.record(MobileCommandFixture.titleID)?.displayItem)
        let router = MobileRouter()
        router.showSearch(MobileSearchRoute(query: "Command", scope: .all))
        let harness = MobileRouteShellHarness()
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let titleValue = "movie:\(MobileCommandFixture.titleID.id.rawValue)"
        #expect(await waitUntil(timeout: .seconds(4)) {
            events.last { $0.operation == .publish && $0.surface == "search" }?.value == titleValue
        }, "the mounted production Search path must publish the approved SQLite title")

        try await fixture.replaceKidTitleApprovals([])
        await session.synchronize()
        #expect(!library.permitsPresentation(MobileCommandFixture.titleID))
        #expect(await waitUntil {
            events.last { $0.operation == .publish && $0.surface == "search" }?.value == ""
        }, "the retained Search grid must synchronously retire the revoked card")

        try await fixture.replaceKidTitleApprovals([MobileCommandFixture.titleID])
        await session.synchronize()
        #expect(await waitUntil(timeout: .seconds(4)) {
            events.last { $0.operation == .publish && $0.surface == "search" }?.value == titleValue
        }, "approval restoration must re-project the retained Search query")

        router.showDetail(item)
        #expect(await waitUntil(timeout: .seconds(4)) {
            events.last { $0.operation == .publish && $0.surface.hasPrefix("detail:") }?.value == "visible"
        })
        try await fixture.replaceKidTitleApprovals([])
        await session.synchronize()
        #expect(await waitUntil {
            events.last { $0.operation == .publish && $0.surface.hasPrefix("detail:") }?.value == "restricted"
        })

        try await fixture.replaceKidTitleApprovals([MobileCommandFixture.titleID])
        await session.synchronize()
        #expect(await waitUntil(timeout: .seconds(4)) {
            events.last { $0.operation == .publish && $0.surface.hasPrefix("detail:") }?.value == "visible"
        }, "the retained Detail route must recover under a fresh exact-title lease")
    }

    @Test("actual Person route rejects a covered retired answer and recovers once")
    // swiftlint:disable:next function_body_length
    func actualPersonRouteRetirementRecovery() async throws {
        let http = HeldMobilePersonHTTP()
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: http,
            edgeURL: URL(string: "https://person-activity-\(UUID()).invalid")!, testingLibrarySeed: []
        )
        let library = try #require(state.library)
        let harness = MobilePersonRouteHarness()
        let item = MediaItem(
            identifier: MediaIdentifier(519_287, .movie), title: "Person route cover", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobilePersonRouteHarnessView(
            state: state, library: library, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
            Task { await http.releaseCurrent() }
        }

        #expect(await waitUntilAsync { await http.requestCount == 2 })
        #expect(events.filter { $0.operation == .resolve && $0.surface == "person" }.count == 1)
        let publicationsBeforeCover = events.filter {
            $0.operation == .publish && $0.surface == "person"
        }.count

        state.nativePlayback.player = personCoverSession(state: state, library: library, item: item)
        harness.path.append(1)
        try await Task.sleep(for: .milliseconds(150))
        await http.releaseCurrent()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .publish && $0.surface == "person" }.count
                == publicationsBeforeCover,
                "the held answer must not publish after player cover and route retirement")

        state.nativePlayback.dismissPlayer()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await http.requestCount == 2,
                "uncovering the player must not restart Person while a further route remains visible")
        harness.path.removeAll()
        #expect(await waitUntilAsync { await http.requestCount == 4 })
        #expect(events.filter { $0.operation == .resolve && $0.surface == "person" }.count == 2)
        await http.releaseCurrent()
        #expect(await waitUntil {
            events.filter { $0.operation == .publish && $0.surface == "person" }.count
                == publicationsBeforeCover + 1
        })
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "person" }.count == 2,
                "the current Person request must recover exactly once when its route returns")
        #expect(events.filter { $0.operation == .publish && $0.surface == "person" }.count
                == publicationsBeforeCover + 1)
    }

    @Test("actual same-key Library build recovers once after player cover")
    func actualLibrarySameKeyRecovery() async throws {
        let item = MediaItem(
            identifier: MediaIdentifier(519_900, .movie), title: "Held Library build", overview: "",
            posterPath: "/held-library.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title,
                posterPath: item.posterPath, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        router.compactSelection = .watchlist
        let harness = MobileRouteShellHarness()
        let held = HeldMobileBoundary(target: "library")

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        MobilePresentationWorkAudit.beforePublication = { await held.wait(surface: $0) }
        defer {
            MobilePresentationWorkAudit.observer = nil
            MobilePresentationWorkAudit.beforePublication = nil
            held.release()
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil { held.isWaiting })
        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "library" }.isEmpty)
        state.nativePlayback.player = coverSession(state: state, library: library, item: item)
        try await Task.sleep(for: .milliseconds(150))
        held.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "library" }.isEmpty,
                "the covered same-key build must not publish")

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .derivedBuild && $0.surface == "library" }.count == 1
        })
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "library" }.count == 1,
                "returning with the same key must perform exactly one recovery build")
    }

    @Test("Home Atlas preparation cannot cross player cover into network work")
    func actualHomeAtlasPreparationFence() async throws {
        let item = MediaItem(
            identifier: MediaIdentifier(519_901, .movie), title: "Atlas preparation", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        let harness = MobileRouteShellHarness()
        let held = HeldMobileBoundary(target: "home-atlas")

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        MobilePresentationWorkAudit.beforeNetwork = { await held.wait(surface: $0) }
        defer {
            MobilePresentationWorkAudit.observer = nil
            MobilePresentationWorkAudit.beforeNetwork = nil
            held.release()
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil { held.isWaiting })
        state.nativePlayback.player = coverSession(state: state, library: library, item: item)
        try await Task.sleep(for: .milliseconds(150))
        held.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.isEmpty,
                "a detached preparation released under cover must not start Atlas network work")

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.count == 1
        })
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.count == 1)
    }

    @Test("Browse Atlas preparation cannot cross player cover into network work")
    func actualBrowseAtlasPreparationFence() async throws {
        let item = MediaItem(
            identifier: MediaIdentifier(519_903, .movie), title: "Browse preparation", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        router.compactSelection = .movies
        let harness = MobileRouteShellHarness()
        let held = HeldMobileBoundary(target: "browse-atlas")

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        MobilePresentationWorkAudit.beforeNetwork = { await held.wait(surface: $0) }
        defer {
            MobilePresentationWorkAudit.observer = nil
            MobilePresentationWorkAudit.beforeNetwork = nil
            held.release()
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil { held.isWaiting })
        state.nativePlayback.player = coverSession(state: state, library: library, item: item)
        try await Task.sleep(for: .milliseconds(150))
        held.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "browse-atlas" }.isEmpty,
                "a detached Browse preparation released under cover must not start Atlas network work")

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .resolve && $0.surface == "browse-atlas" }.count == 1
        })
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "browse-atlas" }.count == 1)
    }

    @Test("Home opening snapshot cannot publish or start fallback work after cover")
    func actualHomeOpeningSnapshotFence() async throws {
        let item = MediaItem(
            identifier: MediaIdentifier(519_902, .movie), title: "Opening snapshot", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        let harness = MobileRouteShellHarness()
        let held = HeldMobileBoundary(target: "home-opening")

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        MobilePresentationWorkAudit.beforePublication = { await held.wait(surface: $0) }
        defer {
            MobilePresentationWorkAudit.observer = nil
            MobilePresentationWorkAudit.beforePublication = nil
            held.release()
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileRouteShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil { held.isWaiting })
        try await Task.sleep(for: .milliseconds(100))
        state.nativePlayback.player = coverSession(state: state, library: library, item: item)
        try await Task.sleep(for: .milliseconds(150))
        held.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter { $0.operation == .publish && $0.surface == "home-opening" }.isEmpty)
        #expect(events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.isEmpty,
                "an inactive opening result must not fall through into fresh Atlas work")

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.count == 1
        })
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "home-atlas" }.count == 1)
    }
}
