import Foundation
import Synchronization
import Testing
@testable import DenKit

private final class AtlasDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

@Suite("Atlas diagnostics privacy")
struct AtlasDiagnosticsPrivacyTests {
    @Test("maturity failures expose no title or provider error to any diagnostics sink")
    func maturityFailureDiagnosticIsContentFree() async {
        struct PrivateFailure: Error, CustomStringConvertible {
            let description = "PRIVATE_ATLAS_åäö"
        }
        let mock = MockHTTPClient().onSequence("/index/title/movie/876546.json", [
            .failure(PrivateFailure()), .failure(PrivateFailure()),
        ])
        let diagnostics = AtlasDiagnosticsCapture()
        let remote = AtlasDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [diagnostics, ring, remote], minLevel: .debug)
        let atlas = AtlasIndex(
            httpClient: mock, baseURL: URL(string: "https://atlas.example")!, diagnostics: log
        )
        let id = MediaIdentifier(876_546, .movie)

        #expect(await atlas.maturityEvidence(for: id) == nil)
        _ = await atlas.maturity(for: id)
        log.flush()

        let expected = ["atlas maturity evidence: unavailable", "atlas maturity: request_failed"]
        #expect(diagnostics.messages == expected)
        #expect(remote.messages == expected)
        #expect(ring.snapshot().map(\.message) == expected)
        let joined = expected.joined(separator: "\n")
        for privateValue in ["876546", "PRIVATE_ATLAS", "åäö"] {
            #expect(!joined.contains(privateValue))
        }
    }
}
