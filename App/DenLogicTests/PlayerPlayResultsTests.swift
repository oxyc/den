import DenKit
import Foundation
import Testing
@testable import Den

/// What the player made for a Play on TV request tells its sender (den-spec play-results-v1 §3): `playing` only from
/// media the player shows, `failed` when it gives up or closes first.
@MainActor
@Suite("Play on TV results from the player")
struct PlayerPlayResultsTests {
    private static let requestID = "00112233445566778899aabbccddeeff"
    private let url = URL(string: "https://x/a.mkv")!

    @MainActor
    private final class Sent {
        private var sealed: [String] = []
        lazy var reporter = PlayResultReporter(requestID: PlayerPlayResultsTests.requestID,
                                               post: { [self] _, value in await record(value) })

        private func record(_ value: String) { sealed.append(value) }

        func states() async -> [String] {
            await reporter.delivered()
            let id = PlayerPlayResultsTests.requestID
            let opened: [PlayResult] = sealed.compactMap { PlayResultCodec.open($0, forRequest: id) }
            return opened.map { result -> String in
                guard let reason = result.reason else { return result.state.rawValue }
                return "\(result.state.rawValue):\(reason.rawValue)"
            }
        }
    }

    private func model(_ stub: StubBackend, _ sent: Sent) async -> PlayerModel {
        let model = PlayerModel(candidates: [url], playResults: sent.reporter, makeBackend: { _ in stub })
        // Only the rendered frame and the moving playhead are under test, not the elapsed-time backstop.
        model.confirmBackstop = .infinity
        await model.start()
        return model
    }

    @Test("a rendered frame says playing, once; nothing before it does")
    func test_renderedFrameSaysPlaying() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let sent = Sent()
        let model = await model(stub, sent)

        await model.refreshState(generation: model.generation)
        #expect(await sent.states().isEmpty, "a source that loaded and plays but shows no frame is not playing")

        stub.reportedFirstFrame = true
        await model.refreshState(generation: model.generation)
        await model.refreshState(generation: model.generation)
        #expect(await sent.states() == ["playing"])
        model.stop()
        #expect(await sent.states() == ["playing"], "closing a playing player never turns it into a failure")
    }

    @Test("the elapsed-time backstop uncovers the player but never says playing")
    func test_backstopDoesNotSayPlaying() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let sent = Sent()
        let model = await model(stub, sent)
        model.confirmBackstop = 0

        await model.refreshState(generation: model.generation)
        #expect(model.videoConfirmed)
        #expect(await sent.states().isEmpty)

        stub.reportedFirstFrame = true
        await model.refreshState(generation: model.generation)
        #expect(await sent.states() == ["playing"], "real evidence after the backstop still counts")
        model.stop()
    }

    @Test("a player that gives up before showing anything says failed")
    func test_endedWithoutPlayingFails() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false]
        let sent = Sent()
        let model = await model(stub, sent)
        guard case .failed = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(await sent.states() == ["failed:failed"])
    }

    @Test("a player closed before its first frame says failed, and a replaced play says superseded")
    func test_closedBeforePlaying() async {
        let closedStub = StubBackend(kind: .universal)
        closedStub.reportedState = .playing
        closedStub.reportedFirstFrame = false
        let closed = Sent()
        let closedModel = await model(closedStub, closed)
        closedModel.stop()
        #expect(await closed.states() == ["failed:failed"])

        let replacedStub = StubBackend(kind: .universal)
        replacedStub.reportedState = .playing
        replacedStub.reportedFirstFrame = false
        let replaced = Sent()
        let replacedModel = await model(replacedStub, replaced)
        replaced.reporter.failed(.superseded)   // what `Router.present` does to the route a newer play replaces
        replacedModel.stop()
        #expect(await replaced.states() == ["failed:superseded"], "the close that follows adds nothing")
    }
}
