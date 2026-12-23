import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Saved Continue Watching")
struct SavedContinueWatchingStoreTests {
    private func value(_ ids: [(Int, MediaType, String?)]) -> SavedContinueWatching {
        let records = ids.enumerated().map { index, value in
            LibraryRecord(
                id: MediaIdentifier(value.0, value.1), status: .inProgress, progress: Double(index + 1) / 10,
                addedAt: Date(timeIntervalSince1970: Double(index)), title: "Title \(value.0)",
                at: Date(timeIntervalSince1970: Double(index + 10))
            )
        }
        return SavedContinueWatching(
            records: records,
            subtitles: Dictionary(uniqueKeysWithValues: zip(records, ids).compactMap { pair in
                let (record, value) = pair
                return value.2.map { (record.id, $0) }
            })
        )
    }

    @Test("the complete ordered row and episode labels survive a launch")
    func roundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("continue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = value([(7, .movie, nil), (8, .tv, "S2 · E3"), (9, .movie, nil)])
        let writer = SavedContinueWatchingStore(
            profile: "mobile:owner", policy: "", currentPolicy: { "" }, directory: directory
        )
        await writer.save(expected)
        let reader = SavedContinueWatchingStore(
            profile: "mobile:owner", policy: "", currentPolicy: { "" }, directory: directory
        )
        #expect(await reader.load() == expected)
    }

    /// A paired phone's viewer is `mobile:household:<32 hex>:profile:<32 hex>:owner`; its saved row's staging file
    /// used to be named after the file plus a UUID, past the 255-byte limit (POSIX 63), so it was never kept.
    @Test("a household profile's row is saved through the write lease")
    func householdProfileSaves() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("continue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = "mobile:household:\(String(repeating: "d", count: 32)):profile:"
            + "\(String(repeating: "3", count: 32)):owner"
        let lease = SavedPresentationWriteAuthority().lease()
        let expected = value([(8, .tv, "S1 · E2")])
        let writer = SavedContinueWatchingStore(
            profile: profile, policy: "", currentPolicy: { "" }, directory: directory, writeLease: lease
        )
        await writer.save(expected)
        let reader = SavedContinueWatchingStore(profile: profile, policy: "", currentPolicy: { "" },
                                                directory: directory)
        #expect(await reader.load() == expected)
    }

    @Test("another viewer or policy cannot draw the row")
    func isolated() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("continue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = SavedContinueWatchingStore(
            profile: "mobile:owner", policy: "", currentPolicy: { "" }, directory: directory
        )
        await writer.save(value([(8, .tv, "S1 · E2")]))
        let other = SavedContinueWatchingStore(
            profile: "mobile:kid", policy: "age=7", currentPolicy: { "age=7" }, directory: directory
        )
        let changedPolicy = SavedContinueWatchingStore(
            profile: "mobile:owner", policy: "age=7", currentPolicy: { "age=7" }, directory: directory
        )
        #expect(await other.load() == nil)
        #expect(await changedPolicy.load() == nil)
    }

    @Test("approval revocation cannot reopen or rewrite a saved Continue Watching row")
    @MainActor
    func approvalRevocationFencesReopenAndHeldWriter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("continue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let approved = MediaIdentifier(8, .tv)
        let unrelated = MediaIdentifier(9, .movie)
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        let resolver = PairedTitleMetadataResolver()
        let policyScope = resolver.activateKid(
            identity: "kid-a", policy: policy, approved: [approved, unrelated]
        )
        let originalAuthority = try #require(resolver.currentPresentationCacheScope()?.rawValue)
        let writes = SavedPresentationWriteAuthority()
        let originalLease = writes.lease()
        let original = value([(8, .tv, "S1 · E2")])
        let heldWriter = SavedContinueWatchingStore(
            profile: "mobile:kid-a", policy: originalAuthority,
            // Model the policy string's A→B→A collision: only the unforgeable old commit lease may refuse it.
            currentPolicy: { originalAuthority },
            directory: directory, writeLease: originalLease
        )
        await heldWriter.save(original)

        let stillPolicyScope = resolver.activateKid(
            identity: "kid-a", policy: policy, approved: [unrelated]
        )
        let revokedAuthority = try #require(resolver.currentPresentationCacheScope()?.rawValue)
        writes.invalidate()
        let revokedLease = writes.lease()
        #expect(stillPolicyScope == policyScope,
                "an unrelated live metadata entry stays warm under the policy-only scope")
        #expect(revokedAuthority != originalAuthority,
                "whole-page presentation authority must include exact approvals")

        let reopened = SavedContinueWatchingStore(
            profile: "mobile:kid-a", policy: revokedAuthority,
            currentPolicy: { revokedLease.isCurrent ? revokedAuthority : "retired" },
            directory: directory, writeLease: revokedLease
        )
        #expect(await reopened.load() == nil,
                "the narrower authority cannot draw bytes saved before revocation")

        let staleReplacement = value([(9, .movie, nil)])
        await heldWriter.save(staleReplacement)
        _ = resolver.activateKid(identity: "kid-a", policy: policy, approved: [unrelated, approved])
        let restoredAuthority = try #require(resolver.currentPresentationCacheScope()?.rawValue)
        #expect(restoredAuthority == originalAuthority, "approval ordering must not affect the digest")
        writes.invalidate()
        let restoredLease = writes.lease()
        let restored = SavedContinueWatchingStore(
            profile: "mobile:kid-a", policy: restoredAuthority,
            currentPolicy: { restoredLease.isCurrent ? restoredAuthority : "retired" },
            directory: directory, writeLease: restoredLease
        )
        #expect(await restored.load() == original,
                "a held old writer cannot overwrite the last authorized snapshot after revocation")
    }
}
