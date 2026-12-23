@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import SwiftUI
import Testing
import UIKit

/// Home's owned rails at household size, drawn for real in a window: what a run of Continue Watching progress saves
/// (an episode playing on another device) makes SwiftUI evaluate again.
@Suite("Mobile Home render counts")
@MainActor
struct MobileHomeRenderCountTests {
    private static let watchlistCount = 400
    private static let inProgressCount = 60
    private static let startedSeriesCount = 40
    private static let saves = 10

    private static func seed(now: Date) -> [LibraryRecord] {
        var records = (1...watchlistCount).map { id in
            LibraryRecord(id: MediaIdentifier(id, id.isMultiple(of: 2) ? .tv : .movie), status: .watchlist,
                          addedAt: now.addingTimeInterval(-Double(id)), title: "Saved \(id)",
                          posterPath: "/saved-\(id).jpg", year: 2000 + id % 25, voteAverage: 7.1,
                          at: now.addingTimeInterval(-Double(id)))
        }
        records += (1...inProgressCount).map { offset in
            let id = 10_000 + offset
            return LibraryRecord(id: MediaIdentifier(id, .movie), status: .inProgress, progress: 0.3,
                                 timeSeconds: 1_800, addedAt: now.addingTimeInterval(-Double(offset)),
                                 title: "Watching \(id)", posterPath: "/watching-\(id).jpg", year: 2020,
                                 voteAverage: 6.8, at: now.addingTimeInterval(-Double(offset)))
        }
        return records
    }

    private static func series(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: "Series \(id)", overview: "",
                  posterPath: "/series-\(id).jpg", backdropPath: nil, voteAverage: 7.5, releaseDate: nil)
    }

    /// SwiftUI can only skip a redraw once AttributeGraph has built the compared view type's comparison layout, which it
    /// does on a background queue by default. Until then every comparison counts as a change, so a rail redraws on any
    /// Home update — for seconds on a loaded machine, inside the measured phases. The DenMobile scheme's test action sets
    /// `AG_ASYNC_LAYOUTS=0`, which builds each layout at its first comparison and makes these counts deterministic.
    private static func requireSynchronousLayouts() throws {
        try #require(ProcessInfo.processInfo.environment["AG_ASYNC_LAYOUTS"] == "0",
                     "render counts need AG_ASYNC_LAYOUTS=0 (set by the DenMobile scheme's test action)")
    }

    /// Availability and poster hydration started by the relevant phase can complete after the write that admitted
    /// them. Drain until a full quiet second so those completions are not attributed to the unrelated-write phase.
    private static func settleRenderCounts() async throws {
        var quietPolls = 0
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(200))
            if RenderCount.drain().isEmpty {
                quietPolls += 1
                if quietPolls == 5 { return }
            } else {
                quietPolls = 0
            }
        }
        Issue.record("Home poster work did not settle before the unrelated-write measurement")
    }

    /// What a failed expectation prints: how many Homes are on screen and which Home drew which view. A count that a
    /// previous test's Home produced differs from this test's by the `[home xxxx]` tag and by there being two Homes.
    private static func diagnosis(_ phase: String, _ counts: [String: Int]) -> String {
        let byHome = counts.filter { $0.key.contains("[home ") }.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: "; ")
        return "[\(phase)] Homes on screen, oldest first: \(RenderCount.homesOnScreen); "
            + "redraws by view and Home: \(byHome.isEmpty ? "none" : byHome)"
    }

    /// Opening Home: each owned rail is drawn when it mounts and when its own data lands, not once per card its
    /// staggered admission mounts.
    @Test("mounting Home draws each rail a bounded number of times")
    func mountingHomeDrawsRailsOnce() async throws {
        try Self.requireSynchronousLayouts()
        try await withRetiredEpisodeFixture(
            prefix: "den-mobile-mount", deviceID: "mobiletest000002"
        ) { episodes in
            try await measureMountRenders(episodes: episodes)
        }
    }

    // The state, hosted view and store stay inside the retirement scope so every SQLite owner is released before the
    // helper unlinks the database.
    private func measureMountRenders(episodes: EpisodeLibraryModel) async throws {
        let now = Date()
        let state = MobileAppState(secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
                                   testingLibrarySeed: Self.seed(now: now), testingEpisodes: episodes)
        let library = try #require(state.library)
        await library.refresh()
        for offset in 1...Self.startedSeriesCount {
            _ = try await episodes.record(series: Self.series(20_000 + offset), season: 1, episode: 1, progress: 0.5,
                                          seconds: 600, at: now.addingTimeInterval(-Double(offset)))
        }
        await state.publishLocalEpisodeChanges(from: episodes)

        RenderCount.enabled = true
        defer { RenderCount.enabled = false }
        _ = RenderCount.drain()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            MobileHomeView(state: state, library: library)
        })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
        }
        try await Task.sleep(for: .seconds(4))
        let mounted = RenderCount.drain()
        try await Self.settleRenderCounts()
        for _ in 1...Self.saves { try await Task.sleep(for: .milliseconds(300)) }
        let idle = RenderCount.drain()
        print("BENCH mobile Home mount with \(Self.watchlistCount) saved, \(Self.inProgressCount) in progress and "
              + "\(Self.startedSeriesCount) started series — first 4 s: "
              + "MobileMediaRail \(mounted["MobileMediaRail", default: 0]), "
              + "MobilePosterCard \(mounted["MobilePosterCard", default: 0]); "
              + "settled idle: MobileMediaRail \(idle["MobileMediaRail", default: 0]), "
              + "MobilePosterCard \(idle["MobilePosterCard", default: 0])")
        // Two owned rails (Continue Watching, Watchlist): a mount, the episode projection landing, and slack for
        // the saved-then-fresh Continue Watching pair. Staggered card admission used to redraw a rail per card.
        #expect(mounted["MobileMediaRail", default: 0] <= 8,
                "card admission redraws the slot, not the rail. \(Self.diagnosis("mount", mounted))")
        #expect(idle["MobileMediaRail", default: 0] == 0, "\(Self.diagnosis("idle", idle))")
        #expect(idle["MobilePosterCard", default: 0] == 0, "\(Self.diagnosis("idle", idle))")
    }

    @Test("progress saves redraw their changed rail, and an unrelated library write redraws no rail")
    func progressSavesRedrawOwnedRails() async throws {
        try Self.requireSynchronousLayouts()
        try await withRetiredEpisodeFixture(
            prefix: "den-mobile-render", deviceID: "mobiletest000001"
        ) { episodes in
            try await measureProgressRenders(episodes: episodes)
        }
    }

    // Keeping the state, hosted view and both stores inside the retirement scope is the ownership boundary: after
    // this returns, the helper deactivates the episode runtime and proves every SQLite owner released before unlink.
    // swiftlint:disable:next function_body_length
    private func measureProgressRenders(episodes: EpisodeLibraryModel) async throws {
        let now = Date()
        let state = MobileAppState(secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
                                   testingLibrarySeed: Self.seed(now: now), testingEpisodes: episodes)
        let library = try #require(state.library)
        await library.refresh()
        for offset in 1...Self.startedSeriesCount {
            _ = try await episodes.record(series: Self.series(20_000 + offset), season: 1, episode: 1, progress: 0.5,
                                          seconds: 600, at: now.addingTimeInterval(-Double(offset)))
        }
        await state.publishLocalEpisodeChanges(from: episodes)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            MobileHomeView(state: state, library: library)
        })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
        }
        try await Task.sleep(for: .seconds(4))

        RenderCount.enabled = true
        defer { RenderCount.enabled = false }
        _ = RenderCount.drain()
        let playing = Self.series(20_001)
        for save in 1...Self.saves {
            _ = try await episodes.record(series: playing, season: 1, episode: 1, progress: 0.5 + Double(save) / 100,
                                          seconds: 600 + Double(save) * 10, at: now.addingTimeInterval(Double(save)))
            await state.publishLocalEpisodeChanges(from: episodes)
            try await Task.sleep(for: .milliseconds(600))
        }
        let saved = RenderCount.drain()
        #expect(saved["MobileMediaRail", default: 0] >= Self.saves,
                "every relevant progress save redraws its Continue Watching rail. \(Self.diagnosis("progress saves", saved))")
        let durable = await episodes.episodeStates().first {
            $0.series == playing.identifier && $0.season == 1 && $0.episode == 1
        }
        #expect(durable?.progress == 0.6)
        #expect(durable?.seconds == 700)
        try await Self.settleRenderCounts()
        // Match the unrelated phase's wall time without writing. Delayed poster availability/hydration belongs to
        // this idle control, not to the writes that follow it.
        for _ in 1...Self.saves { try await Task.sleep(for: .milliseconds(600)) }
        let idle = RenderCount.drain()
        // Library writes that touch no title on these rails: each redraws Home, and nothing on its rails changed.
        for offset in 1...Self.saves {
            let elsewhere = MediaItem(identifier: MediaIdentifier(30_000 + offset, .movie), title: "Elsewhere \(offset)",
                                      overview: "", posterPath: nil, backdropPath: nil, voteAverage: 6,
                                      releaseDate: nil)
            await library.toggleWatched(elsewhere)
            try await Task.sleep(for: .milliseconds(600))
        }
        let unrelated = RenderCount.drain()
        print("BENCH mobile Home with \(Self.watchlistCount) saved, \(Self.inProgressCount) in progress and "
              + "\(Self.startedSeriesCount) started series — \(Self.saves) progress saves: "
              + "MobileMediaRail \(saved["MobileMediaRail", default: 0]), "
              + "MobilePosterCard \(saved["MobilePosterCard", default: 0]); "
              + "\(Self.saves) idle intervals: MobileMediaRail \(idle["MobileMediaRail", default: 0]), "
              + "MobilePosterCard \(idle["MobilePosterCard", default: 0]); "
              + "\(Self.saves) unrelated library writes: MobileMediaRail \(unrelated["MobileMediaRail", default: 0]), "
              + "MobilePosterCard \(unrelated["MobilePosterCard", default: 0])")
        print("BENCH mobile Home unrelated writes by view: "
              + unrelated.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        // Baseline: these ten writes evaluated 20 unchanged rails. The idle control distinguishes write-triggered
        // work from poster hydration which happens to finish during the same wall-clock interval.
        #expect(unrelated["MobileMediaRail", default: 0] == 0,
                "a write to no title on a rail redraws no rail. \(Self.diagnosis("unrelated writes", unrelated))")
        #expect(unrelated["MobilePosterCard", default: 0] == 0,
                "a title cell's first read is independent of unrelated writes. \(Self.diagnosis("unrelated writes", unrelated))")
    }
}
