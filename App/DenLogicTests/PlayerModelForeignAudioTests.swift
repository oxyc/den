import DenKit
import Foundation
import Testing
@testable import Den

/// An automatic source pick whose file turns out to be audible only in a language nobody asked for moves on to the
/// next release the way a failed open does; a release the viewer chose plays on. The host's judgement of the tracks
/// (`TrackAutoPick.foreignOnlyAudio`) is tested in DenKit; this drives what the model does with the verdict.
@MainActor
@Suite("PlayerModel foreign-only audio")
struct PlayerModelForeignAudioTests {
    private let sources = (0..<3).map { URL(string: "https://x/\($0).mkv")! }
    private let polish = TrackAutoPick.ForeignOnlyAudio(tracks: ["pl"], wanted: ["en"])

    private func started(viewerChoseFirst: Bool = false) async -> (PlayerModel, StubBackend) {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: sources, makeBackend: { _ in stub })
        if viewerChoseFirst { model.playbackSession.viewerChosen = [0] }
        await model.start()
        return (model, stub)
    }

    @Test("an automatic pick moves to the next release, and each release is judged once")
    func movesOn() async {
        let (model, stub) = await started()
        #expect(stub.loadedURLs == [sources[0]])
        await model.audioIsForeign(polish, streamIndex: 0)
        #expect(model.index == 1)
        #expect(stub.loadedURLs == [sources[0], sources[1]])
        model.stop()
    }

    @Test("when every release is foreign the first one is played again, and it stays")
    func exhausted() async {
        let (model, stub) = await started()
        await model.audioIsForeign(polish, streamIndex: 0)
        await model.audioIsForeign(polish, streamIndex: 1)
        await model.audioIsForeign(polish, streamIndex: 2)
        #expect(model.index == 0, "the first one passed over plays rather than an error")
        #expect(stub.loadedURLs == [sources[0], sources[1], sources[2], sources[0]])
        await model.audioIsForeign(polish, streamIndex: 0)
        #expect(stub.loadedURLs.count == 4, "it is not judged again, so nothing loops")
        #expect(model.errorMessage == nil)
        model.stop()
    }

    @Test("a release the viewer chose is never left for its audio")
    func viewerChoiceStays() async {
        let (model, stub) = await started(viewerChoseFirst: true)
        await model.audioIsForeign(polish, streamIndex: 0)
        #expect(model.index == 0)
        #expect(stub.loadedURLs == [sources[0]])
        model.stop()
    }

    @Test("a report for a source already left is dropped")
    func staleReport() async {
        let (model, stub) = await started()
        await model.audioIsForeign(polish, streamIndex: 0)
        await model.audioIsForeign(polish, streamIndex: 0)
        #expect(stub.loadedURLs == [sources[0], sources[1]])
        model.stop()
    }
}
