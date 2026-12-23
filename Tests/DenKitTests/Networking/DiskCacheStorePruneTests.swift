import Foundation
import Testing
@testable import DenKit

@Suite("DiskCacheStore — prune bounds the directory")
struct DiskCacheStorePruneTests {
    @Test("prune caps the cache to maxFiles")
    func test_prune() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prune-\(UUID().uuidString)")
        let cache = DiskCacheStore(directory: dir)
        for i in 0..<10 { await cache.store(Data("\(i)".utf8), for: "k\(i)", ttl: 3600) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 10)
        cache.prune(maxFiles: 4)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 4)
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("prune caps the cache to a byte budget too (the hard ceiling), evicting oldest first")
    func test_pruneBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prune-b-\(UUID().uuidString)")
        let cache = DiskCacheStore(directory: dir)
        let payload = Data(repeating: 0x41, count: 1000)   // ~1 KB each on disk (+ small header)
        for i in 0..<10 { await cache.store(payload, for: "k\(i)", ttl: 3600) }
        // Keep the file cap high so the BYTE budget is what bites.
        cache.prune(maxFiles: 10_000, maxBytes: 4_000)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        let total = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        #expect(files.count < 10)     // evicted some
        #expect(total <= 4_000)       // under the byte ceiling
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("prune treats a revalidation sidecar and its body as one cache entry")
    func test_pruneMetadataPairs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prune-m-\(UUID().uuidString)")
        let cache = DiskCacheStore(directory: dir)
        for i in 0..<3 {
            let key = "k\(i)"
            await cache.store(Data(key.utf8), for: key, ttl: 3600, etag: "\"\(i)\"")
            let cached = try #require(await cache.entry(for: key))
            await cache.refreshMetadata(of: cached, for: key, ttl: 7200,
                                        etag: cached.etag, lastModified: nil, status: 200,
                                        headers: ["ETag": cached.etag ?? ""], stale: .none)
        }

        cache.prune(maxFiles: 2, maxBytes: .max)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        for metadata in files where metadata.pathExtension == "metadata" {
            #expect(FileManager.default.fileExists(atPath: metadata.deletingPathExtension().path),
                    "prune must never retain metadata after evicting its body")
        }
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("prune treats a recently refreshed sidecar as recent use of its body")
    func test_pruneUsesMetadataAge() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prune-age-\(UUID().uuidString)")
        let cache = DiskCacheStore(directory: dir)
        for key in ["old-body-fresh-metadata", "newer-body"] {
            await cache.store(Data(key.utf8), for: key, ttl: 3600, etag: "\"same\"")
            let cached = try #require(await cache.entry(for: key))
            await cache.refreshMetadata(of: cached, for: key, ttl: 7200,
                                        etag: cached.etag, lastModified: nil, status: 200,
                                        headers: ["ETag": cached.etag ?? ""], stale: .none)
        }
        let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let metadata = try #require(urls.first { $0.pathExtension == "metadata" })
        let protectedBody = metadata.deletingPathExtension()
        let otherBody = try #require(urls.first { $0.pathExtension != "metadata" && $0 != protectedBody })
        let otherMetadata = otherBody.appendingPathExtension("metadata")
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: origin], ofItemAtPath: protectedBody.path)
        try FileManager.default.setAttributes(
            [.modificationDate: origin.addingTimeInterval(30)], ofItemAtPath: metadata.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: origin.addingTimeInterval(20)], ofItemAtPath: otherBody.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: origin.addingTimeInterval(20)], ofItemAtPath: otherMetadata.path
        )

        cache.prune(maxFiles: 2, maxBytes: .max)
        #expect(FileManager.default.fileExists(atPath: protectedBody.path))
        #expect(FileManager.default.fileExists(atPath: metadata.path))
        #expect(!FileManager.default.fileExists(atPath: otherBody.path))
        try? FileManager.default.removeItem(at: dir)
    }
}
