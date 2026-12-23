import Foundation
import CryptoKit
import Testing
@testable import DenKit

@Suite("Shared Rust sync policy")
struct SyncCoreTests {
    @Test("vendored native artifacts match their source-pinned manifest")
    func artifactIntegrity() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let package = root.appending(path: "Vendor/DenCore")
        struct Manifest: Decodable { let sourceDigest: String; let artifacts: [String: String] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: package.appending(path: "SOURCE.json")))
        #expect(manifest.sourceDigest.count == 64)
        for (path, expected) in manifest.artifacts {
            let digest = SHA256.hash(data: try Data(contentsOf: package.appending(path: path)))
            #expect(digest.map { String(format: "%02x", $0) }.joined() == expected)
        }
    }
    /// Read from the vendored package, not from a copy kept here: a fixture this repo maintains itself can
    /// drift from the one the policy is actually held to, and then "both run the same cases" is only a claim.
    /// `vendor.mjs` ships it beside the binary it was proved against, and the manifest covers it.
    @Test("the native binary runs the same golden cases as Rust and WASM")
    func bindingContract() throws {
        var fixtureRoot = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { fixtureRoot.deleteLastPathComponent() }
        let url = fixtureRoot.appending(path: "Vendor/DenCore/policy-v1.json")
        let data = try JSONValue.parse(Data(contentsOf: url))
        guard case .object(let fixture) = data, case .array(let cases) = fixture["cases"] else {
            Issue.record("Malformed policy fixture"); return
        }
        // Neutral Apple client builds intentionally omit den-core's server-execution `hearth` feature.
        // Prove those retired ops are rejected while every neutral client op still matches the golden corpus.
        let retiredHearthOps: Set<String> = [
            "download_merge", "download_status", "download_next", "download_retry",
            "download_prune", "download_cancel_safe", "download_escalate", "rank_releases",
        ]
        for item in cases {
            guard case .object(let test) = item, case .object(let request) = test["request"] else {
                Issue.record("Malformed policy case"); continue
            }
            if case .string(let op) = request["op"], retiredHearthOps.contains(op) {
                do {
                    let _: JSONValue = try SyncCore.call(request)
                    Issue.record("Neutral client binary must reject retired server op \(op)")
                } catch SyncCore.Failure.rejected(let actual) {
                    #expect(actual == "invalid_request")
                }
                continue
            }
            if case .string(let code) = test["error"] {
                do {
                    let _: JSONValue = try SyncCore.call(request)
                    Issue.record("Expected policy rejection")
                } catch SyncCore.Failure.rejected(let actual) { #expect(actual == code) }
            } else {
                let result: JSONValue = try SyncCore.call(request)
                #expect(result == test["ok"])
            }
        }
    }

    /// `LibraryRecord.watchedThreshold` is a Swift literal and den-sync's `WATCHED` is a Rust one; nothing in
    /// either build makes them agree. Comparing Swift constants to each other cannot catch that — both move
    /// together — so ask the vendored binary where its boundary actually is. A timeless bit with nothing held
    /// is flagged watched at or above `WATCHED` and left alone below it, which reads the constant out of the
    /// policy without it having to expose one. Resolution is the step either side: a move of 0.01 or more fails.
    @Test("the library's watched threshold is the policy's own")
    func watchedThresholdMatchesThePolicy() throws {
        func action(forBit value: Double) throws -> JSONValue? {
            let row: [String: JSONValue] = [
                "kind": .string("ep"), "schema": .number(2),
                "title": .object(["type": .string("tv"), "id": .number(1399)]),
                "season": .number(1), "episode": .number(2),
                "progress": .object(["value": .number(value), "viewing": .number(0),
                                     "at": .array([.number(0), .number(0), .string("")])]),
            ]
            let result: [String: JSONValue] = try SyncCore.call(
                ["op": .string("episode_mark"), "row": .object(row), "mark": .null])
            return result["action"]
        }
        let threshold = LibraryRecord.watchedThreshold
        #expect(try action(forBit: threshold) == .string("flag"), "the policy counts the library's own threshold as watched")
        #expect(try action(forBit: threshold - 0.01) == .string("keep"), "and anything under it as unfinished")
    }

    @Test("a remote edit within the same millisecond is never erased")
    func subMillisecondOrdering() throws {
        let id = MediaIdentifier(550, .movie)
        let local = Date(timeIntervalSince1970: 2.0002)
        let remote = Date(timeIntervalSince1970: 2.0008)
        for kind in [PendingPush.Kind.unwatched, .list, .rating] {
            let push = PendingPush(kind: kind, id: id, added: false, rating: nil, at: local, enqueuedAt: local)
            let snapshot = TrackerJournalSnapshot(
                watched: kind == .unwatched ? [WatchedMark(item: TrackedItem(id: id), watchedAt: remote)] : [],
                watchlist: kind == .list ? [WatchlistEntry(id: id, addedAt: remote)] : [],
                ratings: kind == .rating ? [RatingChange(id: id, rating: 10, ratedAt: remote)] : [], episodesComplete: true)
            #expect(try SyncCore.decision(push, snapshot: snapshot, simkl: false).action == .hold)
        }
    }
}
