import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A requester's side of play-results-v1: what it shows for the results it reads, and what it asks den-edge for.
@Suite("Play results v1: the requester waits for the TV's word")
struct PlayResultWatchTests {
    private let id = String(repeating: "ab", count: 16)
    private let base = URL(string: "https://edge.test")!

    private func sealed(_ result: PlayResult, for request: String? = nil) throws -> String {
        try #require(PlayResultCodec.seal(result, forRequest: request ?? id)).sealed
    }

    private let preparing = PlayResult(state: .preparing, at: 1_000)
    private let playing = PlayResult(state: .playing, at: 3_000)
    private let noSource = PlayResult(state: .failed, reason: .noSource, at: 2_000)

    /// Reads answered in order, recording what was asked.
    private final class Script: @unchecked Sendable {
        var answers: [[String]?]
        var asked: [(after: Int, wait: Int)] = []
        var slept = 0
        var clock = Date(timeIntervalSince1970: 1_789_000_000)
        init(_ answers: [[String]?]) { self.answers = answers }

        var read: PlayResultWatcher.Read {
            { [self] _, after, wait in
                asked.append((after, wait))
                return answers.isEmpty ? [] : answers.removeFirst()
            }
        }
    }

    @MainActor
    private func watch(_ script: Script, isCurrent: @escaping () -> Bool = { true }) async -> (ended: Bool, seen: [PlayResult]) {
        var seen: [PlayResult] = []
        let ended = await PlayResultWatcher.watch(
            requestID: id, now: { script.clock },
            sleep: { script.slept += 1; script.clock.addTimeInterval(Double($0.components.seconds)) },
            isCurrent: isCurrent, read: script.read, seen: { seen.append($0) })
        return (ended, seen)
    }

    // MARK: - Order

    @Test("the highest state wins whatever order they arrive in; ties go to the latest")
    func test_strongest() {
        #expect(PlayResult.strongest([playing, noSource, preparing]) == playing)
        #expect(PlayResult.strongest([preparing, noSource]) == noSource)
        #expect(PlayResult.strongest([noSource, preparing, noSource]) == noSource)
        let later = PlayResult(state: .failed, reason: .expired, at: 9_000)
        #expect(PlayResult.strongest([later, noSource]) == later)
        #expect(PlayResult.strongest([]) == nil)
    }

    @Test("only expired and failed are worth a new request")
    func test_canRetry() {
        let retryable = [PlayResultReason.notAllowed, .noSource, .noTrailer, .expired, .superseded, .failed].filter(\.canRetry)
        #expect(retryable == [.expired, .failed])
    }

    // MARK: - Watching

    @MainActor
    @Test("preparing, then playing: each change is shown once and the wait ends at playing")
    func test_watchEndsAtPlaying() async throws {
        let script = Script([[], [try sealed(preparing)], [try sealed(preparing), try sealed(playing)]])
        let (ended, seen) = await watch(script)
        #expect(seen == [preparing, playing])
        #expect(ended == false)
        // An early empty answer is never asked again at once, and each read names how many results it already holds.
        #expect(script.slept == 1)
        #expect(script.asked.map(\.after) == [0, 0, 1])
        #expect(script.asked.allSatisfy { $0.wait == PlayResultClient.heldSeconds })
    }

    @MainActor
    @Test("a result sealed for another request, and a replayed one, change nothing")
    func test_otherAndReplayedResults() async throws {
        let stranger = try sealed(playing, for: String(repeating: "cd", count: 16))
        let preparingSealed = try sealed(preparing)
        let failedSealed = try sealed(noSource)
        let script = Script([
            [stranger], [stranger, preparingSealed], [stranger, preparingSealed, preparingSealed],
            [stranger, preparingSealed, preparingSealed, failedSealed],
            [stranger, preparingSealed, preparingSealed, failedSealed, try sealed(playing)],
        ])
        let (ended, seen) = await watch(script)
        // The stranger's `playing` never confirms this request; the replayed `preparing` is not shown twice.
        #expect(seen == [preparing, noSource, playing])
        #expect(ended == false)
    }

    @MainActor
    @Test("a failed request that then plays is shown as playing")
    func test_failedThenPlaying() async throws {
        let failed = try sealed(noSource)
        let script = Script([[failed], [failed, try sealed(playing)]])
        let (ended, seen) = await watch(script)
        #expect(seen == [noSource, playing])
        #expect(ended == false)
    }

    @MainActor
    @Test("with no word inside the play window the wait ends unconfirmed, after the window and no later")
    func test_windowEnds() async {
        let script = Script([])
        let (ended, seen) = await watch(script)
        #expect(ended)
        #expect(seen.isEmpty)
        #expect(script.slept > 0)
        #expect(script.clock.timeIntervalSince(Date(timeIntervalSince1970: 1_789_000_000)) >= PlayResultWatcher.window)
    }

    @MainActor
    @Test("a failed read waits and asks again, and a request the caller no longer owns reports nothing")
    func test_failedReadAndDisowned() async throws {
        let recovered = Script([nil, [try sealed(playing)]])
        let (ended, seen) = await watch(recovered)
        #expect(seen == [playing])
        #expect(ended == false)
        #expect(recovered.slept == 1)

        let script = Script([[try sealed(preparing)]])
        var calls = 0
        let (disowned, shown) = await watch(script, isCurrent: { calls += 1; return calls < 2 })
        #expect(shown.isEmpty)
        #expect(disowned)
    }

    @MainActor
    @Test("an id that cannot address results is never watched")
    func test_badID() async {
        let script = Script([])
        let ended = await PlayResultWatcher.watch(requestID: "short", read: script.read, seen: { _ in })
        #expect(ended)
        #expect(script.asked.isEmpty)
    }

    // MARK: - den-edge

    @Test("a read names the address, what it holds and how long to wait, with the member proof")
    func test_clientRequest() async throws {
        let address = try #require(PlayResultCodec.address(forRequest: id))
        let body = #"{"results":["abc","def"]}"#
        let mock = MockHTTPClient().on("/play/result/", .json(body, status: 200))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(0..<32)))
        let client = PlayResultClient(http: mock, baseURL: base, member: { keys })

        #expect(await client.read(address: address, after: 1, wait: 25) == ["abc", "def"])
        let request = try #require(mock.lastRequest)
        #expect(request.url?.path == "/play/result/\(address)")
        #expect(request.url?.query == "after=1&wait=25")
        #expect(request.value(forHTTPHeaderField: "x-den-library-member") == "\(keys.id):\(keys.member)")
        #expect(request.httpMethod == nil || request.httpMethod == "GET")
    }

    @Test("a refused, failed or member-less read is nil, and without a member nothing is asked")
    func test_clientFailures() async {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(0..<32)))
        for stub in [MockHTTPClient.Stub.status(403), .status(500), .json("{}", status: 200),
                     .failure(URLError(.notConnectedToInternet))] {
            let mock = MockHTTPClient().on("/play/result/", stub)
            #expect(await PlayResultClient(http: mock, baseURL: base, member: { keys })
                .read(address: String(repeating: "0", count: 32), after: 0, wait: 1) == nil)
        }
        let mock = MockHTTPClient().on("/play/result/", .json(#"{"results":[]}"#, status: 200))
        #expect(await PlayResultClient(http: mock, baseURL: base, member: { nil })
            .read(address: String(repeating: "0", count: 32), after: 0, wait: 1) == nil)
        #expect(mock.requestCount == 0)
    }

    // MARK: - The request carries the id its results are addressed by

    @Test("a household play is sealed with the id the requester watches, and a malformed id sends nothing")
    func test_playCarriesRequestID() async throws {
        let key = Data(32..<64)
        let now = Date(timeIntervalSince1970: 1_789_000_000)
        let mock = MockHTTPClient().on("/inbox/append", .status(200))
        let client = InboxClient(http: mock, baseURL: base)
        let push = PlayPush(tmdbId: 1399, mediaType: .tv, title: "Game of Thrones", season: 1, episode: 2)

        #expect(await client.sendPlay(householdPlayKey: key, push: push, requestID: id, now: now))
        struct Body: Decodable { let sealed: String }
        let body = try JSONDecoder().decode(Body.self, from: try #require(mock.lastRequest?.httpBody))
        let opened = try #require(InboxClient.open(body.sealed, key: Pairing.linkEncryptionKey(key), now: now))
        #expect(opened.id == id)

        #expect(await client.sendPlay(householdPlayKey: key, push: push, requestID: id.uppercased(), now: now) == false)
        #expect(mock.requestCount == 1)
        #expect(PlayResultWatcher.newRequestID().count == 32)
        #expect(PlayResultCodec.address(forRequest: PlayResultWatcher.newRequestID()) != nil)
    }
}
