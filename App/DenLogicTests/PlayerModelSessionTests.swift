import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("PlayerModel on the shared playback session")
struct PlayerModelSessionTests {
    /// The backend is reused across a fallback, and a switch latched on it used to cover the
    /// replacement source forever once that one played on the native route.
    @Test("a reused backend never carries a decoder-switch cover into the replacement source")
    func decoderSwitchIsScopedToOneSourceLoad() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = true
        let urls = [URL(string: "https://x/a.mkv")!, URL(string: "https://x/b.mkv")!]
        let model = PlayerModel(candidates: urls, makeBackend: { _ in stub })
        await model.start()
        await model.refreshState(generation: model.generation)

        stub.reportedSwitchingDecoder = true
        await model.refreshState(generation: model.generation)
        #expect(PlayerView.cover(model) == .switchingDecoder)

        await model.load(index: 1)
        #expect(model.backend === stub, "the replacement reuses the same backend")
        #expect(PlayerView.cover(model) != .switchingDecoder, "the new source starts with ordinary loading semantics")
        await model.refreshState(generation: model.generation)
        #expect(PlayerView.cover(model) == nil, "the replacement's first frame retires its cover")

        stub.reportedSwitchingDecoder = true
        await model.refreshState(generation: model.generation)
        #expect(PlayerView.cover(model) == .switchingDecoder, "the replacement can arm its own switch")
        model.stop()
        #expect(PlayerView.cover(model) != .switchingDecoder, "dismissal retires the switch presentation")
    }
}
