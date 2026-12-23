import Foundation
import Testing
@testable import DenKit

/// OSHash decides whether a subtitle is matched to the EXACT encode being played — the only match that
/// is guaranteed in sync. It had no tests, and its failure is silent by design: a wrong hash doesn't
/// error, it just never matches, and the viewer gets subtitles that drift. So the arithmetic is pinned
/// against a hand-computed value rather than against itself.
@Suite("OpenSubtitles hash")
struct OpenSubtitlesHashTests {
    private static let chunk = 65_536
    private let url = URL(string: "https://cdn.example/movie.mkv")!

    /// A body whose u64 words are trivially summable, so the expected hash can be worked out by hand
    /// instead of copied from the implementation's own output.
    private func chunkOf(byteValue: UInt8) -> Data {
        Data(repeating: byteValue, count: Self.chunk)
    }

    private func client(head: MockHTTPClient.Stub, tail: MockHTTPClient.Stub,
                        total: Int) -> MockHTTPClient {
        let mock = MockHTTPClient()
        // Both reads hit the same URL, so they are stubbed as a sequence: head first, then tail.
        mock.onSequence("movie.mkv", [head, tail])
        return mock
    }

    @Test("the hash is size + the two chunk sums, wrapping, as 16 hex digits")
    func test_knownValue() async {
        let total = 1_000_000
        // Every byte 0x01 → each little-endian u64 word is 0x0101010101010101.
        let word: UInt64 = 0x0101_0101_0101_0101
        let words = UInt64(Self.chunk / 8)
        // head and tail are identical here, so both contribute the same sum.
        let expected = UInt64(total) &+ (word &* words) &+ (word &* words)

        let mock = client(head: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                          tail: .partial(chunkOf(byteValue: 1), from: total - Self.chunk, total: total),
                          total: total)
        let got = await OpenSubtitlesHash.compute(url: url, http: mock)
        // Spelled out rather than formatted here: formatting it with `%016x` in both places once hid that the high
        // 32 bits were dropped, and no subtitle hash-matched on the TV.
        #expect(expected == 0x4040_4040_404F_8240)
        #expect(got?.hash == "40404040404f8240")
        #expect(got?.size == total)
        // Always 16 digits — OpenSubtitles matches on the string, so a short hash matches nothing.
        #expect(got?.hash.count == 16)
    }

    @Test("the sum wraps rather than trapping — real files overflow u64 routinely")
    func test_wrapsOnOverflow() async {
        // 0xFF bytes make every word 0xFFFF…, so 8192 words per chunk overflow many times over. An
        // implementation using + instead of &+ would crash here rather than return a hash.
        let total = 4_000_000_000
        let mock = client(head: .partial(chunkOf(byteValue: 0xFF), from: 0, total: total),
                          tail: .partial(chunkOf(byteValue: 0xFF), from: total - Self.chunk, total: total),
                          total: total)
        let got = await OpenSubtitlesHash.compute(url: url, http: mock)
        #expect(got != nil, "overflow must wrap, not trap")
        #expect(got?.size == total)
    }

    @Test("a file below the 128 KiB floor has no hash")
    func test_tooSmall() async {
        // The spec reads 64 KiB from each end; a file smaller than both together cannot supply them.
        let total = Self.chunk + 10
        let mock = client(head: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                          tail: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                          total: total)
        #expect(await OpenSubtitlesHash.compute(url: url, http: mock) == nil)
    }

    @Test("a server that won't do ranges yields no hash, and no giant download")
    func test_rangeNotHonoured() async {
        // 200 instead of 206: the server is sending the whole file. Hashing it would be wrong AND would
        // pull gigabytes onto an Apple TV, so this must decline.
        let mock = MockHTTPClient()
        mock.on("movie.mkv", .ok(chunkOf(byteValue: 1)))
        #expect(await OpenSubtitlesHash.compute(url: url, http: mock) == nil)
    }

    @Test("206 without a usable Content-Range yields no hash")
    func test_noContentRangeTotal() async {
        // Some proxies answer 206 and describe the range as `*` — no total, so no file size, and the
        // size is half the identity OpenSubtitles matches on.
        let mock = MockHTTPClient()
        mock.on("movie.mkv", .partial(chunkOf(byteValue: 1), from: 0, total: nil))
        #expect(await OpenSubtitlesHash.compute(url: url, http: mock) == nil)
    }

    @Test("a short body is not padded into a wrong hash")
    func test_shortBodyRejected() async {
        // Fewer bytes than asked for means the read is incomplete; hashing what arrived would produce a
        // confident, wrong answer.
        let total = 1_000_000
        let short = Data(repeating: 1, count: Self.chunk - 1)
        let mock = MockHTTPClient()
        mock.on("movie.mkv", MockHTTPClient.Stub.partial(short, from: 0, total: total))
        #expect(await OpenSubtitlesHash.compute(url: url, http: mock) == nil)
    }

    @Test("a transport failure on either read is a nil, never a partial hash")
    func test_transportFailures() async {
        struct Offline: Error {}
        let total = 1_000_000

        let headFails = MockHTTPClient()
        headFails.on("movie.mkv", .failure(Offline()))
        #expect(await OpenSubtitlesHash.compute(url: url, http: headFails) == nil)

        // The head succeeds and the TAIL fails — the case that would otherwise hash half a file.
        let tailFails = client(head: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                               tail: .failure(Offline()), total: total)
        #expect(await OpenSubtitlesHash.compute(url: url, http: tailFails) == nil)
    }

    @Test("both reads are ranged, and the second asks for the last 64 KiB")
    func test_requestsTheRightRanges() async {
        let total = 1_000_000
        let mock = client(head: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                          tail: .partial(chunkOf(byteValue: 2), from: total - Self.chunk, total: total),
                          total: total)
        _ = await OpenSubtitlesHash.compute(url: url, http: mock)

        let ranges = mock.requestedRangeHeaders
        #expect(ranges.count == 2, "exactly two reads — 128 KiB total, whatever the file size")
        #expect(ranges.first == "bytes=0-65535")
        #expect(ranges.last == "bytes=\(total - Self.chunk)-\(total - 1)")
    }

    @Test("differing content changes the hash; identical content reproduces it")
    func test_distinguishesEncodes() async {
        let total = 1_000_000
        func hash(tailByte: UInt8) async -> String? {
            let mock = client(head: .partial(chunkOf(byteValue: 1), from: 0, total: total),
                              tail: .partial(chunkOf(byteValue: tailByte), from: total - Self.chunk, total: total),
                              total: total)
            return await OpenSubtitlesHash.compute(url: url, http: mock)?.hash
        }
        let a = await hash(tailByte: 2)
        let b = await hash(tailByte: 3)
        let againA = await hash(tailByte: 2)
        #expect(a != nil && b != nil)
        #expect(a != b, "different bytes must not collide — that is the whole point of the hash")
        #expect(a == againA, "the same bytes must reproduce the same hash")
    }
}

extension MockHTTPClient {
    /// The `Range` header of every request made, in order.
    var requestedRangeHeaders: [String] {
        allRequests.compactMap { $0.value(forHTTPHeaderField: "Range") }
    }
}
