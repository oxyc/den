import AVFoundation
import Foundation
import Testing
@testable import DenKit

/// The tvOS and iOS trailer players both select through `TrailerCandidateCursor`; the app test targets drive each
/// player over the same fixture list (refused, missing, portrait, landscape) and expect the landscape file.
@Suite("Trailer candidate cursor")
struct TrailerCandidateCursorTests {
    private let first = URL(string: "https://trailers.invalid/first")!
    private let second = URL(string: "https://trailers.invalid/second")!

    private func media(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures/media"))
    }

    @Test("keeps order and refuses only failed items")
    func orderedRefusal() {
        let refused = RefusedTrailers()
        var cursor = TrailerCandidateCursor(candidates: [first, second], refused: refused)

        #expect(cursor.current == first)
        #expect(cursor.refuseCurrent() == second)
        #expect(cursor.skipCurrent() == nil)
        #expect(cursor.current == nil)

        #expect(refused.playable([first, second]) == [second])
    }

    @Test("a portrait skip does not refuse the URL for another surface")
    func skipDoesNotRefuse() {
        let refused = RefusedTrailers()
        var cursor = TrailerCandidateCursor(candidates: [first, second], refused: refused)

        #expect(cursor.skipCurrent() == second)
        #expect(refused.playable([first, second]) == [first, second])
    }

    @Test("a second player starts after a URL the first one refused")
    func sharedRefusal() {
        let refused = RefusedTrailers()
        var earlier = TrailerCandidateCursor(candidates: [first, second], refused: refused)
        earlier.refuseCurrent()

        let later = TrailerCandidateCursor(candidates: [first, second], refused: refused)
        #expect(later.current == second)
    }

    @Test("reads portrait and landscape from the video track")
    func shapeOfFixtures() async throws {
        #expect(await TrailerCandidateCursor.shape(of: AVURLAsset(url: try media("portrait"))) == .portrait)
        #expect(await TrailerCandidateCursor.shape(of: AVURLAsset(url: try media("sample")))
                == .landscape(preCropped: false))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).mp4")
        #expect(await TrailerCandidateCursor.shape(of: AVURLAsset(url: missing)) == nil)
    }

    @Test("a clean aperture that trims the height reads as pre-cropped")
    func preCropped() {
        let full = CGSize(width: 1920, height: 1080)
        #expect(TrailerCandidateCursor.shape(full: full, clean: CGSize(width: 1920, height: 800))
                == .landscape(preCropped: true))
        #expect(TrailerCandidateCursor.shape(full: full, clean: full) == .landscape(preCropped: false))
        #expect(TrailerCandidateCursor.shape(full: .zero, clean: .zero) == nil)
    }
}
