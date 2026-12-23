import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `orderedConcurrentMap` exists because six call sites hand-rolled the same tag-by-index dance, and
/// dropping the re-sort scrambles rows silently — a merged stream list ranked by whichever addon replied
/// first, a season's episodes out of order. It had no tests at all, which for a concurrency primitive
/// means its one guarantee was never checked.
@Suite("orderedConcurrentMap")
struct ConcurrentMapTests {
    @Test("results come back in INPUT order, not completion order")
    func test_ordering() async {
        // Reverse the delays: the last item finishes first, so anything that appends as results land
        // returns the list backwards. This is the whole reason the helper exists.
        let input = Array(1...12)
        let out = await orderedConcurrentMap(input) { n -> Int? in
            try? await Task.sleep(for: .milliseconds((13 - n) * 2))
            return n * 10
        }
        #expect(out == input.map { $0 * 10 })
    }

    @Test("nil drops the item without disturbing the order of the rest")
    func test_nilDropsAndKeepsOrder() async {
        let out = await orderedConcurrentMap(Array(1...10)) { n -> Int? in n.isMultiple(of: 3) ? nil : n }
        #expect(out == [1, 2, 4, 5, 7, 8, 10])
    }

    @Test("all-nil and empty input both yield an empty result, not a crash")
    func test_degenerateInputs() async {
        let allNil = await orderedConcurrentMap([1, 2, 3]) { _ -> Int? in nil }
        #expect(allNil.isEmpty)
        let empty = await orderedConcurrentMap([Int]()) { $0 }
        #expect(empty.isEmpty)
        // A single item is the boundary where an off-by-one in the index buffer would hide.
        let one = await orderedConcurrentMap([42]) { $0 }
        #expect(one == [42])
    }

    /// How many transforms are running at once, and the most there ever were.
    private final class InFlight: Sendable {
        let state = Mutex((now: 0, peak: 0))
    }

    @Test("the work really is concurrent, not a serial loop wearing a task group")
    func test_runsConcurrently() async {
        // Counts transforms in flight rather than timing them: a serial loop peaks at one however loaded the
        // machine is, where a wall-clock bound failed whenever the UI tests ran alongside.
        let inFlight = InFlight()
        let out = await orderedConcurrentMap(Array(1...20)) { n -> Int? in
            inFlight.state.withLock { counts in
                counts.now += 1
                counts.peak = max(counts.peak, counts.now)
            }
            try? await Task.sleep(for: .milliseconds(50))
            inFlight.state.withLock { $0.now -= 1 }
            return n
        }
        #expect(out.count == 20)
        #expect(inFlight.state.withLock { $0.peak } > 1, "one at a time — that looks serial")
    }

    @Test("maxConcurrent bounds the transforms in flight and still runs them all, in order")
    func test_boundedConcurrency() async {
        let inFlight = InFlight()
        let out = await orderedConcurrentMap(Array(1...20), maxConcurrent: 3) { n -> Int? in
            inFlight.state.withLock { counts in
                counts.now += 1
                counts.peak = max(counts.peak, counts.now)
            }
            try? await Task.sleep(for: .milliseconds(10))
            inFlight.state.withLock { $0.now -= 1 }
            return n
        }
        #expect(out == Array(1...20))
        #expect(inFlight.state.withLock { $0.peak } <= 3)
    }

    @Test("a transform that throws inside is contained by the caller's own optionality")
    func test_failuresBecomeDrops() async {
        struct Boom: Error {}
        let out = await orderedConcurrentMap(Array(1...6)) { n -> String? in
            // The signature has no `throws`, so callers convert a failure to nil — assert that shape
            // works, since it is how every real call site handles an addon that errors.
            do {
                if n.isMultiple(of: 2) { throw Boom() }
                return "ok\(n)"
            } catch {
                return nil
            }
        }
        #expect(out == ["ok1", "ok3", "ok5"])
    }

    @Test("order holds under a large fan-out where the buffer index is the only thing keeping it")
    func test_largeFanOutKeepsOrder() async {
        let input = Array(0..<500)
        let out = await orderedConcurrentMap(input) { n -> Int? in
            // Vary the scheduling so completion order is genuinely shuffled.
            if n.isMultiple(of: 7) { await Task.yield() }
            return n
        }
        #expect(out == input)
    }
}
