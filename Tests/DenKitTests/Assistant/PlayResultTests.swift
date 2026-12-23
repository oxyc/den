import Foundation
import Testing
@testable import DenKit

/// den-spec's play-results vectors (the `spec/` submodule): the address, key and sealed results a TV sends, byte for
/// byte, and the order a receiver may send them in.
@Suite("Play results v1: what a TV reports about a request (den-spec)")
struct PlayResultTests {
    private struct Vectors: Decodable {
        struct Case: Decodable { let nonce: String; let plaintext: String; let sealed: String }
        let id: String
        let address: String
        let key: String
        let results: [Case]
    }

    private let vectors: Vectors

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        vectors = try JSONDecoder().decode(Vectors.self,
                                           from: Data(contentsOf: root.appending(path: "spec/vectors/play-results-v1.json")))
    }

    private let expected: [PlayResult] = [
        PlayResult(state: .preparing, at: 1_789_000_061_000),
        PlayResult(state: .playing, at: 1_789_000_069_000),
        PlayResult(state: .failed, reason: .noSource, at: 1_789_000_066_000),
    ]

    @Test("the request id derives the address and key")
    func test_derivation() throws {
        #expect(PlayResultCodec.address(forRequest: vectors.id) == vectors.address)
        let key = try #require(PlayResultCodec.key(forRequest: vectors.id))
        #expect(LibraryWire.hex(key.withUnsafeBytes { Data($0) }) == vectors.key)
        #expect(PlayResultCodec.address(forRequest: "not an id") == nil)
        #expect(PlayResultCodec.address(forRequest: vectors.id.uppercased()) == nil)
    }

    @Test("every result seals to the vector's bytes and opens back")
    func test_sealMatchesVectors() throws {
        for (result, vector) in zip(expected, vectors.results) {
            #expect(PlayResultCodec.plaintext(result) == Data(vector.plaintext.utf8))
            #expect(PlayResultCodec.plaintext(result).count == 128)
            let nonce = try #require(LibraryWire.fromHex(vector.nonce))
            let sealed = try #require(PlayResultCodec.seal(result, forRequest: vectors.id, nonce: nonce))
            #expect(sealed.address == vectors.address)
            #expect(sealed.sealed == vector.sealed)
            #expect(sealed.sealed.count == 208)
            #expect(PlayResultCodec.open(vector.sealed, forRequest: vectors.id) == result)
        }
    }

    @Test("a result opened under another request's key does not open")
    func test_otherRequestDoesNotOpen() {
        let other = String(repeating: "a", count: 32)
        #expect(PlayResultCodec.open(vectors.results[0].sealed, forRequest: other) == nil)
    }

    @Test("a fresh nonce gives a different sealed result each time, and both open")
    func test_freshNonce() throws {
        let result = expected[0]
        let first = try #require(PlayResultCodec.seal(result, forRequest: vectors.id))
        let second = try #require(PlayResultCodec.seal(result, forRequest: vectors.id))
        #expect(first.sealed != second.sealed)
        #expect(PlayResultCodec.open(second.sealed, forRequest: vectors.id) == result)
    }

    // MARK: - Order

    @MainActor
    private final class Sent: @unchecked Sendable {
        var results: [PlayResult] = []
        var addresses: Set<String> = []
        let id: String
        init(id: String) { self.id = id }

        func reporter() -> PlayResultReporter {
            PlayResultReporter(requestID: id, post: { [self] address, sealed in
                await record(address, sealed)
            }, now: { Date(timeIntervalSince1970: 1_789_000_000) })
        }

        func record(_ address: String, _ sealed: String) {
            addresses.insert(address)
            if let result = PlayResultCodec.open(sealed, forRequest: id) { results.append(result) }
        }
    }

    @MainActor
    @Test("preparing once, then a terminal state; nothing after playing")
    func test_order() async {
        let sent = Sent(id: vectors.id)
        let reporter = sent.reporter()
        reporter.preparing()
        reporter.preparing()
        reporter.playing()
        reporter.playing()
        reporter.failed(.failed)
        reporter.preparing()
        await reporter.delivered()
        #expect(sent.results.map(\.state) == [.preparing, .playing])
        #expect(sent.addresses == [vectors.address])
    }

    @MainActor
    @Test("a failed request may still play, but never prepares again")
    func test_playingAfterFailed() async {
        let sent = Sent(id: vectors.id)
        let reporter = sent.reporter()
        reporter.preparing()
        reporter.failed(.noSource)
        reporter.failed(.failed)
        reporter.preparing()
        reporter.playing()
        await reporter.delivered()
        #expect(sent.results.map(\.state) == [.preparing, .failed, .playing])
        #expect(sent.results[1].reason == .noSource)
    }

    @MainActor
    @Test("one reporter per request id, none for an id that cannot address results")
    func test_registry() {
        let results = PlayResults(post: { _, _ in })
        let first = results.reporter(for: vectors.id)
        #expect(first != nil)
        #expect(results.reporter(for: vectors.id) === first)
        #expect(results.reporter(for: nil) == nil)
        #expect(results.reporter(for: "short") == nil)
    }
}
