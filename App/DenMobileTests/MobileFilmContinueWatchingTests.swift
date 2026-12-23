@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile film Continue Watching removal")
@MainActor
struct MobileFilmContinueWatchingTests {
    @Test("a film is removed from Continue Watching through the same dismissal as a series")
    func filmDismissalIsStored() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-film-dismiss-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(), localLibraryDirectory: root
        )
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let episodes = try #require(state.localEpisodes)
        let film = MediaIdentifier(609_010, .movie)
        let context = MobileContentContext(state: state, library: library)
        let presentation = try #require(library.presentationLease(for: film))
        #expect(await MobileContinueWatching.dismiss(
            film, state: state, library: library, context: context, presentation: presentation
        ))
        #expect(await episodes.titleDismissals()[film] != nil)
    }
}
