import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The TV publishing the projection of the library for the assistants that may read it (den-spec
/// wire/assistant-v1.md §15), over the spec's own `assistant_projection` vector: den-core builds and seals, so a
/// publish here is a real one, and the live and the dropped connections are the vector's.
@MainActor
@Suite("Assistant reads: publishing the projection")
struct AssistantPublisherTests {
    private struct Vector: Decodable {
        struct Request: Decodable {
            let library: String
            let documents: [JSONValue]
            let layouts: [String: JSONValue]
            let head: Int
            let read: SettingsRow?
            let grants: SettingsRow?
            let prefs: SettingsRow?
            let localRevoked: [String]
            let now: Int64
        }
        let request: Request
    }

    private let vector: Vector.Request
    private let live = "d7047d7faa4c6f77e1919c132bb6bd9f"
    private let dropped: Set = ["0ad714db3029f1b328e84e1179ecf55e", "b022f916e009de3d52089206f3695532",
                                "fee3c42b428a8786487289d6d6ad544d"]

    init() throws {
        vector = try Fixtures.decode(Vector.self, from: "assistant-projection.json").request
    }

    /// The library as the log holds it, which a test moves on. Its revision moves as the log's does: when what a
    /// projection is built from changes, never for the head alone.
    final class Source: AssistantProjectionSource, @unchecked Sendable {
        let input: Mutex<AssistantProjectionInput?>
        /// How many times the log was read to its head and its documents handed over: one build's worth of work.
        let builds = Mutex(0)
        private struct Content: Equatable {
            var documents: [JSONValue]
            var read, grants, prefs: SettingsRow?
            var localRevoked: Set<String>
        }
        private let seen = Mutex<(content: Content?, revision: Int)>((nil, 0))

        init(_ input: AssistantProjectionInput?) { self.input = Mutex(input) }

        private func revision(_ input: AssistantProjectionInput?) -> Int {
            let content = input.map {
                Content(documents: $0.documents, read: $0.read, grants: $0.grants, prefs: $0.prefs,
                        localRevoked: $0.localRevoked)
            }
            return seen.withLock { seen in
                if seen.content != content { seen = (content, seen.revision + 1) }
                return seen.revision
            }
        }

        func assistantActivity(now: Date) async -> AssistantActivity {
            let input = input.withLock { $0 }
            return AssistantActivity(writes: true, reads: true, readRecords: input?.read?.values.isEmpty == false,
                                     revision: revision(input))
        }

        func projectionInput(now: Date) async -> AssistantProjectionInput? {
            builds.withLock { $0 += 1 }
            var input = input.withLock { $0 }
            let current = revision(input)
            input?.revision = current
            return input
        }
    }

    /// den-edge's projection endpoint, with the answer a test scripts for each method.
    final class Edge: HTTPClient, @unchecked Sendable {
        struct Seen {
            let method: String
            let path: String
            let body: Data?
            let member: String?
        }

        struct Answer {
            var status = 204
            var body = "{}"
            var headers: [String: String] = [:]
        }

        struct State {
            var put = Answer()
            var requests: [Seen] = []
        }
        let state = Mutex(State())

        var puts: [String] { state.withLock { $0.requests.filter { $0.method == "PUT" }.map(\.path) } }
        var deletes: [String] { state.withLock { $0.requests.filter { $0.method == "DELETE" }.map(\.path) } }
        var count: Int { state.withLock { $0.requests.count } }
        var requestCount: [Seen] { state.withLock { $0.requests } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let answer = state.withLock { state -> Answer in
                state.requests.append(Seen(method: request.httpMethod ?? "", path: request.url?.path ?? "",
                                           body: request.httpBody,
                                           member: request.value(forHTTPHeaderField: "x-den-library-member")))
                return request.httpMethod == "PUT" ? state.put : Answer()
            }
            return (Data(answer.body.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status,
                                                            httpVersion: nil, headerFields: answer.headers)!)
        }
    }

    final class Clock: Sendable {
        private let date: Mutex<Date>

        init(_ date: Date) { self.date = Mutex(date) }

        var now: Date { date.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private struct Rig {
        let publisher: AssistantPublisher
        let source: Source
        let edge: Edge
        let clock: Clock
        let layouts: Layouts
    }

    private func rig(input: AssistantProjectionInput? = nil) -> Rig {
        let start = input ?? AssistantProjectionInput(documents: vector.documents, head: vector.head, read: vector.read,
                                                     grants: vector.grants, prefs: vector.prefs,
                                                     localRevoked: Set(vector.localRevoked))
        let source = Source(start)
        let edge = Edge()
        let clock = Clock(Date(timeIntervalSince1970: Double(vector.now) / 1000))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let client = AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let layouts = Layouts(vector.layouts)
        let publisher = AssistantPublisher(client: client, source: source, libraryID: vector.library,
                                           layouts: { layouts.current }, now: { clock.now },
                                           random: { String(repeating: "ab", count: 32) })
        return Rig(publisher: publisher, source: source, edge: edge, clock: clock, layouts: layouts)
    }

    /// The device's season layouts: a revision a test moves, with or without changing what they say.
    final class Layouts: @unchecked Sendable {
        let state: Mutex<(revision: Int, layouts: [String: JSONValue])>
        init(_ layouts: [String: JSONValue]) { state = Mutex((0, layouts)) }
        var current: AssistantLayouts {
            let (revision, layouts) = state.withLock { $0 }
            return AssistantLayouts(revision: revision) { layouts }
        }
        func note(_ layouts: [String: JSONValue]? = nil) {
            state.withLock { $0 = ($0.revision + 1, layouts ?? $0.layouts) }
        }
    }

    @Test("the first pass puts the live connection's whole set and drops the revoked, expired and unreadable ones")
    func test_firstPass() async throws {
        let rig = rig()
        await rig.publisher.publish()
        #expect(rig.edge.puts == ["/assistant/projection/\(live)"])
        #expect(Set(rig.edge.deletes) == Set(dropped.map { "/assistant/projection/\($0)" }))
        let put = try #require(rig.edge.state.withLock { $0.requests.first { $0.method == "PUT" } })
        struct Body: Decodable { let set: String; let parts: [String] }
        let body = try JSONDecoder().decode(Body.self, from: try #require(put.body))
        #expect(body.set.count == 32 && !body.parts.isEmpty, "the set and its parts, as sealed")
        #expect(put.member?.hasSuffix(":" + LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32))).member) == true)
    }

    @Test("nothing is sent again while the library is unchanged, and a dropped connection is dropped once")
    func test_quietWhenUnchanged() async {
        let rig = rig()
        await rig.publisher.publish()
        let sent = rig.edge.count
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.count == sent)
    }

    @Test("a change to the lists is published")
    func test_digestChanged() async {
        let rig = rig()
        await rig.publisher.publish()
        rig.source.input.withLock { $0?.documents = []; $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 2)
    }

    @Test("a change to the household's hide rules is published; the same rules are not")
    func test_prefsChange() async throws {
        let rig = rig()
        await rig.publisher.publish()
        rig.source.input.withLock { $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 1, "same prefs, same digest")

        var changed = try #require(vector.prefs)
        let stamp = WireStamp(t: 1_790_000_100_000, c: 0, d: "a1b2c3d4e5f60718")
        changed.values["den.minReleaseYear"] = WireStamped(.int(1999), at: stamp)
        rig.source.input.withLock { $0?.prefs = changed; $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 2, "the hide rules are in the digest")
    }

    @Test("a rating changed is published")
    func test_ratingChange() async throws {
        let rig = rig()
        await rig.publisher.publish()
        // Another device rates a film: its title document gains a newer reaction, and the log head moves.
        let documents = vector.documents.map { document -> JSONValue in
            guard case .object(var body) = document, case .object(let title)? = body["title"],
                  title["type"] == .string("movie"), body["kind"] == .string("title") else { return document }
            body["reaction"] = .object(["value": .string("dislike"),
                                        "at": .array([.number(1_790_000_050_000), .number(0), .string("bbbbbbbbbbbbbbbb")])])
            return .object(body)
        }
        #expect(documents != vector.documents, "a film document was rated")
        rig.source.input.withLock { $0?.documents = documents; $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 2)
    }

    @Test("a heartbeat puts the set again every 15 minutes, so its time stays fresh")
    func test_heartbeat() async {
        let rig = rig()
        await rig.publisher.publish()
        rig.clock.advance(AssistantPublisher.heartbeat - 30)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 1, "not yet")
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 2)
        #expect(rig.edge.deletes.count == dropped.count, "and the drops are not repeated")
    }

    @Test("a connection that comes back is dropped again")
    func test_droppedAgainWhenItReappears() async {
        let rig = rig()
        await rig.publisher.publish()
        // The dropped connections leave the read row, then return.
        var without = vector.read
        let kept = without?.values.filter { $0.key == live } ?? [:]
        without?.values = kept
        rig.source.input.withLock { $0?.read = without; $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        rig.source.input.withLock { $0?.read = vector.read; $0?.head += 1 }
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.deletes.count == dropped.count * 2)
    }

    @Test("a den-edge with no projection endpoint idles for an hour, then asks again")
    func test_endpointAbsentIdles() async {
        let rig = rig()
        rig.edge.state.withLock { $0.put = Edge.Answer(status: 404, body: #"{"error":"not_found"}"#) }
        await rig.publisher.publish()
        let sent = rig.edge.count
        rig.clock.advance(120)
        rig.source.input.withLock { $0?.head += 1 }
        await rig.publisher.publish()
        #expect(rig.edge.count == sent, "no request while it idles")
        rig.clock.advance(AssistantPublisher.unsupportedPause)
        await rig.publisher.publish()
        #expect(rig.edge.count > sent)
    }

    @Test("404 unknown_grant is a connection no session names yet, not a missing endpoint")
    func test_unknownGrantIsNotAbsence() async {
        let rig = rig()
        rig.edge.state.withLock { $0.put = Edge.Answer(status: 404, body: #"{"error":"unknown_grant"}"#) }
        await rig.publisher.publish()
        #expect(rig.edge.deletes.count == dropped.count, "the pass went on to the drops and finished")
        let sent = rig.edge.count
        rig.clock.advance(60)
        await rig.publisher.publish()
        #expect(rig.edge.count == sent, "tried again with the next change or heartbeat, not on every pass")
        rig.clock.advance(AssistantPublisher.heartbeat)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 2, "the heartbeat tries it again")
    }

    @Test("a 429 backs off for the wait it names")
    func test_throttled() async {
        let rig = rig()
        rig.edge.state.withLock { $0.put = Edge.Answer(status: 429, headers: ["Retry-After": "600"]) }
        await rig.publisher.publish()
        let sent = rig.edge.count
        rig.clock.advance(300)
        await rig.publisher.publish()
        #expect(rig.edge.count == sent)
        rig.edge.state.withLock { $0.put = Edge.Answer() }
        rig.clock.advance(400)
        await rig.publisher.publish()
        #expect(rig.edge.count > sent)
    }

    @Test("no read connection, no work: no request, no read of the log, no build — for an hour of passes")
    func test_noReadRecords() async {
        let rig = rig(input: AssistantProjectionInput(documents: vector.documents, head: 5, read: nil,
                                                       grants: vector.grants))
        for step in 0..<120 {
            rig.source.input.withLock { $0?.head = 5 + step }   // the library keeps changing
            await rig.publisher.publish()
            rig.clock.advance(30)
        }
        #expect(rig.edge.requestCount.isEmpty)
        #expect(rig.source.builds.withLock { $0 } == 0)
    }

    @Test("with a live read connection and a quiet library, an hour costs one build and a put per heartbeat")
    func test_quietHourWithAReader() async {
        let rig = rig()
        for _ in 0..<120 {
            await rig.publisher.publish()
            rig.clock.advance(30)
        }
        // The first pass, then a heartbeat every 15 minutes: builds are the log reads, puts the sets.
        #expect(rig.source.builds.withLock { $0 } == 4)
        #expect(rig.edge.puts.count == 4)
        #expect(rig.edge.deletes.count == dropped.count, "the dropped ones once")
    }

    /// Each progress write moved the head and Continue Watching's fraction, so every 30 s pass behind the
    /// player built the whole library and put it again.
    @Test("an hour of playback, its progress writes changing the lists, publishes on the heartbeat alone")
    func test_playbackPublishesOnHeartbeat() async {
        let rig = rig()
        await rig.publisher.publish()
        let builds = rig.source.builds.withLock { $0 }
        for step in 1...120 {
            rig.source.input.withLock { input in
                input?.head += 1
                input?.documents = step.isMultiple(of: 2) ? vector.documents : []
            }
            rig.clock.advance(30)
            await rig.publisher.publish(heartbeatOnly: true)
        }
        #expect(rig.edge.puts.count == 1 + 4, "one put per 15-minute heartbeat")
        #expect(rig.source.builds.withLock { $0 } == builds + 4, "and a build only for each")

        rig.source.input.withLock { $0?.documents = []; $0?.head += 1 }
        rig.clock.advance(30)
        await rig.publisher.publish()
        #expect(rig.edge.puts.count == 6, "the change goes out with the first pass after the player closes")
    }

    @Test("a split household: the household's connections, Owner's lists, and a change to either builds again")
    func test_splitHousehold() async {
        let household = Source(AssistantProjectionInput(documents: [], head: 3, read: vector.read, grants: vector.grants,
                                                        localRevoked: Set(vector.localRevoked)))
        let owner = Source(AssistantProjectionInput(documents: vector.documents, head: vector.head, prefs: vector.prefs))
        let edge = Edge()
        let clock = Clock(Date(timeIntervalSince1970: Double(vector.now) / 1000))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let layouts = Layouts(vector.layouts)
        let publisher = AssistantPublisher(
            client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys),
            source: SplitHouseholdProjectionSource(household: household, owner: owner), libraryID: vector.library,
            layouts: { layouts.current }, now: { clock.now }, random: { String(repeating: "ab", count: 32) })

        await publisher.publish()
        #expect(edge.puts == ["/assistant/projection/\(live)"], "Owner's log holds no read record; the household's does")
        clock.advance(60)
        await publisher.publish()
        #expect(owner.builds.withLock { $0 } == 1, "nothing moved")

        _ = household.input.withLock { $0?.localRevoked.insert("0123") }   // say, a connection revoked here
        clock.advance(60)
        await publisher.publish()
        #expect(owner.builds.withLock { $0 } == 2, "a change to the connections' rows builds again")

        owner.input.withLock { $0?.documents = []; $0?.head += 1 }
        clock.advance(60)
        await publisher.publish()
        #expect(edge.puts.count == 2, "a change to Owner's lists is published")
    }

    @Test("a log not read to its head publishes nothing")
    func test_noInput() async {
        let rig = rig()
        rig.source.input.withLock { $0 = nil }
        await rig.publisher.publish()
        #expect(rig.edge.requestCount.isEmpty)
    }

    @Test("den-core's secure random is 32 bytes of hex, fresh each time")
    func test_secureRandom() {
        let one = AssistantPublisher.secureRandom(), two = AssistantPublisher.secureRandom()
        #expect(one.count == 64 && one != two)
    }
}

/// What a pass builds is decided by revisions, not by the log's head or a deep compare of the layouts.
extension AssistantPublisherTests {
    /// A delivery lease or a download row moves the head and changes nothing the lists read.
    @Test("a head that moved without changing what the lists are built from builds nothing")
    func test_headAloneBuildsNothing() async {
        let rig = rig()
        await rig.publisher.publish()
        let builds = rig.publisher.projectionBuilds
        let reads = rig.source.builds.withLock { $0 }
        for _ in 0..<10 {
            rig.source.input.withLock { $0?.head += 1 }
            rig.clock.advance(30)
            await rig.publisher.publish()
        }
        #expect(rig.publisher.projectionBuilds == builds, "no projection built")
        #expect(rig.source.builds.withLock { $0 } == reads, "and the log not read to its head for one")
        #expect(rig.edge.puts.count == 1)
    }

    @Test("the layouts are built only when their revision moves, and the lists only when the layouts differ")
    func test_layoutsByRevision() async {
        let rig = rig()
        await rig.publisher.publish()
        #expect(rig.publisher.layoutBuilds == 1)
        rig.clock.advance(30)
        await rig.publisher.publish()
        #expect(rig.publisher.layoutBuilds == 1, "an unchanged revision builds no layouts")

        rig.layouts.note()   // a series page noted its layout again, unchanged
        rig.clock.advance(30)
        await rig.publisher.publish()
        #expect(rig.publisher.layoutBuilds == 2)
        #expect(rig.publisher.projectionBuilds == 1, "the same layouts build no projection")

        rig.layouts.note([:])   // a layout that does change
        rig.clock.advance(30)
        await rig.publisher.publish()
        #expect(rig.publisher.projectionBuilds == 2)
    }
}
