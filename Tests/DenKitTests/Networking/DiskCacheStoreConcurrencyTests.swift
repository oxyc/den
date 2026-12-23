import Dispatch
import Foundation
import Testing
@testable import DenKit

extension DiskCacheStore {
    /// Occupies the store's actor until `released` is signalled, so a test can show what does and doesn't wait on it.
    /// There is no deadline: how long a read that bypasses the actor takes under load is irrelevant. A read that
    /// waits on the actor deadlocks until the test's time limit cancels it and signals `released`.
    func occupy(entered: DispatchSemaphore, until released: DispatchSemaphore) {
        entered.signal()
        released.wait()
    }
}

@Suite("DiskCacheStore — concurrent reads")
struct DiskCacheStoreConcurrencyTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("den-cache-\(UUID().uuidString)")
    }

    /// Waits on a semaphore from a GCD thread, never a cooperative one.
    private func wait(for semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }

    @Test("reads are answered while the store's actor is busy", .timeLimit(.minutes(1)))
    func test_readsDoNotWaitOnTheActor() async {
        let store = DiskCacheStore(directory: tempDir(), time: TestTimeSource())
        await store.store(Data("hello".utf8), for: "k", ttl: 100)

        let entered = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let holder = Task { await store.occupy(entered: entered, until: released) }
        await wait(for: entered)

        // The actor is held until `released` is signalled, so these complete only if they bypass it. Serialised on
        // the actor they deadlock until the time limit cancels the test, which releases the holder so the run
        // fails here rather than hanging.
        let (value, entry) = await withTaskCancellationHandler {
            let value = await store.value(for: "k")
            let entry = await store.entry(for: "k")
            return (value, entry)
        } onCancel: {
            released.signal()
        }
        #expect(!Task.isCancelled, "the reads waited for the busy actor")
        released.signal()
        await holder.value

        #expect(value == Data("hello".utf8))
        #expect(entry?.isFresh == true)
    }

    @Test("a read during a write sees the whole old entry or the whole new one", .timeLimit(.minutes(1)))
    func test_readDuringWrite() async {
        let store = DiskCacheStore(directory: tempDir(), time: TestTimeSource())
        let first = Data(repeating: 0xA1, count: 512 * 1024)
        let second = Data(repeating: 0xB2, count: 256 * 1024)
        await store.store(first, for: "k", ttl: 100)

        let reads = await withTaskGroup(of: [Data?].self) { group in
            for writer in 0..<20 {
                group.addTask {
                    await store.store(writer.isMultiple(of: 2) ? second : first, for: "k", ttl: 100)
                    return []
                }
            }
            for _ in 0..<40 {
                group.addTask { [await store.value(for: "k"), await store.entry(for: "k")?.data] }
            }
            var all: [Data?] = []
            for await batch in group { all += batch }
            return all
        }

        #expect(reads.count == 80)
        #expect(reads.allSatisfy { $0 == first || $0 == second }, "a read saw a missing or torn entry")
    }

    @Test("an expired entry is deleted by the read that finds it")
    func test_expiredReadDeletes() async throws {
        let clock = TestTimeSource()
        let dir = tempDir()
        let store = DiskCacheStore(directory: dir, time: clock)
        await store.store(Data("old".utf8), for: "k", ttl: 10)
        clock.advance(by: 11)

        #expect(await store.value(for: "k") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test("the expiry delete keeps an entry a write replaced after the read found it expired")
    func test_expiryDeleteKeepsANewerWrite() async {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: tempDir(), time: clock)
        await store.store(Data("old".utf8), for: "k", ttl: 10)
        clock.advance(by: 11)
        // A read has found "old" expired; before its delete reaches the actor, a fresh answer is stored.
        await store.store(Data("new".utf8), for: "k", ttl: 10)
        await store.removeIfExpired("k")

        #expect(await store.value(for: "k") == Data("new".utf8))
    }

    @Test("two store instances keep their shared hot answer coherent with the final atomic file")
    func test_sameDirectoryStoresKeepHotEntryCoherent() async throws {
        let directory = tempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = DiskCacheStore(directory: directory, time: TestTimeSource())
        let second = DiskCacheStore(directory: directory, time: TestTimeSource())
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    let value = Data("value-\(index)".utf8)
                    if index.isMultiple(of: 2) {
                        await first.store(value, for: "shared", ttl: 100)
                    } else {
                        await second.store(value, for: "shared", ttl: 100)
                    }
                }
            }
        }
        let hot = try #require(await first.value(for: "shared"))
        await first.evictHotEntry("shared")
        let disk = try #require(await second.value(for: "shared"))
        #expect(hot == disk)
    }
}
