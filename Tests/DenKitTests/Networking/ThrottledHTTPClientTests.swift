import Foundation
import Testing
@testable import DenKit

@Suite("ThrottledHTTPClient")
struct ThrottledHTTPClientTests {
    private actor Tracker {
        private(set) var maxConcurrent = 0
        private var current = 0
        func enter() { current += 1; maxConcurrent = max(maxConcurrent, current) }
        func leave() { current -= 1 }
    }

    private struct SlowHTTP: HTTPClient {
        let tracker: Tracker
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            await tracker.enter()
            try? await Task.sleep(for: .milliseconds(40))   // overlap window
            await tracker.leave()
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test("caps concurrent requests at the limit, but still runs in parallel up to it")
    func test_throttle_capsConcurrency() async {
        let tracker = Tracker()
        let throttled = ThrottledHTTPClient(wrapping: SlowHTTP(tracker: tracker), maxConcurrent: 3)
        let url = URL(string: "https://example.test/x")!
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try? await throttled.data(for: URLRequest(url: url)) } }
        }
        let maxC = await tracker.maxConcurrent
        #expect(maxC <= 3, "never more than the cap in flight; peak was \(maxC)")
        #expect(maxC > 1, "but it does run in parallel up to the cap; peak was \(maxC)")
    }

    @Test("a saturated host doesn't consume another host's slots (per-host gate)")
    func test_throttle_perHostIsolation() async {
        let tracker = Tracker()
        // cap 1 PER HOST: a global cap-1 gate would serialize A and B (peak concurrency 1); per-host, each
        // has its own slot, so A and B overlap (peak 2).
        let throttled = ThrottledHTTPClient(wrapping: SlowHTTP(tracker: tracker), maxConcurrent: 1)
        let a = URL(string: "https://a.test/x")!, b = URL(string: "https://b.test/x")!
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await throttled.data(for: URLRequest(url: a)) }
            group.addTask { _ = try? await throttled.data(for: URLRequest(url: b)) }
        }
        #expect(await tracker.maxConcurrent == 2, "A and B run in parallel — a slow host can't block another")
    }

    /// The throttle key must include the PORT. Every self-hosted addon shares one LAN box and differs only
    /// by port (scout :8080, atlas :8081, subtitles :8093), so keying on host alone collapsed all of them
    /// into a single gate — a slow atlas catalog fetch holding slots the Play path needed, which is exactly
    /// the contamination this class exists to prevent.
    @Test("services on one box are isolated by port, not merged by host")
    func test_throttle_portIsolation() async {
        let tracker = Tracker()
        let throttled = ThrottledHTTPClient(wrapping: SlowHTTP(tracker: tracker), maxConcurrent: 1)
        let scout = URL(string: "http://192.168.1.10:8080/stream/x.json")!
        let atlas = URL(string: "http://192.168.1.10:8081/catalog/x.json")!
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await throttled.data(for: URLRequest(url: scout)) }
            group.addTask { _ = try? await throttled.data(for: URLRequest(url: atlas)) }
        }
        #expect(await tracker.maxConcurrent == 2,
                "two ports on one host share a gate — atlas can starve the Play path")
    }

    private struct InstantHTTP: HTTPClient {
        let answered: Counter
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            await answered.add(request.url?.host ?? "")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private actor Counter {
        private var byHost: [String: Int] = [:]
        func add(_ host: String) { byHost[host, default: 0] += 1 }
        func count(_ host: String) -> Int { byHost[host, default: 0] }
    }

    /// Den's own services answer from their caches, so spacing them only queued a screen's requests behind each
    /// other; a third-party API is still spaced. The spacing is an hour, so the test reads no clock: spaced, the
    /// unpaced burst could never finish, and the paced host's second request cannot have started when it does.
    @Test("an unpaced host is capped but not spaced; any other host is still spaced", .timeLimit(.minutes(1)))
    func test_unpacedHostSkipsTheSpacing() async {
        let answered = Counter()
        let throttled = ThrottledHTTPClient(wrapping: InstantHTTP(answered: answered), maxConcurrent: 6,
                                            minInterval: .seconds(3600), unpaced: { $0.host == "edge.test" })
        let paced = URL(string: "https://api.example.test/x")!
        let held = Task {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 { group.addTask { _ = try? await throttled.data(for: URLRequest(url: paced)) } }
            }
        }

        let edge = URL(string: "https://edge.test/x")!
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 { group.addTask { _ = try? await throttled.data(for: URLRequest(url: edge)) } }
        }
        #expect(await answered.count("edge.test") == 10, "every request to the unpaced host was answered")
        #expect(await answered.count("api.example.test") <= 1, "the paced host's second request waits its interval")

        held.cancel()
        await held.value
    }

    @Test("the key keeps host and port distinct")
    func test_hostKey() {
        #expect(ThrottledHTTPClient.hostKey(URL(string: "http://10.0.0.1:8080/a")!) == "10.0.0.1:8080")
        #expect(ThrottledHTTPClient.hostKey(URL(string: "http://10.0.0.1:8093/a")!) == "10.0.0.1:8093")
        #expect(ThrottledHTTPClient.hostKey(URL(string: "https://api.example.test/a")!) == "api.example.test")
        #expect(ThrottledHTTPClient.hostKey(nil) == "")
    }

    /// A cancelled request must leave the queue. It could not: the wait was a non-throwing continuation
    /// with no cancellation handler, so an abandoned request stayed parked until a slot was handed to it —
    /// up to the full 45s `.aggressive` timeout behind a host that accepts and never answers.
    /// The slot is never released, so a waiter that stayed parked would never return: the time limit, not a
    /// clock, is what fails it.
    @Test("a cancelled request stops waiting for a slot instead of parking until one frees", .timeLimit(.minutes(1)))
    func test_cancelledRequestLeavesTheQueue() async {
        let gate = AsyncSemaphore(value: 1)
        try? await gate.acquire()   // the only slot is taken and never released

        let queued = Task { try await gate.acquire() }
        while await gate.waiting == 0 { await Task.yield() }   // parked, not turned away at the door
        queued.cancel()

        if case .success = await queued.result { Issue.record("a cancelled acquire must not report it took a slot") }
    }
}
