import Foundation
import Testing
@testable import Den

@MainActor
extension RouterTests {
    @Test("Sources links use their receiving content stack, with Home for non-content tabs")
    func sourcesOwnAVisibleStack() {
        let initialSelections = AppTab.allCases.map(\.rawValue) + [Router.settingsTag, Router.profilesTag]
        for initialSelection in initialSelections {
            let router = Router()
            router.selection = initialSelection
            let destination = AppTab(rawValue: initialSelection) ?? .home

            #expect(router.handle(URL(string: "den://sources/movie/550")!))

            #expect(router.selection == destination.rawValue)
            #expect(pathCounts(router)[destination] == 1)
            #expect(pathCounts(router).filter { $0.key != destination }.values.allSatisfy { $0 == 0 })
        }
    }

    @Test("a delayed parental unlock opens Sources on the stack that received the link")
    func sourcesDelayedUnlockKeepsRouteOwnership() async throws {
        let router = Router()
        let gate = HeldGate<Bool>()
        router.parentalGate = { _ in await gate.hold() }
        router.selection = Router.settingsTag

        #expect(router.handle(URL(string: "den://sources/movie/550")!))
        let pending = try #require(router.gateCheck)
        await gate.arrival()
        router.selection = AppTab.search.rawValue
        gate.release(true)
        await pending.value

        #expect(router.selection == AppTab.search.rawValue, "a blocked route stays hidden until Unlock")
        #expect(router.blockedOpen != nil)
        router.selection = AppTab.movies.rawValue
        router.resumeBlockedOpen()

        #expect(router.selection == AppTab.home.rawValue)
        #expect(router.homePath.count == 1)
        #expect(router.moviesPath.isEmpty && router.searchPath.isEmpty)
        router.homePath.removeLast()
        #expect(router.homePath.isEmpty, "Back from the standalone route reaches Home's root")
    }

    private func pathCounts(_ router: Router) -> [AppTab: Int] {
        [
            .home: router.homePath.count,
            .movies: router.moviesPath.count,
            .series: router.seriesPath.count,
            .search: router.searchPath.count,
            .watchlist: router.watchlistPath.count,
        ]
    }
}
