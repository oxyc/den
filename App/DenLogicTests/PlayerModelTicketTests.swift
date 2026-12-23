import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// A play ticket that answers 202 before it redirects must never reach the engine while it does: the engine probes
/// the 202's JSON body as the file, writes SDR display criteria for a Dolby Vision release, and reopens the stream
/// mid-playback once the ticket redirects (Apple TV, 2026-12-10).
@MainActor
@Suite("PlayerModel play ticket ask")
struct PlayerModelTicketTests {
    private let ticket = URL(string: "http://192.0.2.10:8090/p/TICKET")!
    private let sibling = URL(string: "http://192.0.2.10:8090/p/SIBLING")!

    /// Answers each ask from `script` in turn (the last answer repeats) and counts the asks per URL.
    private final class ScriptedTicket: Sendable {
        private let state: Mutex<(script: [PlayTicketAnswer], asked: [URL])>
        init(_ script: [PlayTicketAnswer]) { state = Mutex((script, [])) }
        var asked: [URL] { state.withLock { $0.asked } }
        func answer(_ url: URL) -> PlayTicketAnswer {
            state.withLock { state in
                state.asked.append(url)
                return state.script.count > 1 ? state.script.removeFirst() : state.script.first ?? .open
            }
        }
    }

    @Test("a ticket answering 202 is waited out, and the engine opens it only once it redirects")
    func waitsForTheRedirect() async {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [ticket, sibling], makeBackend: { _ in stub })
        let script = ScriptedTicket([
            .preparing(progress: nil, retryAfter: nil),
            .preparing(progress: 0.4, retryAfter: 3),
            .open,
        ])
        let loadsAtAsk = Mutex<[Int]>([])
        let waits = Mutex<[Duration]>([])
        let shown = Mutex<[Int?]>([])
        model.ticketAsking.ask = { url, _ in
            loadsAtAsk.withLock { $0.append(stub.loadedURLs.count) }
            return script.answer(url)
        }
        model.ticketAsking.sleep = { wait in
            waits.withLock { $0.append(wait) }
            let percent = await MainActor.run { model.preparing?.percent }
            shown.withLock { $0.append(percent) }
        }

        await model.start()

        #expect(script.asked == [ticket, ticket, ticket])
        #expect(loadsAtAsk.withLock { $0 } == [0, 0, 0], "the engine was handed the ticket while it answered 202")
        #expect(stub.loadedURLs == [ticket], "the same source opens; a 202 is not a failure")
        #expect(waits.withLock { $0 } == [.seconds(PlayTicket.pollInterval), .seconds(3)],
                "asked again at the poll cadence, or after the Retry-After the answer named")
        #expect(stub.calls.contains("play"))
        #expect(shown.withLock { $0 } == [nil, 40], "no progress yet, then the percentage the answer named")
        #expect(model.preparing == nil, "the preparing notice is gone once the source opens")
        model.stop()
    }

    @Test("a dead ticket moves to the next source at once, without waiting and without the engine")
    func deadTicketMovesOn() async {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [ticket, sibling], makeBackend: { _ in stub })
        let answers = Mutex<[URL: PlayTicketAnswer]>([ticket: .dead, sibling: .open])
        let asked = Mutex<[URL]>([])
        model.ticketAsking.ask = { url, _ in
            asked.withLock { $0.append(url) }
            return answers.withLock { $0[url] ?? .open }
        }
        model.ticketAsking.sleep = { _ in Issue.record("a dead answer is never waited on") }

        await model.start()

        #expect(asked.withLock { $0 } == [ticket, sibling])
        #expect(stub.loadedURLs == [sibling], "the dead ticket never reaches the engine")
        #expect(model.endReason == nil)
        model.stop()
    }

    @Test("when every source is dead the title's end state shows, with no cycling")
    func allDeadEndsAsUnavailable() async {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [ticket, sibling], makeBackend: { _ in stub })
        let asked = Mutex<[URL]>([])
        model.ticketAsking.ask = { url, _ in
            asked.withLock { $0.append(url) }
            return .dead
        }
        model.ticketAsking.sleep = { _ in Issue.record("a dead answer is never waited on") }

        await model.start()

        #expect(asked.withLock { $0 } == [ticket, sibling], "each source asked once")
        #expect(stub.loadedURLs.isEmpty)
        #expect(model.endReason == .unavailable)
        #expect(model.endReason?.isTitleUnavailable == true)
        #expect(model.preparing == nil)
    }

    @Test("a source the list called uncached waits as preparing; one it reported nothing for is not ready")
    func readinessReachesTheSession() {
        let model = PlayerModel(candidates: [ticket, sibling],
                                sourceReadiness: [ticket: .unavailable],
                                makeBackend: { _ in StubBackend(kind: .universal) })
        #expect(model.playbackSession.candidates.map(\.readiness) == [.preparable, .unknown],
                "nothing the list didn't call ready is counted ready")
    }

    @Test("a ticket that redirects at once opens after one ask; a direct link is never asked")
    func readyTicketCostsOneAsk() async {
        let direct = URL(string: "https://cdn.example/files/a.mkv")!
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]
        let model = PlayerModel(candidates: [direct, ticket], makeBackend: { _ in stub })
        let script = ScriptedTicket([.open])
        model.ticketAsking.ask = { url, _ in script.answer(url) }
        model.ticketAsking.sleep = { _ in Issue.record("nothing to wait for") }

        await model.start()

        #expect(script.asked == [ticket], "only the ticket is asked, once")
        #expect(stub.loadedURLs == [direct, ticket])
        model.stop()
    }

    @Test("leaving the player during the wait opens nothing")
    func stopDuringWaitOpensNothing() async {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [ticket], makeBackend: { _ in stub })
        let script = ScriptedTicket([.preparing(progress: nil, retryAfter: nil), .open])
        model.ticketAsking.ask = { url, _ in script.answer(url) }
        model.ticketAsking.sleep = { _ in await MainActor.run { model.stop() } }

        await model.start()

        #expect(stub.loadedURLs.isEmpty)
        #expect(script.asked == [ticket])
    }
}
