import Foundation
import Testing
@testable import DenKit

/// A play ticket asked before the engine opens it: only a 202 holds the open back, everything else reaches the engine
/// as it did before the ask existed.
@Suite("Play ticket ask")
struct PlayTicketTests {
    private static let ticket = URL(string: "http://192.0.2.10:8090/p/TICKET")!

    private static func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: ticket, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    @Test("Hearth and scout tickets are asked; direct links and deep links are not")
    func recognisesTickets() {
        let tickets = [
            "http://192.0.2.10:8090/p/TICKET",
            "https://box.example:8443/scout/p/TICKET",
            "https://scout.example/CONFIG/play/TOKEN",
            "https://d.example/den/p/TICKET?fresh=1",
        ]
        for raw in tickets { #expect(PlayTicket.isTicket(URL(string: raw)!), "\(raw)") }
        let others = [
            "https://cdn.example/files/Show.S01E03.mkv",
            "https://cdn.example/p/",
            "file:///var/mobile/sample.mp4",
            "den://play/mp4",
            "https://cdn.example/play",
        ]
        for raw in others { #expect(!PlayTicket.isTicket(URL(string: raw)!), "\(raw)") }
    }

    @Test("only a 202 is preparing and only a 404 is dead; progress is clamped and Retry-After kept")
    func classifiesAnswers() {
        for status in [200, 206, 302, 307, 410, 429, 503] {
            #expect(PlayTicketAnswer.classify(Self.response(status), body: Data()) == .open, "\(status)")
        }
        #expect(PlayTicketAnswer.classify(Self.response(404), body: Data(#"{"error":"dead_link"}"#.utf8)) == .dead,
                "a source the service can't deliver is dead, not handed to the engine")
        let body = Data(#"{"state":"downloading","progress":0.35}"#.utf8)
        #expect(PlayTicketAnswer.classify(Self.response(202, ["Retry-After": "5"]), body: body)
                == .preparing(progress: 0.35, retryAfter: 5))
        #expect(PlayTicketAnswer.classify(Self.response(202), body: Data()) == .preparing(progress: nil, retryAfter: nil),
                "a 202 with no body still waits")
        #expect(PlayTicketAnswer.classify(Self.response(202), body: Data(#"{"progress":7}"#.utf8))
                == .preparing(progress: 1, retryAfter: nil))
    }

    @Test("the ask reads a 202's body and returns any other answer on its status line")
    func asksOverTheWire() async {
        let session = MutexURLProtocol.session { request in
            let status = request.url?.lastPathComponent == "WAIT" ? 202 : 302
            let headers = status == 302 ? ["Location": "https://cdn.example/f.mkv"] : ["Content-Type": "application/json"]
            let body = status == 202 ? Data(#"{"state":"downloading","progress":0.5}"#.utf8) : Data()
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                    headerFields: headers)!, body)
        }
        let waiting = await PlayTicket.ask(URL(string: "http://hearth.test/p/WAIT")!, headers: nil, session: session)
        #expect(waiting == .preparing(progress: 0.5, retryAfter: nil))
        let ready = await PlayTicket.ask(URL(string: "http://hearth.test/p/READY")!, headers: nil, session: session)
        #expect(ready == .open)
    }

    @Test("a transport failure says nothing about the source, so the engine opens it")
    func transportFailureOpens() async {
        let session = MutexURLProtocol.session { _ in throw URLError(.cannotConnectToHost) }
        #expect(await PlayTicket.ask(Self.ticket, headers: nil, session: session) == .open)
    }
}

@Suite("Playback session: a ticket still preparing")
struct PlaybackSessionPreparingTests {
    private static let ready = PlaybackSession.Candidate(isReady: true)
    private static let unready = PlaybackSession.Candidate(isReady: false)

    @Test("a ready source still preparing past its start deadline moves on without being marked dead")
    func readySourceMovesOnUncondemned() {
        let session = PlaybackSession(candidates: [Self.ready, Self.ready, Self.ready])
        #expect(session.stillPreparing(waited: 29) == nil)
        #expect(session.stillPreparing(waited: 30) == .init(.next(1)))

        let lone = PlaybackSession(candidates: [Self.ready])
        #expect(lone.stillPreparing(waited: 119) == nil, "the only source gets four times the patience")
        #expect(lone.stillPreparing(waited: 120) == .init(.end(.didNotStart)))
    }

    @Test("a source picked while it still had to download waits for the download")
    func unreadySourceWaits() {
        let session = PlaybackSession(candidates: [Self.unready, Self.ready])
        #expect(session.stillPreparing(waited: 10 * 60) == nil)
        #expect(session.stillPreparing(waited: PlaybackSession.preparingDeadline) == .init(.next(1)))
    }
}
