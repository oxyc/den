import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

private final class ParentalDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

@MainActor
@Suite("Content-policy diagnostics privacy")
struct PolicyDiagnosticsPrivacyTests {
    @Test("a legacy ratings failure exposes no title, policy value, or transport error to any sink")
    func parentalFailureDiagnosticIsContentFree() async {
        struct PrivateFailure: Error, CustomStringConvertible {
            let description = "PRIVATE_RATINGS_åäö"
        }
        let diagnostics = ParentalDiagnosticsCapture()
        let remote = ParentalDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [diagnostics, ring, remote], minLevel: .debug)
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults, diagnostics: log)
        #expect(controls.setCeiling("pg13", pin: nil))

        #expect(await controls.blocks(MediaIdentifier(876_545, .movie), region: "FI") {
            throw PrivateFailure()
        })
        log.flush()

        let expected = ["profile content policy: ratings_unavailable outcome=blocked"]
        #expect(diagnostics.messages == expected)
        #expect(remote.messages == expected)
        #expect(ring.snapshot().map(\.message) == expected)
        let joined = expected.joined(separator: "\n")
        for privateValue in ["876545", "pg13", "FI", "PRIVATE_RATINGS", "åäö"] {
            #expect(!joined.contains(privateValue))
        }
    }
}
