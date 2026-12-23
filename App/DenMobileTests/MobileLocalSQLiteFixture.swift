@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@MainActor
final class MobileLocalSQLiteFixture: MobileSQLiteBackedTestFixture {
    let root: URL
    let state: MobileAppState
    let library: LibraryModel
    let episodes: EpisodeLibraryModel
    private var additionalOwners: [AnyObject] = []

    private init(root: URL, state: MobileAppState, library: LibraryModel, episodes: EpisodeLibraryModel) {
        self.root = root
        self.state = state
        self.library = library
        self.episodes = episodes
    }

    static func open(prefix: String) async throws -> MobileLocalSQLiteFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(), localLibraryDirectory: root
        )
        await state.start()
        state.continueLocally()
        return MobileLocalSQLiteFixture(
            root: root, state: state,
            library: try #require(state.library), episodes: try #require(state.localEpisodes)
        )
    }

    func observe(_ owner: AnyObject) {
        additionalOwners.append(owner)
    }

    var sqliteFixtureOwners: [AnyObject] {
        [state, library, episodes] + additionalOwners
    }

    var retireSQLiteFixture: () async -> Void {
        { [weak library, weak episodes] in
            episodes?.setRuntimeActive(false)
            library?.setRuntimeActive(false)
        }
    }

    var removeSQLiteFixture: () throws -> Void {
        let root = root
        return { try FileManager.default.removeItem(at: root) }
    }
}
