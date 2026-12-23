import DenKit
import Foundation
import Testing
@testable import Den

/// The subtitle re-sync log line is read from the shared diagnostics ring, i.e. the final event every
/// sink receives. It must carry no part of the source URL: a scout `/p/<ticket>` last component is a
/// live bearer credential that `Redactor` cannot recognise on its own.
@MainActor
@Suite("Subtitle re-sync log carries no source URL", .serialized)
struct SubtitleResyncLogRedactionTests {
    nonisolated private static let ticket = "k3J9xQ2vN8mL0pR4sT7uW1yZ5aB6cD-eF_gH2iJ3kL4mN5oP6qR7sT8uV9wX0yZ"
    private static let secrets = [
        ticket, "release.name.2160p.REMUX.mkv", "debrid-secret-token", "addonSecret123",
        "cred-in-query", "resync=1", "/p/", "scout.example", "cdn.debrid.example", "addon.example",
    ]

    nonisolated private static let urls = [
        "https://scout.example:8080/p/\(ticket)",
        "https://cdn.debrid.example/dl/debrid-secret-token/release.name.2160p.REMUX.mkv?sig=cred-in-query",
        "https://addon.example/addonSecret123/play/\(ticket)?token=cred-in-query&resync=1",
    ]

    private func request(_ url: String) -> PlayerHost.SubtitleResyncRequest {
        .init(
            sessionID: UUID(), sourceGeneration: 1,
            source: .init(streamID: 3, streamURL: URL(string: url)!, releaseIdentity: "release"),
            audioStreamIndex: 2,
            subtitle: .init(id: "os-1", language: "en", url: URL(string: "https://subs.example/s/1.srt")!),
            sequence: 1, contentKey: "tv-1-s1e1"
        )
    }

    private func lastEvent(afterPublishing outcome: PlayerHost.SubtitleResyncOutcome,
                           url: String) throws -> String {
        let suite = "SubtitleResyncLogRedactionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DenLog.sharedRingBuffer.clear()
        PlayerView.publishSubtitleResync(outcome, request: request(url), model: PlayerModel(candidates: []),
                                         locale: Locale(identifier: "en_US"), defaults: defaults)
        DenLog.shared.flush()
        let events = DenLog.sharedRingBuffer.snapshot().filter { $0.message.hasPrefix("subtitle resync:") }
        return try #require(events.last).message
    }

    @Test("success and failure log lines omit every URL component", arguments: urls)
    func logLineOmitsSourceURL(url: String) throws {
        let synced = try lastEvent(afterPublishing: .synced(url: URL(string: url)!, viaSparse: true, offset: 1.5),
                                   url: url)
        let failed = try lastEvent(afterPublishing: .failed(.http(502)), url: url)
        for line in [synced, failed] {
            for secret in Self.secrets { #expect(!line.contains(secret), "\(secret) leaked into: \(line)") }
            #expect(!line.contains("os-1"), "the addon's subtitle id is not a diagnostic field: \(line)")
            #expect(line.contains("audio=2"))
        }
        #expect(synced.contains("outcome=synced mode=sparse"))
        #expect(failed.contains("outcome=failed reason=http"))
    }
}
