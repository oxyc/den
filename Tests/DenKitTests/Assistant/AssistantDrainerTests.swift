import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit
// swiftlint:disable file_length

/// The TV's drain of the assistant queue (den-spec wire/assistant-v1.md §6, §9), against den-core's own answers: the
/// requests are the spec's vectors (`Fixtures/assistant-open.json`, copied from `vectors/assistant-v1.json`), sealed
/// by den-core's reference implementation, so each one really opens, or really fails the rule it is named for.
@MainActor
@Suite("Assistant queue: draining")
// swiftlint:disable:next type_body_length
struct AssistantDrainerTests {
    struct Case: Decodable {
        let library: String
        let device: String
        let sealed: String
        let now: Int64
        let assistant: SettingsRow?
        let grants: SettingsRow?
        let applied: SettingsRow?
        let play: SettingsRow?
        let queue: String?
        let awakeSince: Int64?
        let localRevoked: [String]?
        let localApplied: [String: ConfigValue]?
    }

    private struct Cases: Decodable { let cases: [String: Case] }

    private let cases: [String: Case]

    init() throws {
        cases = try Fixtures.decode(Cases.self, from: "assistant-open.json").cases
            .merging(Fixtures.decode(Cases.self, from: "assistant-tv.json").cases) { first, _ in first }
    }

    private func vector(_ name: String) throws -> Case { try #require(cases[name], "no vector named \(name)") }

    /// The rows a vector was made against, standing in for the library log.
    final class Rows: AssistantRows, @unchecked Sendable {
        struct State {
            var set: AssistantRowSet
            var recorded: [(setting: String, value: ConfigValue)] = []
            var removed: [String] = []
            var flushes = 0
            var reachesHead = true
            var events: [String] = []
            var recordWasCancelled = false
            var recordSucceeds = true
            var activity = AssistantActivity(writes: true, reads: true, plays: true, readRecords: true)
        }
        let state: Mutex<State>

        init(_ set: AssistantRowSet) { state = Mutex(State(set: set)) }

        func assistantActivity(now: Date) async -> AssistantActivity { state.withLock { $0.activity } }
        func pullToHead() async -> Bool { state.withLock { $0.reachesHead } }
        func assistantRows(now: Date) async -> AssistantRowSet { state.withLock { $0.set } }
        func recordApplied(setting: String, value: ConfigValue, now: Date) async -> Bool {
            state.withLock { state in
                guard state.recordSucceeds else { return false }
                state.recordWasCancelled = Task.isCancelled
                state.recorded.append((setting, value))
                state.set.localApplied[setting] = value
                state.events.append("record")
                return true
            }
        }
        func removeApplied(_ ids: [String], now: Date) async -> Bool {
            state.withLock { $0.removed += ids }
            return true
        }
        func flush() async { state.withLock { $0.flushes += 1; $0.events.append("flush") } }
    }

    /// The tap path, recording what it was asked to do and as of when.
    final class Effects: AssistantEffects {
        var performed: [(action: AssistantAction, at: Date)] = []
        /// The reporter each request was handed (nil for one with no results to send).
        var reporters: [PlayResultReporter?] = []
        var succeeds = true
        /// A reason the TV refuses for itself, handed back as the performed answer.
        var refusal: String?
        var pauseAfterPerform = false
        private var performedContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var didPerform = false
        let log: Rows?

        init(log: Rows? = nil) { self.log = log }

        func perform(_ action: AssistantAction, at: Date, results: PlayResultReporter?) async -> AssistantPerformed? {
            reporters.append(results)
            return await perform(action, at: at)
        }

        func perform(_ action: AssistantAction, at: Date) async -> AssistantPerformed? {
            guard succeeds else { return nil }
            performed.append((action, at))
            log?.state.withLock { $0.events.append("perform") }
            if pauseAfterPerform {
                didPerform = true
                performedContinuation?.resume()
                performedContinuation = nil
                await withCheckedContinuation { releaseContinuation = $0 }
            }
            return AssistantPerformed(title: "Fight Club", refusal: refusal)
        }

        func waitUntilPerformed() async {
            guard !didPerform else { return }
            await withCheckedContinuation { performedContinuation = $0 }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    /// den-edge's assistant queue.
    final class Edge: HTTPClient, @unchecked Sendable {
        struct State {
            var messages: [AssistantMessage] = []
            var drainStatus = 200
            var drains = 0
            var acks: [Int] = []
            var members: [String] = []
            var urls: [String] = []
            var drainBodies: [Data] = []
        }
        let state = Mutex(State())

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let path = request.url?.path ?? ""
            var body = Data("{}".utf8)
            let status: Int = state.withLock { state in
                state.members.append(request.value(forHTTPHeaderField: "x-den-library-member") ?? "")
                state.urls.append(request.url?.absoluteString ?? "")
                if path == "/assistant/drain" {
                    state.drains += 1
                    state.drainBodies.append(request.httpBody ?? Data())
                    if state.drainStatus == 200 {
                        let wire = state.messages.map { ["seq": $0.seq, "sealed": $0.sealed] as [String: Any] }
                        body = (try? JSONSerialization.data(withJSONObject: ["messages": wire])) ?? body
                    }
                    return state.drainStatus
                }
                if path == "/assistant/ack",
                   let upTo = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Int])?["upTo"] {
                    state.acks.append(upTo)
                    state.messages.removeAll { $0.seq <= upTo }
                }
                return 200
            }
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// The device's clock, which a test moves.
    final class Clock: Sendable {
        private let date: Mutex<Date>

        init(_ date: Date) { self.date = Mutex(date) }

        var now: Date { date.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private struct Rig {
        let drainer: AssistantDrainer
        let edge: Edge
        let rows: Rows
        let effects: Effects
        let clock: Clock
    }

    /// A drainer over the rows of the vector `rowsOf`, with `queued` as the messages waiting (their `seq` in order).
    private func rig(rowsOf name: String, queued: [String], lane: AssistantLane? = nil,
                     results: PlayResults? = nil) throws -> Rig {
        let base = try vector(name)
        let edge = Edge()
        edge.state.withLock { state in
            state.messages = queued.enumerated().map { AssistantMessage(seq: $0.offset + 1, sealed: cases[$0.element]!.sealed) }
        }
        var set = AssistantRowSet(assistant: base.assistant, grants: base.grants, applied: base.applied, play: base.play)
        set.localRevoked = Set(base.localRevoked ?? [])
        set.localApplied = base.localApplied ?? [:]
        let rows = Rows(set)
        let effects = Effects(log: rows)
        let clock = Clock(Date(timeIntervalSince1970: Double(base.now) / 1000))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let client = AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let awake = Date(timeIntervalSince1970: Double(base.awakeSince ?? 0) / 1000)
        let drainer = AssistantDrainer(client: client, rows: rows, effects: effects, libraryID: base.library,
                                       device: base.device, queue: AssistantQueue(rawValue: base.queue ?? "") ?? .library,
                                       lane: { lane }, awakeSince: { awake }, results: results, now: { clock.now })
        return Rig(drainer: drainer, edge: edge, rows: rows, effects: effects, clock: clock)
    }

    private let film = WireTitle(type: .movie, id: 550)

    @Test("an accepted request is performed as of its own time, recorded, flushed, then acknowledged")
    func test_accept() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist", queued: ["a film added to the watchlist"])
        #expect(await rig.drainer.drain(wait: 25))
        let performed = try #require(rig.effects.performed.first)
        #expect(performed.action == .watchlistAdd(film))
        #expect(TitleRow.milliseconds(performed.at) == 1_789_999_940_000, "stamped at the request's `at`, to the millisecond")
        let recorded = try #require(rig.rows.state.withLock { $0.recorded.first })
        #expect(recorded.setting == "f2c2659d0191930647c09eff451941d3")
        // The record is made before the acknowledgement, and the push that carries both is flushed first.
        #expect(rig.rows.state.withLock { $0.events } == ["perform", "record", "flush"])
        #expect(rig.edge.state.withLock { $0.acks } == [1])
        let members = rig.edge.state.withLock { $0.members }
        #expect(members.allSatisfy { $0.hasSuffix(":" + Self.member) }, "the member proof travels with every call")
    }

    @Test("a split household: the household's connections open the request, Owner's log records and flushes it")
    func test_splitHousehold() async throws {
        let base = try vector("an id already applied")
        let household = Rows(AssistantRowSet(assistant: base.assistant, grants: base.grants, play: base.play,
                                             localRevoked: ["revoked-on-the-household"]))
        let owner = Rows(AssistantRowSet(applied: base.applied, localApplied: base.localApplied ?? [:]))
        owner.state.withLock { $0.activity = AssistantActivity() }   // Owner's log holds no grant
        let edge = Edge()
        edge.state.withLock { $0.messages = [AssistantMessage(seq: 1, sealed: base.sealed)] }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let client = AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let split = SplitHouseholdAssistantRows(household: household, owner: owner)
        let clock = Clock(Date(timeIntervalSince1970: Double(base.now) / 1000))
        let drainer = AssistantDrainer(client: client, rows: split, effects: Effects(), libraryID: base.library,
                                       device: base.device, now: { clock.now })

        // What Owner's log applied is what refuses the replay; the household's grants are what let it open.
        #expect(await drainer.drain() == false, "a replay is no news")
        #expect(edge.state.withLock { $0.acks } == [1])
        let rows = await split.assistantRows(now: clock.now)
        #expect(rows.grants == base.grants && rows.applied == base.applied)
        #expect(rows.localRevoked.contains("revoked-on-the-household"))

        let fresh = try vector("a film added to the watchlist")
        owner.state.withLock { $0.set = AssistantRowSet() }
        household.state.withLock { $0.set = AssistantRowSet(assistant: fresh.assistant, grants: fresh.grants) }
        edge.state.withLock { $0.messages = [AssistantMessage(seq: 2, sealed: fresh.sealed)] }
        let applying = AssistantDrainer(client: client, rows: split, effects: Effects(), libraryID: fresh.library,
                                        device: fresh.device, now: { Date(timeIntervalSince1970: Double(fresh.now) / 1000) })
        #expect(await applying.drain())
        #expect(owner.state.withLock { $0.recorded.map(\.setting) } == ["f2c2659d0191930647c09eff451941d3"])
        #expect(owner.state.withLock { $0.flushes } == 1, "Owner's push carries the effect and its applied entry")
        #expect(household.state.withLock { $0.recorded.isEmpty && $0.flushes == 0 })
    }

    @Test("cancellation after performing still records the receipt and the request cannot replay")
    func test_cancelAfterPerformRecordsReceipt() async throws {
        let name = "a film added to the watchlist"
        let rig = try rig(rowsOf: name, queued: [name])
        rig.effects.pauseAfterPerform = true
        let drain = Task { await rig.drainer.drain() }
        await rig.effects.waitUntilPerformed()

        drain.cancel()
        rig.effects.release()
        #expect(await drain.value)
        #expect(rig.effects.performed.count == 1)
        #expect(rig.rows.state.withLock { $0.recorded.count } == 1)
        #expect(!rig.rows.state.withLock { $0.recordWasCancelled }, "receipt finalization runs outside cancellation")
        #expect(rig.edge.state.withLock { $0.acks } == [1])

        let sealed = try #require(cases[name]?.sealed)
        rig.edge.state.withLock { $0.messages = [AssistantMessage(seq: 2, sealed: sealed)] }
        #expect(await rig.drainer.drain() == false, "the delivered request is now a replay, not news")
        #expect(rig.effects.performed.count == 1, "the external action is not repeated")
        #expect(rig.edge.state.withLock { $0.acks } == [1, 2])
    }

    private static let member = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32))).member

    @Test("a rejected request is acknowledged and nothing is performed or recorded")
    func test_reject() async throws {
        let rig = try rig(rowsOf: "a revoked grant, even for a request made before the revocation",
                          queued: ["a revoked grant, even for a request made before the revocation"])
        #expect(await rig.drainer.drain())
        #expect(rig.effects.performed.isEmpty)
        #expect(rig.rows.state.withLock { $0.recorded.isEmpty })
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("an expired grant is rejected and acknowledged")
    func test_expired() async throws {
        let rig = try rig(rowsOf: "a grant at its expiresAt", queued: ["a grant at its expiresAt"])
        #expect(await rig.drainer.drain())
        #expect(rig.effects.performed.isEmpty)
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("a request already applied is a replay: acknowledged, performed again by nobody, and no news")
    func test_replay() async throws {
        let rig = try rig(rowsOf: "an id already applied", queued: ["an id already applied"])
        #expect(await rig.drainer.drain() == false, "a replay is not news, so the poll keeps its cadence")
        #expect(rig.effects.performed.isEmpty)
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("a request this device applied is refused although an older row no longer holds it")
    func test_localAppliedBeatsRolledBackRow() async throws {
        let rig = try rig(rowsOf: "an id the device has applied, missing from an older row",
                          queued: ["an id the device has applied, missing from an older row"])
        _ = await rig.drainer.drain()
        #expect(rig.effects.performed.isEmpty)
    }

    @Test("a grant this device has seen revoked stays revoked although the row it is served is older")
    func test_localRevokedBeatsRolledBackRow() async throws {
        let name = "a grant the device has seen revoked, though the row it was served is older"
        let rig = try rig(rowsOf: name, queued: [name])
        #expect(await rig.drainer.drain())
        #expect(rig.effects.performed.isEmpty)
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("from_future is never acknowledged, and what follows it is handled but acknowledged only as a replay later")
    func test_fromFutureIsNotAcknowledged() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist",
                          queued: ["more than 5 minutes ahead", "a film added to the watchlist"])
        #expect(await rig.drainer.drain())
        #expect(rig.effects.performed.map(\.action) == [.watchlistAdd(film)], "the later request still applies")
        #expect(rig.edge.state.withLock { $0.acks }.isEmpty, "nothing is acknowledged past the lowest from_future (seq 1)")
        #expect(rig.edge.state.withLock { $0.messages.count } == 2, "both stay queued")
        // Delivered again: the applied one is now a replay, the future one is still held, and neither is news.
        #expect(await rig.drainer.drain() == false)
        #expect(rig.effects.performed.count == 1)
        // The clocks agree: it applies, and the queue empties.
        rig.clock.advance(600)
        #expect(await rig.drainer.drain())
        #expect(rig.edge.state.withLock { $0.acks } == [2])
    }

    @Test("requests are handled by their own time, then seq, not in the order they arrived")
    func test_ordersByAt() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist",
                          queued: ["a film added to the watchlist", "exactly 7 days old"])
        #expect(await rig.drainer.drain())
        let ats = rig.effects.performed.map { TitleRow.milliseconds($0.at) }
        #expect(ats == [1_789_395_200_000, 1_789_999_940_000])
        #expect(rig.edge.state.withLock { $0.acks } == [2])
    }

    @Test("a request that can't be performed yet stays queued; the ones after it are still handled")
    func test_unperformableStaysQueued() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist",
                          queued: ["a film added to the watchlist", "a film rated love"])
        rig.effects.succeeds = false
        #expect(await rig.drainer.drain() == false)
        #expect(rig.rows.state.withLock { $0.recorded.isEmpty })
        #expect(rig.edge.state.withLock { $0.acks }.isEmpty)
        rig.effects.succeeds = true
        #expect(await rig.drainer.drain())
        #expect(rig.edge.state.withLock { $0.acks } == [2])
    }

    @Test("an applied-receipt storage refusal leaves the performed request queued for idempotent recovery")
    func test_receiptRefusalStaysQueued() async throws {
        let name = "a film added to the watchlist"
        let rig = try rig(rowsOf: name, queued: [name])
        rig.rows.state.withLock { $0.recordSucceeds = false }
        #expect(await rig.drainer.drain() == false)
        #expect(rig.effects.performed.count == 1)
        #expect(rig.rows.state.withLock { $0.recorded.isEmpty })
        #expect(rig.edge.state.withLock { $0.acks.isEmpty })

        rig.rows.state.withLock { $0.recordSucceeds = true }
        #expect(await rig.drainer.drain())
        #expect(rig.effects.performed.count == 2, "the effect adapter reasserts the same desired state")
        #expect(rig.rows.state.withLock { $0.recorded.count } == 1)
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("a log not read to its head is not drained against")
    func test_needsTheHead() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist", queued: ["a film added to the watchlist"])
        rig.rows.state.withLock { $0.reachesHead = false }
        #expect(await rig.drainer.drain() == false)
        #expect(rig.effects.performed.isEmpty)
        #expect(rig.edge.state.withLock { $0.acks }.isEmpty)
    }

    @Test("a den-edge with no queue idles: no more requests for an hour, then it asks again")
    func test_endpointAbsentIdles() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist", queued: [])
        rig.edge.state.withLock { $0.drainStatus = 404 }
        #expect(await rig.drainer.drain() == false)
        #expect(await rig.drainer.drain() == false)
        #expect(rig.edge.state.withLock { $0.drains } == 1, "the second look made no request")
        rig.clock.advance(AssistantDrainer.unsupportedPause + 1)
        rig.edge.state.withLock { $0.drainStatus = 200 }
        _ = await rig.drainer.drain()
        #expect(rig.edge.state.withLock { $0.drains } == 2)
    }

    @Test("applied entries are pruned once a day, from the row and the device's record")
    func test_prunes() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist", queued: [])
        // Fifteen days on, every entry in the vector's row is past the 14-day line.
        rig.clock.advance(15 * 86_400)
        _ = await rig.drainer.drain()
        let removed = rig.rows.state.withLock { $0.removed }
        #expect(!removed.isEmpty)
        let again = rig.rows.state.withLock { $0.removed.count }
        _ = await rig.drainer.drain()
        #expect(rig.rows.state.withLock { $0.removed.count } == again, "not again within the day")
    }

    @Test("with no live write grant the drain asks nothing of den-edge, however long it runs")
    func test_noGrantNoRequests() async throws {
        let rig = try rig(rowsOf: "a film added to the watchlist", queued: ["a film added to the watchlist"])
        rig.rows.state.withLock { $0.activity = AssistantActivity() }
        for _ in 0..<120 {   // an hour of 30 s polls
            #expect(await rig.drainer.drain(wait: 25) == false)
            rig.clock.advance(30)
        }
        #expect(rig.edge.state.withLock { $0.drains } == 0, "no request at all")
        #expect(rig.effects.performed.isEmpty)
        // A grant appears in the rows (another device's consent, read by a sync): the next look drains.
        rig.rows.state.withLock { $0.activity = AssistantActivity(writes: true) }
        #expect(await rig.drainer.drain(wait: 25))
        #expect(rig.edge.state.withLock { $0.drains } == 1)
    }

    /// `poll` paces the held loop: a failure must never read as a quiet held drain, or a slow one re-arms at once.
    @Test("the held poll is told a request, a held empty drain, a failure, a log behind its head and nothing asked apart")
    func test_pollOutcomes() async throws {
        let name = "a film added to the watchlist"
        let arrived = try rig(rowsOf: name, queued: [name])
        #expect(await arrived.drainer.poll(wait: 25) == .changed)
        #expect(await arrived.drainer.poll(wait: 25) == .quiet, "acknowledged: the held drain answered empty")
        #expect(await arrived.drainer.poll() == .unheld, "a drain that asked for no hold")

        let failing = try rig(rowsOf: name, queued: [name])
        failing.edge.state.withLock { $0.drainStatus = 503 }
        #expect(await failing.drainer.poll(wait: 25) == .failed)
        #expect(failing.effects.performed.isEmpty)
        failing.edge.state.withLock { $0.drainStatus = 200 }
        #expect(await failing.drainer.poll(wait: 25) == .changed, "the request waited for the next drain")

        let behind = try rig(rowsOf: name, queued: [name])
        behind.rows.state.withLock { $0.reachesHead = false }
        #expect(await behind.drainer.poll(wait: 25) == .failed, "the request waits, and the poll backs off")
        #expect(behind.edge.state.withLock { $0.acks }.isEmpty)

        let replay = try rig(rowsOf: "a play id already applied", queued: ["a play id already applied"])
        #expect(await replay.drainer.poll(wait: 25) == .unheld, "answered with a replay: not held, not news")

        let none = try rig(rowsOf: name, queued: [name])
        none.rows.state.withLock { $0.activity = AssistantActivity() }
        #expect(await none.drainer.poll(wait: 25) == .unheld)
        none.edge.state.withLock { $0.drainStatus = 404 }
        none.rows.state.withLock { $0.activity = AssistantActivity(writes: true) }
        #expect(await none.drainer.poll(wait: 25) == .unheld, "no queue at this den-edge")
        #expect(await none.drainer.poll(wait: 25) == .unheld, "paused")
    }

    // MARK: The TV's queue (den-spec assistant-v1 §16)

    private let series = WireTitle(type: .tv, id: 1399)

    @Test("an accepted play goes to the play path and is acknowledged on the TV's own queue")
    func test_tvPlayAccepted() async throws {
        let cases: [(String, AssistantAction)] = [
            ("a film played on the TV", .play(film, season: nil, episode: nil)),
            ("a series played where it stands on the TV", .play(series, season: nil, episode: nil)),
            ("an episode played on the TV", .play(series, season: 1, episode: 2)),
            ("a trailer played on the TV", .playTrailer(film)),
        ]
        for (name, expected) in cases {
            let rig = try rig(rowsOf: name, queued: [name])
            #expect(await rig.drainer.drain(wait: 25), Comment(rawValue: name))
            #expect(rig.effects.performed.map(\.action) == [expected], Comment(rawValue: name))
            #expect(rig.rows.state.withLock { $0.recorded.count } == 1, "only the applied entry is written: \(name)")
            #expect(rig.edge.state.withLock { $0.acks } == [1], Comment(rawValue: name))
            let urls = rig.edge.state.withLock { $0.urls }
            #expect(urls.first == "https://edge.example/assistant/drain?queue=tv&wait=25", "\(urls)")
            #expect(urls.last == "https://edge.example/assistant/ack?queue=tv", "\(urls)")
        }
    }

    @Test("a TV lane says it reports results, and hands each accepted play the reporter of its own request id")
    func test_tvLaneReportsResults() async throws {
        let name = "a film played on the TV"
        let results = PlayResults(post: { _, _ in })
        let rig = try rig(rowsOf: name, queued: [name], lane: AssistantLane(id: "lane", name: "Living room"),
                          results: results)
        #expect(await rig.drainer.drain(wait: 25))
        let body = try #require(rig.edge.state.withLock { $0.drainBodies.first })
        #expect(try JSONDecoder().decode([String: JSONValue].self, from: body)
                == ["name": .string("Living room"), "results": .number(1)])
        let reporter = try #require(rig.effects.reporters.first.flatMap { $0 })
        // The request's id is its accept's (the vector's `ok.accept.id`): the same reporter answers for it again.
        #expect(results.reporter(for: "107c3e7a7ecd1378edde305f069e7a0f") === reporter)
    }

    @Test("a lane-less drain and the library's queue have no results to send")
    func test_noResultsWithoutALane() async throws {
        let name = "a film played on the TV"
        let results = PlayResults(post: { _, _ in })
        let tv = try rig(rowsOf: name, queued: [name], results: results)
        #expect(await tv.drainer.drain(wait: 25))
        #expect(tv.effects.reporters.count == 1 && tv.effects.reporters[0] == nil)
        let library = "a film added to the watchlist"
        let other = try rig(rowsOf: library, queued: [library], lane: AssistantLane(id: "lane", name: "TV"),
                            results: results)
        #expect(await other.drainer.drain(wait: 25))
        #expect(other.effects.reporters.count == 1 && other.effects.reporters[0] == nil)
        #expect(tv.edge.state.withLock { $0.drainBodies.allSatisfy(\.isEmpty) }, "no lane, no body")
    }

    @Test("a play older than 120 s, or made while the TV slept, is stale: acknowledged, never played")
    func test_tvStale() async throws {
        for name in ["a play more than 120 s old", "a play made while the TV slept"] {
            let rig = try rig(rowsOf: name, queued: [name])
            #expect(await rig.drainer.drain(wait: 25), Comment(rawValue: name))
            #expect(rig.effects.performed.isEmpty, Comment(rawValue: name))
            #expect(rig.rows.state.withLock { $0.recorded.isEmpty }, Comment(rawValue: name))
            #expect(rig.edge.state.withLock { $0.acks } == [1], Comment(rawValue: name))
        }
    }

    @Test("a request drained from the wrong queue is refused as wrong_queue and acknowledged")
    func test_wrongQueue() async throws {
        // A write that den-edge put in the TV's queue.
        let write = try rig(rowsOf: "a library op moved into the TV's queue", queued: ["a library op moved into the TV's queue"])
        #expect(await write.drainer.drain(wait: 25))
        #expect(write.effects.performed.isEmpty)
        #expect(write.edge.state.withLock { $0.acks } == [1])
        // A play that den-edge put in the library's queue.
        let play = try rig(rowsOf: "a play moved into the library's queue", queued: ["a play moved into the library's queue"])
        #expect(await play.drainer.drain(wait: 25))
        #expect(play.effects.performed.isEmpty)
        #expect(play.edge.state.withLock { $0.acks } == [1])
    }

    @Test("a play by a grant with no play record is refused, and an applied one is a replay")
    func test_tvRefusals() async throws {
        let none = try rig(rowsOf: "a play by a grant with no play record", queued: ["a play by a grant with no play record"])
        #expect(await none.drainer.drain())
        #expect(none.effects.performed.isEmpty)
        let replay = try rig(rowsOf: "a play id already applied", queued: ["a play id already applied"])
        #expect(await replay.drainer.drain() == false, "no news")
        #expect(replay.effects.performed.isEmpty)
        #expect(replay.edge.state.withLock { $0.acks } == [1])
    }

    @Test("the TV's queue is drained only while a play record is live, and the library's only for a write grant")
    func test_tvNeedsAPlayRecord() async throws {
        let name = "a film played on the TV"
        let rig = try rig(rowsOf: name, queued: [name])
        rig.rows.state.withLock { $0.activity = AssistantActivity(writes: true, reads: true, plays: false, readRecords: true) }
        for _ in 0..<120 {   // 120 polls
            #expect(await rig.drainer.drain(wait: 25) == false)
            rig.clock.advance(0.5)   // the whole hour of polls, kept inside the play's 120 s
        }
        #expect(rig.edge.state.withLock { $0.drains } == 0, "write and read connections alone don't open the TV's queue")
        rig.rows.state.withLock { $0.activity = AssistantActivity(plays: true) }
        #expect(await rig.drainer.drain(wait: 25))
        #expect(rig.edge.state.withLock { $0.drains } == 1)
        #expect(rig.effects.performed.count == 1)
    }

    @Test("a play refused for the TV's own reason is still recorded and acknowledged, so it is not tried again")
    func test_tvRefusalIsHandled() async throws {
        let name = "a film played on the TV"
        let rig = try rig(rowsOf: name, queued: [name])
        rig.effects.refusal = "the parental limit stopped it."
        var shown: [AssistantDrainer.Applied] = []
        rig.drainer.onApplied = { shown.append($0) }
        #expect(await rig.drainer.drain(wait: 25))
        #expect(shown.first?.refusal == "the parental limit stopped it.")
        #expect(rig.rows.state.withLock { $0.recorded.count } == 1)
        #expect(rig.edge.state.withLock { $0.acks } == [1])
    }

    @Test("the notice names the assistant and the title")
    func test_clientName() throws {
        let base = try vector("a film added to the watchlist")
        #expect(AssistantDrainer.clientName(grant: "d7047d7faa4c6f77e1919c132bb6bd9f", in: base.grants) == "Claude")
    }
}
