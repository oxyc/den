import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// A Kid's Home is atlas's reviewed rows and the Kid's own shelves, and nothing general: not where atlas has no such
/// list, and not where it can't be reached. Every other profile's Home is as it was.
@MainActor
@Suite("Kids home rows")
struct HomeKidsRowsTests {
    /// Answers `/index/kids-home.json` with whatever it holds now, and remembers every path asked.
    private final class Server: HTTPClient {
        private let state: Mutex<(status: Int, paths: [String])>
        init(status: Int) { state = Mutex((status, [])) }
        var status: Int {
            get { state.withLock { $0.status } }
            set { state.withLock { $0.status = newValue } }
        }
        var paths: [String] { state.withLock { $0.paths } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let status = state.withLock { state in
                state.paths.append(request.url!.path)
                return state.status
            }
            let body = #"""
            {"rows":[{"id":"a","title":"A","group":"g","source":{"kind":"franchise","type":"series","id":1}},
                     {"id":"b","title":"B","group":"g","source":{"kind":"franchise","type":"series","id":2}}]}
            """#
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// The general catalogue answers in full, so a row of it on a Kid's Home would be one this model asked for.
    private func home(_ server: Server?, library: LibraryModel = LibraryModel(store: InMemoryLibraryStore()),
                      savedHome: SavedHome? = nil) -> HomeModel {
        let atlas = server.map { AtlasIndex(httpClient: $0, baseURL: URL(string: "https://atlas.example")!) }
        return HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library,
                         savedHome: savedHome, kidsAtlas: { atlas })
    }

    private func isGeneralFree(_ model: HomeModel) -> Bool {
        model.rawRows.isEmpty && model.catalog.isEmpty && (model.state.loadedValue ?? []).isEmpty
    }

    private func hasFailed(_ model: HomeModel) -> Bool {
        if case .failed = model.state { true } else { false }
    }

    @Test("the reviewed rows are the only discovery rows, led by what this Kid watches")
    func reviewedRowsOnly() async {
        let seen = LibraryRecord(id: MediaIdentifier(2, .tv), status: .watched, addedAt: Date(), title: "Seen", at: Date())
        let model = home(Server(status: 200), library: LibraryModel(store: InMemoryLibraryStore([seen])))
        await model.load()
        #expect(model.kidsShelves.map(\.id) == ["b", "a"])
        #expect(model.state.loadedValue != nil && isGeneralFree(model))

        await model.refreshForServices()
        #expect(isGeneralFree(model), "a change of streaming services adds no general row either")
    }

    @Test("an atlas without the list leaves the Kid's own shelves, and no general row")
    func noListOnThisAtlas() async {
        let model = home(Server(status: 404))
        await model.load()
        #expect(model.kidsShelves.isEmpty && model.state.loadedValue != nil && isGeneralFree(model))
    }

    @Test("an atlas that can't be reached is said, never filled in, and Retry asks again")
    func unreachable() async {
        let server = Server(status: 503)
        let model = home(server)
        await model.load()
        #expect(hasFailed(model) && model.kidsShelves.isEmpty && isGeneralFree(model))

        server.status = 200
        await model.load()
        #expect(model.kidsShelves.count == 2 && !hasFailed(model))

        let none = home(nil)
        await none.load()
        #expect(hasFailed(none) && isGeneralFree(none), "nor is a missing dataset service")
    }

    @Test("a page saved before Home had reviewed rows is not drawn, and is replaced")
    func savedGeneralPageIsDropped() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("den-kids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        func store() -> SavedHomeStore {
            SavedHomeStore(profile: ProfileIdentity(rawValue: "kid"), policy: "", currentPolicy: { "" }, directory: directory)
        }
        let old = MediaItem(identifier: MediaIdentifier(9, .movie), title: "Old", overview: "", posterPath: "/o.jpg",
                            backdropPath: nil, voteAverage: 0, releaseDate: nil)
        await store().save([MediaRow(id: "trending", title: "Trending", items: [old])], heroRowID: nil)

        let server = Server(status: 503)
        let model = home(server, savedHome: SavedHome(store: store()))
        await model.load()
        await model.savedLoad?.value
        #expect(hasFailed(model) && isGeneralFree(model))

        server.status = 200
        await model.load()
        await model.saving?.value
        #expect(await store().load()?.isEmpty != false)
    }

    @Test("only a Kid profile's Home asks for the list")
    func otherProfilesAreUnchanged() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let server = Server(status: 200)
        app.atlas = AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!, policy: app.atlasPolicy)
        let owner = HomeModel.live(app: app)
        await owner.load()
        #expect(owner.kidsAtlas == nil && owner.kidsShelves.isEmpty && !isGeneralFree(owner))
        #expect(!server.paths.contains("/index/kids-home.json"))

        let defaults = UserDefaults(suiteName: "kids-home-\(UUID())")!
        let trackers = WatchSync([])
        app.household.activate(ProfileSession(
            identity: ProfileIdentity(rawValue: "kid"), mode: .kid,
            store: ExistingProfileStore(library: LibraryModel(store: InMemoryLibraryStore()),
                                        episodeProgress: EpisodeProgressStore(defaults: defaults), watchSync: trackers,
                                        pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults),
            contentPolicy: ProfileContentPolicy(maximumAge: 7, unknownRatings: .block), capabilities: .persistentKid,
            ownerPolicy: app.parentalControls))
        let kid = HomeModel.live(app: app)
        await kid.load()
        #expect(kid.kidsShelves.map(\.id) == ["a", "b"] && isGeneralFree(kid))
    }
}
