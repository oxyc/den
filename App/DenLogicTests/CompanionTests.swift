import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den
// swiftlint:disable file_length

private final class IdentityRecordingHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int
    private(set) var requests: [URLRequest] = []

    init(status: Int) { self.status = status }

    func setStatus(_ status: Int) { lock.withLock { self.status = status } }
    var requestCount: Int { lock.withLock { requests.count } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let status = lock.withLock { requests.append(request); return self.status }
        let response = try #require(HTTPURLResponse(url: request.url!, statusCode: status,
                                                    httpVersion: nil, headerFields: nil))
        return (Data(), response)
    }
}

private struct Route { let match: String; let status: Int; let body: String }
private struct RouteHTTP: HTTPClient {
    let routes: [Route]
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url?.absoluteString ?? ""
        let route = routes.first { url.contains($0.match) }
        let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x")!,
                                       statusCode: route?.status ?? 200, httpVersion: nil, headerFields: nil)!
        let body = route?.body ?? "{}"
        return (inboxDrainAnswer(request, queue: { _ in body }), response)
    }
}

@MainActor
private final class CompanionConfigSource {
    var value = RemoteConfig.permissiveDefault
    func load() -> RemoteConfig { value }
}

@MainActor
private final class CompanionSuspensionGate {
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var didEnter = false

    func suspend() async {
        didEnter = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilEntered() async {
        guard !didEnter else { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
private func companionSession(_ identity: ProfileIdentity, mode: ProfileMode = .owner) -> ProfileSession {
    let trackers = WatchSync([])
    return ProfileSession(identity: identity, mode: mode, store: ExistingProfileStore(
        library: LibraryModel(store: InMemoryLibraryStore()),
        episodeProgress: EpisodeProgressStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
        watchSync: trackers,
        pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
        preferences: UserPreferences(defaults: UserDefaults(suiteName: "companion-prefs-\(UUID())")!))
}

/// den-edge's drain answer: `queue(key)` is one inbox's `{"messages": …}`, returned as is to a `GET` (key in the
/// header) and gathered into `{"queues": …}` in key order for a `POST {"keys": …}`.
private func inboxDrainAnswer(_ request: URLRequest, queue: (String) -> String) -> Data {
    guard request.httpMethod == "POST", request.url?.path == "/inbox/drain",
          let body = request.httpBody,
          let keys = (try? JSONSerialization.jsonObject(with: body) as? [String: [String]])?["keys"] else {
        return Data(queue(request.value(forHTTPHeaderField: DenEdgeLink.header) ?? "").utf8)
    }
    let queues = keys.map { key in
        (try? JSONSerialization.jsonObject(with: Data(queue(key).utf8)) as? [String: Any])?["messages"] ?? []
    }
    return (try? JSONSerialization.data(withJSONObject: ["queues": queues])) ?? Data()
}

/// EPIC-companion-phone — the "Link your phone" flow persists the shared key, and a drained push
/// lands in the app's stores (watchlist + plugins).
@MainActor
@Suite("Companion (phone → TV)")
// swiftlint:disable:next type_body_length
struct CompanionTests {
    private let base = URL(string: "https://edge.example")!

    /// No test in this suite touches the process-wide replay domain. In particular, rerunning a fixed sealed
    /// envelope must exercise the message again instead of inheriting its id from a previous test process.
    private func makeInbox(http: any HTTPClient, now: @escaping () -> Date = { Date() }) -> CompanionInbox {
        let defaults = UserDefaults(suiteName: "companion-replay-\(UUID())")!
        return CompanionInbox(client: InboxClient(http: http, baseURL: base), now: now,
                              replay: InboxReplayGuard(defaults: defaults))
    }

    // MARK: link

    /// den-edge's `/pair` routes, with a phone behind them that joins with the code the TV shows.
    private final class PairRelay: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var sid = Data()
        private var slots: [String: Data] = [:]
        private var joiner: Pairing.Joiner?
        private var joined: Pairing.Joined?
        /// den-edge ends the session before anyone joins.
        var expires = false

        func join(_ code: Pairing.Code) {
            lock.withLock {
                let joiner = Pairing.Joiner(secret: code.secret, sid: sid, label: "Mac · Chrome")
                self.joiner = joiner
                slots["a"] = joiner.message
            }
        }

        var handover: Pairing.Handover? { lock.withLock { slots["d"].flatMap { joined?.open($0) } } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let parts = url.path.split(separator: "/").map(String.init)
            let sent = (try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())) ?? [:]
            let (status, body): (Int, [String: String]) = lock.withLock {
                if parts == ["pair", "new"] {
                    sid = Data(hex: sent["sid"] ?? "")
                    return (200, ["nameplate": "ABCD"])
                }
                guard !expires, parts.count == 3, request.httpMethod != "DELETE" else { return (410, [:]) }
                if request.httpMethod == "PUT", let message = Data(base64url: sent["m"] ?? "") {
                    slots[parts[2]] = message
                    if parts[2] == "b", let joined = joiner?.finish(message) {
                        self.joined = joined
                        slots["c"] = joined.message
                    }
                    return (200, [:])
                }
                return slots[parts[2]].map { (200, ["m": $0.base64EncodedString().base64url]) } ?? (202, [:])
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (try JSONEncoder().encode(body), response)
        }
    }

    private final class Linked { var credential: String?; var device: String? }

    private func pairing(_ relay: PairRelay, libraryKey: Data? = Data(repeating: 7, count: 32),
                         linked: Linked) -> CompanionLinkModel {
        CompanionLinkModel(client: PairingClient(http: relay, baseURL: base, pollInterval: .zero),
                           libraryKey: { libraryKey },
                           onLink: { credential, device, _ in linked.credential = credential; linked.device = device })
    }

    /// Waits for the phase itself to change rather than polling against a count: a busy simulator outran any bound.
    private func until(_ model: CompanionLinkModel, _ reached: (CompanionLinkModel.Phase) -> Bool) async {
        while !reached(model.phase) {
            await withCheckedContinuation { (changed: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = model.phase } onChange: { changed.resume() }
            }
        }
    }

    @Test("get a code → a device joins → allowed by the name it gave → linked under its credential")
    func test_companion_pairingAllowed() async throws {
        let relay = PairRelay()
        let linked = Linked()
        let model = pairing(relay, linked: linked)
        let running = Task { await model.link() }
        await until(model) { if case .code = $0 { true } else { false } }
        guard case .code(let code) = model.phase else { Issue.record("no code shown: \(model.phase)"); return }
        relay.join(code)
        await until(model) { $0 == .approving("Mac · Chrome") }
        #expect(model.phase == .approving("Mac · Chrome"))
        model.answer(true)
        await running.value

        #expect(model.phase == .linked)
        let handover = try #require(relay.handover)
        #expect(handover.libraryKey == Data(repeating: 7, count: 32))
        #expect(linked.credential == Pairing.linkCredential(handover.linkKey) && linked.device == "Mac · Chrome")
    }

    @Test("a device the user doesn't allow links nothing")
    func test_companion_pairingDeclined() async {
        let relay = PairRelay()
        let linked = Linked()
        let model = pairing(relay, linked: linked)
        let running = Task { await model.link() }
        await until(model) { if case .code = $0 { true } else { false } }
        if case .code(let code) = model.phase { relay.join(code) }
        await until(model) { if case .approving = $0 { true } else { false } }
        model.answer(false)
        await running.value
        #expect(model.phase == .idle && linked.credential == nil && relay.handover == nil)
    }

    @Test("a session that ends before anyone joins → failed; no library key → failed without asking den-edge")
    func test_companion_pairingFails() async {
        let relay = PairRelay()
        relay.expires = true
        let linked = Linked()
        let model = pairing(relay, linked: linked)
        await model.link()
        guard case .failed = model.phase else { Issue.record("expected .failed, got \(model.phase)"); return }

        let keyless = pairing(PairRelay(), libraryKey: nil, linked: linked)
        await keyless.link()
        guard case .failed = keyless.phase else { Issue.record("expected .failed, got \(keyless.phase)"); return }
        #expect(linked.credential == nil)
    }

    @Test("a paired device keeps its link key and shares nothing in cleartext; a device list from before decodes as not paired")
    func test_companionLinks_paired() {
        let store = InMemorySecureStore()
        let links = CompanionLinks(store: store)
        links.add(inboxKey: "ffff6666", name: "Mac · Chrome", linkKey: Data(repeating: 1, count: 32))
        links.add(inboxKey: "aaaa1111")
        let reread = CompanionLinks(store: store)
        #expect(reread.devices.map(\.isPaired) == [true, false])
        #expect(reread.linkKeys == ["ffff6666": Data(repeating: 1, count: 32)])
        #expect(reread.unpairedKeys == ["aaaa1111"])
        let old = InMemorySecureStore([.companionInboxKey: #"[{"inboxKey":"eeee5555","linkedAt":0}]"#])
        #expect(CompanionLinks(store: old).devices.map(\.isPaired) == [false])
    }

    @Test("identity binds to the decrypting link, persists before a library row, and omission never clears it")
    func test_companionLinks_identityBindingAndLegacyOmission() {
        let store = InMemorySecureStore()
        let links = CompanionLinks(store: store)
        links.add(inboxKey: "first", name: "Same label", linkKey: Data(repeating: 1, count: 32))
        links.add(inboxKey: "second", name: "Same label", linkKey: Data(repeating: 2, count: 32))
        links.identify("second", name: "Same label", deviceID: "0011223344556677")

        let reread = CompanionLinks(store: store)
        #expect(reread.devices.first(where: { $0.inboxKey == "first" })?.deviceID == nil)
        #expect(reread.devices.first(where: { $0.inboxKey == "second" })?.deviceID == "0011223344556677")
        reread.identify("second", name: "Renamed", deviceID: nil)
        #expect(reread.devices.first(where: { $0.inboxKey == "second" })?.deviceID == "0011223344556677")
    }

    @Test("outgoing identities retry, resend after change, and are never drained as this TV's inbox")
    func test_companionLinks_outgoingIdentityDelivery() async throws {
        let store = InMemorySecureStore()
        let links = CompanionLinks(store: store)
        let linkKey = Data(0..<32)
        let inboxKey = Pairing.linkCredential(linkKey)
        links.addHost(inboxKey: inboxKey, name: "Living room", deviceID: "8899aabbccddeeff", linkKey: linkKey)
        #expect(links.inboxKeys.isEmpty && links.linkKeys.isEmpty && !links.isLinked)
        #expect(CompanionLinks(store: store).devices.first?.deviceID == "8899aabbccddeeff")

        let http = IdentityRecordingHTTP(status: 500)
        let client = InboxClient(http: http, baseURL: base)
        await links.syncOutgoingIdentities(using: client, name: "Apple TV", deviceID: "0011223344556677")
        #expect(http.requestCount == 1)
        http.setStatus(200)
        await links.syncOutgoingIdentities(using: client, name: "Apple TV", deviceID: "0011223344556677")
        #expect(http.requestCount == 2, "a failed first delivery remains pending")
        let reread = CompanionLinks(store: store)
        await reread.syncOutgoingIdentities(using: client, name: "Apple TV", deviceID: "0011223344556677")
        #expect(http.requestCount == 2, "a successful delivery is remembered after relaunch")
        await reread.syncOutgoingIdentities(using: client, name: "Bedroom TV", deviceID: "0011223344556677")
        #expect(http.requestCount == 3, "a name change resends")
        await reread.syncOutgoingIdentities(using: client, name: "Bedroom TV", deviceID: "fedcba9876543210")
        #expect(http.requestCount == 4, "an id change resends")

        #expect(try #require(http.requests.last).value(forHTTPHeaderField: DenEdgeLink.header) == inboxKey)
    }

    @Test("a paired link's cleartext message is dropped — den-edge could have written it")
    func test_companion_pairedLinkTakesOnlySealed() async {
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: #"{"messages":[{"type":"tmdbKey","key":"x"}]}"#)])
        final class Box { var key: String? }
        let box = Box()
        let replay = InboxReplayGuard(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let inbox = CompanionInbox(client: InboxClient(http: http, baseURL: base), replay: replay)
        await inbox.drain(keys: ["ffff6666"], sealKeys: ["ffff6666": Data(repeating: 1, count: 32)],
                          addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()),
                          allowsHouseholdKeys: { true }, onTMDBKey: { box.key = $0 })
        #expect(box.key == nil)
    }

    // MARK: drain → apply

    @Test("a drained push adds the watchlist title and offers the plugin for approval")
    func test_companion_drainAppliesPush() async {
        let body = """
        {"messages":[
          {"type":"watchlist","tmdbId":693134,"mediaType":"movie","title":"Dune: Part Two","year":2024},
          {"type":"addon","manifestUrl":"https://addon.example/manifest.json"}
        ]}
        """
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: http)

        await inbox.drain(keys: ["abc123def456"], addonStore: addonStore, library: library)

        #expect(addonStore.manifestURLs.isEmpty, "nothing installs itself from a phone")
        #expect(addonStore.pending == [URL(string: "https://addon.example/manifest.json")!])
        #expect(library.isInWatchlist(MediaIdentifier(693134, .movie)))
        #expect(inbox.lastConfirmation?.contains("waiting for your approval") == true)
    }

    /// A play message sent `secondsAgo` before the fixed clock the inbox reads.
    private static let now = Date(timeIntervalSince1970: 1_789_000_000)
    private static let playbackLinkKey = Data(repeating: 7, count: 32)

    private func playBody(title: String, tmdbId: Int, secondsAgo: Double) throws -> String {
        let message = #"{"type":"play","tmdbId":\#(tmdbId),"mediaType":"movie","title":"\#(title)"}"#
        return try sealedBody(message, linkKey: Self.playbackLinkKey, secondsAgo: secondsAgo)
    }

    /// A paired inbox entry as Web sends it. The timestamp is intentionally only in the authenticated envelope:
    /// `InboxClient` must use that value for freshness rather than trusting message JSON.
    private func sealedEntry(_ message: String, linkKey: Data, secondsAgo: Double,
                             id: String = "00112233445566778899aabbccddeeff") throws -> String {
        let sentAt = Int((Self.now.timeIntervalSince1970 - secondsAgo) * 1000)
        let envelope = #"{"id":"\#(id)","sentAt":\#(sentAt),"message":\#(message)}"#
        let box = try AES.GCM.seal(Data(envelope.utf8), using: Pairing.linkEncryptionKey(linkKey),
                                   authenticating: Data("den/inbox/v1".utf8))
        let combined = try #require(box.combined)
        return #"{"sealed":"\#(combined.base64EncodedString().base64url)"}"#
    }

    private func sealedBody(_ message: String, linkKey: Data, secondsAgo: Double,
                            id: String = "00112233445566778899aabbccddeeff") throws -> String {
        try #"{"messages":[\#(sealedEntry(message, linkKey: linkKey, secondsAgo: secondsAgo, id: id))]}"#
    }

    @Test("a sealed play routes only from the household queue and shows a starting toast")
    func test_companion_playRoutesAndPresents() async throws {
        let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        var playedTitle: String?
        let pairedInbox = makeInbox(http: http, now: { Self.now })
        await pairedInbox.drain(keys: ["abc123def456"],
                                sealKeys: ["abc123def456": Self.playbackLinkKey],
                                addonStore: addonStore, library: library,
                                onPlay: { playedTitle = $0.title; return true })
        #expect(playedTitle == nil, "a paired link authenticates its sender but is not the household play queue")

        let inbox = makeInbox(http: http, now: { Self.now })
        await inbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                          playbackOnly: ["abc123def456"],
                          addonStore: addonStore, library: library, onPlay: { push in
            playedTitle = push.title
            return true   // a source was found + presented
        })

        #expect(playedTitle == "Dune")
        #expect(inbox.lastConfirmation?.contains("Starting") == true)
    }

    @Test("the household queue plays, and drops everything else a library holder could send on it")
    func test_companion_householdQueueTakesOnlyPlays() async throws {
        let messages = [
            #"{"type":"watchlist","tmdbId":693134,"mediaType":"movie","title":"Dune: Part Two"}"#,
            #"{"type":"addon","manifestUrl":"https://addon.example/manifest.json"}"#,
            #"{"type":"tmdbKey","key":"x"}"#,
            #"{"type":"play","tmdbId":693134,"mediaType":"movie","title":"Dune"}"#,
        ]
        let entries = try messages.enumerated().map { index, message in
            try sealedEntry(message, linkKey: Self.playbackLinkKey, secondsAgo: 5,
                            id: String(format: "%032x", index + 1))
        }
        let body = #"{"messages":[\#(entries.joined(separator: ","))]}"#
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: http, now: { Self.now })
        var played: String?
        var key: String?
        await inbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                          playbackOnly: ["abc123def456"], addonStore: addonStore, library: library,
                          allowsHouseholdKeys: { true }, onPlay: { played = $0.title; return true },
                          onTMDBKey: { key = $0 })
        #expect(played == "Dune")
        #expect(key == nil && addonStore.pending.isEmpty && !library.isInWatchlist(MediaIdentifier(693134, .movie)))
    }

    @Test("only a fresh sealed transport push reaches the active player")
    func test_companion_transportRequiresSealedLink() async throws {
        let message = #"{"type":"transport","action":"pause","tmdbId":693134,"mediaType":"movie"}"#
        let cleartext = #"{"messages":[\#(message)]}"#
        let linkKey = Data(repeating: 7, count: 32)
        var received: [PlaybackTransportPush.Action] = []
        for (body, sealKeys) in [
            (cleartext, [:]),
            (try sealedBody(message, linkKey: linkKey, secondsAgo: 5), ["abc123def456": linkKey]),
            (try sealedBody(message, linkKey: linkKey, secondsAgo: 600,
                            id: "ffeeddccbbaa99887766554433221100"), ["abc123def456": linkKey]),
        ] {
            let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
            let inbox = makeInbox(http: http, now: { Self.now })
            await inbox.drain(keys: ["abc123def456"], sealKeys: sealKeys,
                              playbackOnly: ["abc123def456"],
                              addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                              library: LibraryModel(store: InMemoryLibraryStore()),
                              onTransport: { received.append($0.action); return true })
        }
        let fresh = try sealedBody(message, linkKey: linkKey, secondsAgo: 5,
                                   id: "11223344556677889900aabbccddeeff")
        let legacyHTTP = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: fresh)])
        let legacyInbox = makeInbox(http: legacyHTTP, now: { Self.now })
        await legacyInbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": linkKey],
                                addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                                library: LibraryModel(store: InMemoryLibraryStore()),
                                onTransport: { received.append($0.action); return true })
        #expect(received == [.pause], "unsealed and stale controls must never reach the player")
    }

    @Test("a play push with no source shows a no-source toast")
    func test_companion_playNoSources() async throws {
        let body = try playBody(title: "Obscure", tmdbId: 1, secondsAgo: 5)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: http, now: { Self.now })

        await inbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                          playbackOnly: ["abc123def456"],
                          addonStore: addonStore, library: library, onPlay: { _ in false })

        #expect(inbox.lastConfirmation?.contains("No playable source") == true)
    }

    @Test("a play over the parental limit is refused with a message, and never reaches the player")
    func test_companion_playBlockedByParentalLimit() async throws {
        let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let inbox = makeInbox(http: http, now: { Self.now })
        var played = false
        await inbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                          playbackOnly: ["abc123def456"],
                          addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()),
                          onPlay: { _ in played = true; return true },
                          blocksPlay: { $0.identifier == MediaIdentifier(693134, .movie) })
        #expect(!played)
        #expect(inbox.lastConfirmation?.contains("parental limit") == true)
    }

    @Test("decoded play commits no stale prompt or source after Owner→Kid or KidA→KidB", arguments: [false, true])
    func test_companion_actualAdmissionRejectsStaleParentalPrompt(startsAsKid: Bool) async throws {
        let body = try playBody(title: "Private title", tmdbId: 693134, secondsAgo: 5)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let inbox = makeInbox(http: http, now: { Self.now })
        let gate = CompanionSuspensionGate()
        let old = companionSession(ProfileIdentity(rawValue: startsAsKid ? "kid-a" : "owner"),
                                   mode: startsAsKid ? .kid : .owner)
        let next = companionSession(ProfileIdentity(rawValue: "kid-b"), mode: .kid)
        let household = HouseholdModel(activeProfile: old)
        let router = Router()
        var sources = 0
        let admission = CompanionPlaybackAdmission(
            fence: old.runtime.fence, router: router, allowed: { true },
            parentalBlocks: { _ in await gate.suspend(); return true },
            resolve: { _ in sources += 1; return nil })
        let drain = Task { await inbox.drain(
            keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
            playbackOnly: ["abc123def456"],
            addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
            library: old.library, canApply: { admission.isCurrent },
            allowsPlayback: { admission.acceptsPlayback }, onBlockedPlay: { admission.blocked($0) },
            onPlay: { await admission.play($0) }, blocksPlay: { await admission.blocks($0) }) }
        await gate.waitUntilEntered()
        router.prepareForProfileSwitch()
        household.activate(next)
        gate.release()
        _ = await drain.value
        #expect(router.blockedOpen == nil)
        #expect(router.blockedPlay == nil)
        #expect(router.playRoute == nil)
        #expect(inbox.lastConfirmation == nil)
        #expect(sources == 0)
        router.resumeBlockedOpen()
        #expect(router.playRoute == nil)
    }

    @Test("decoded play does no parental/source work under hard config and recovers once allowed")
    func test_companion_actualAdmissionObeysHardUpdateAndRecovers() async throws {
        let hard = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                features: [:], notice: nil)
        let configSource = CompanionConfigSource()
        let config = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { await configSource.load() })
        let profile = companionSession(.existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let router = Router()
        router.permitsContent = { config.updateRequirement != .hard }
        var sources = 0
        var policies = 0
        let admission = CompanionPlaybackAdmission(
            fence: household.activeProfile.runtime.fence, router: router,
            allowed: { config.updateRequirement != .hard },
            parentalBlocks: { _ in policies += 1; return false },
            resolve: { push in
                sources += 1
                return PlayRoute(candidates: [URL(string: "https://media.example/movie.mp4")!],
                                 title: push.title, mediaID: push.identifier)
            })
        // First prove ordinary ingress presents a route, then activate hard config over that open player.
        for hardRequired in [false, true, false] {
            configSource.value = hardRequired ? hard : .permissiveDefault
            await config.refresh()
            router.setHardUpdateRequired(hardRequired)
            let before = sources
            let policyBefore = policies
            let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5)
            let inbox = makeInbox(http: RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)]),
                                  now: { Self.now })
            let current = CompanionPlaybackAdmission(
                fence: profile.runtime.fence, router: router, allowed: { config.updateRequirement != .hard },
                parentalBlocks: admission.parentalBlocks, resolve: admission.resolve)
            await inbox.drain(
                keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                playbackOnly: ["abc123def456"],
                addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                library: profile.library, canApply: { current.isCurrent },
                allowsPlayback: { current.acceptsPlayback }, onBlockedPlay: { current.blocked($0) },
                onPlay: { await current.play($0) }, blocksPlay: { await current.blocks($0) })
            #expect(sources == before + (hardRequired ? 0 : 1))
            #expect(policies == policyBefore + (hardRequired ? 0 : 1))
            #expect((router.playRoute == nil) == hardRequired)
            if hardRequired { #expect(inbox.lastConfirmation == nil) }
        }
    }

    @Test("decoded command held in parental evidence cannot cross hard activation or cancellation", arguments: [false, true])
    func test_companion_gateDuringParentalAwait(cancel: Bool) async throws {
        let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5)
        let inbox = makeInbox(http: RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)]),
                              now: { Self.now })
        let profile = companionSession(.existingOwner)
        let household = HouseholdModel(activeProfile: profile)
        let router = Router()
        let gate = CompanionSuspensionGate()
        var sources = 0
        let admission = CompanionPlaybackAdmission(
            fence: household.activeProfile.runtime.fence, router: router, allowed: { true },
            parentalBlocks: { _ in await gate.suspend(); return false },
            resolve: { _ in sources += 1; return nil })
        let task = Task { await inbox.drain(
            keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
            playbackOnly: ["abc123def456"],
            addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
            library: profile.library, canApply: { admission.isCurrent },
            allowsPlayback: { admission.acceptsPlayback }, onBlockedPlay: { admission.blocked($0) },
            onPlay: { await admission.play($0) }, blocksPlay: { await admission.blocks($0) }) }
        await gate.waitUntilEntered()
        if cancel { task.cancel() } else {
            router.setHardUpdateRequired(true)
            router.setHardUpdateRequired(false)
        }
        gate.release()
        _ = await task.value
        #expect(sources == 0 && router.playRoute == nil && router.blockedOpen == nil)
        #expect(inbox.lastConfirmation == nil)
    }

    @Test("a profile switch while the parental check is suspended never reaches playback or stale UI")
    func test_companion_profileSwitchDuringParentalCheckStopsPlay() async throws {
        let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let inbox = makeInbox(http: http, now: { Self.now })
        let gate = CompanionSuspensionGate()
        let owner = companionSession(.existingOwner)
        let visitor = companionSession(ProfileIdentity(rawValue: "visitor-companion-race"))
        let household = HouseholdModel(activeProfile: owner)
        var played = false
        let drain = owner.runtime.launch { fence in
            _ = await inbox.drain(
                keys: ["abc123def456"],
                sealKeys: ["abc123def456": Self.playbackLinkKey],
                playbackOnly: ["abc123def456"],
                addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                library: owner.library,
                canApply: { fence.isCurrent },
                onPlay: { _ in played = true; return true },
                blocksPlay: { _ in await gate.suspend(); return false })
        }
        await gate.waitUntilEntered()

        household.activate(visitor)
        gate.release()
        await drain.value

        #expect(drain.isCancelled)
        #expect(household.activeProfile === visitor)
        #expect(!played)
        #expect(inbox.lastConfirmation == nil)
    }

    @Test("a sealed play that waited in the queue never starts playback")
    func test_companion_stalePlayIgnored() async throws {
        let body = try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 600)
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let inbox = makeInbox(http: http, now: { Self.now })
        var played = false
        await inbox.drain(keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
                          playbackOnly: ["abc123def456"],
                          addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()),
                          onPlay: { _ in played = true; return true })
        #expect(!played)
        #expect(inbox.lastConfirmation?.contains("Ignored an old") == true)
    }

    @Test("a tmdbKey push routes to the key handler + confirms")
    func test_companion_tmdbKeyApplied() async {
        let body = #"{"messages":[{"type":"tmdbKey","key":"USERKEY"}]}"#
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: http)

        var receivedKey: String?
        await inbox.drain(keys: ["abc123def456"], addonStore: addonStore, library: library,
                          allowsHouseholdKeys: { true }, onTMDBKey: { receivedKey = $0 })

        #expect(receivedKey == "USERKEY")
        #expect(inbox.lastConfirmation?.contains("Keys synced") == true)
    }

    @Test("a key push is refused while a restricted profile is active, and says so")
    func test_companion_keysRefusedOutsideOwner() async {
        let body = #"{"messages":[{"type":"tmdbKey","key":"USERKEY"},{"type":"apiKey","service":"omdb","key":"OMDBKEY"}]}"#
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let inbox = makeInbox(http: http)
        var applied: [String] = []

        await inbox.drain(keys: ["abc123def456"],
                          addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()),
                          allowsHouseholdKeys: { false },
                          onTMDBKey: { applied.append($0) }, onAPIKey: { applied.append($1) })

        #expect(applied.isEmpty, "Kid and Visitor must not replace household credentials")
        #expect(inbox.lastConfirmation?.contains("not applied") == true)
    }

    @Test("a key push is refused unless the caller opts in")
    func test_companion_keysRefusedByDefault() async {
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200,
                                            body: #"{"messages":[{"type":"tmdbKey","key":"USERKEY"}]}"#)])
        let inbox = makeInbox(http: http)
        var received: String?
        await inbox.drain(keys: ["abc123def456"],
                          addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()), onTMDBKey: { received = $0 })
        #expect(received == nil)
    }

    @Test("an apiKey push routes to the apiKey handler (service + key)")
    func test_companion_apiKeyRoutes() async {
        let body = #"{"messages":[{"type":"apiKey","service":"omdb","key":"OMDBKEY"}]}"#
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let inbox = makeInbox(http: http)

        var received: (String, String)?
        await inbox.drain(keys: ["abc123def456"], addonStore: addonStore, library: LibraryModel(store: InMemoryLibraryStore()),
                          allowsHouseholdKeys: { true }, onAPIKey: { received = ($0, $1) })
        #expect(received?.0 == "omdb")
        #expect(received?.1 == "OMDBKEY")
    }

    @Test("no linked device → drain is a no-op")
    func test_companion_drainNoKey() async {
        let http = RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200,
                                            body: #"{"messages":[{"type":"addon","manifestUrl":"https://a/manifest.json"}]}"#)])
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: http)

        await inbox.drain(keys: [], addonStore: addonStore, library: library)

        #expect(addonStore.manifestURLs.isEmpty)
        #expect(inbox.lastConfirmation == nil)
    }

    // MARK: multiple linked devices (COMP-09)

    @Test("drains every linked device's inbox")
    func test_companion_drainsAllDevices() async {
        // Two devices' inboxes: keyed by inboxKey in the query string, each returns a distinct addon.
        struct KeyedHTTP: HTTPClient {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (inboxDrainAnswer(request) { key in
                    let host = key.contains("key1") ? "one.example" : "two.example"
                    return #"{"messages":[{"type":"addon","manifestUrl":"https://\#(host)/manifest.json"}]}"#
                }, resp)
            }
        }
        let addonStore = AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let inbox = makeInbox(http: KeyedHTTP())

        await inbox.drain(keys: ["key1aaaa", "key2bbbb"], addonStore: addonStore, library: library)

        #expect(addonStore.pending.contains(URL(string: "https://one.example/manifest.json")!))
        #expect(addonStore.pending.contains(URL(string: "https://two.example/manifest.json")!))
    }

    @Test("a device naming itself renames its own link, quietly")
    func test_companion_deviceNamesItself() async {
        struct KeyedHTTP: HTTPClient {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (inboxDrainAnswer(request) { key in
                    key == "key1aaaa" ? #"{"messages":[{"type":"device","name":"Mac · Chrome"}]}"# : #"{"messages":[]}"#
                }, resp)
            }
        }
        let links = CompanionLinks(store: InMemorySecureStore())
        links.add(inboxKey: "key1aaaa")
        links.add(inboxKey: "key2bbbb", name: "iPhone · Safari")
        let inbox = makeInbox(http: KeyedHTTP())

        await inbox.drain(keys: links.inboxKeys, addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
                          library: LibraryModel(store: InMemoryLibraryStore()),
                          onDevice: { links.identify($0, name: $1, deviceID: $2) })

        #expect(links.devices.map(\.name) == ["Mac · Chrome", "iPhone · Safari"])
        #expect(inbox.lastConfirmation == nil)
        #expect(LinkPhoneView.symbol(for: "Mac · Chrome") == "laptopcomputer")
    }

    @Test("CompanionLinks adds, dedupes, and removes devices")
    func test_companionLinks_addRemove() {
        let links = CompanionLinks(store: InMemorySecureStore(), now: { Date(timeIntervalSince1970: 1_000) })
        #expect(!links.isLinked)
        links.add(inboxKey: "aaaa1111")
        links.add(inboxKey: "aaaa1111")   // dedupe
        links.add(inboxKey: "bbbb2222")
        #expect(links.inboxKeys == ["aaaa1111", "bbbb2222"])
        links.remove("aaaa1111")
        #expect(links.inboxKeys == ["bbbb2222"])
        #expect(links.isLinked)
    }

    @Test("a linked device keeps the name it gave, and a device list from before names decodes")
    func test_companionLinks_deviceNames() {
        let store = InMemorySecureStore()
        CompanionLinks(store: store).add(inboxKey: "dddd4444", name: "Mac")
        #expect(CompanionLinks(store: store).devices.map(\.name) == ["Mac"])
        let old = InMemorySecureStore([.companionInboxKey: #"[{"inboxKey":"eeee5555","linkedAt":0}]"#])
        #expect(CompanionLinks(store: old).devices.map(\.name) == [nil])
        #expect(LinkPhoneView.symbol(for: "Mac") == "laptopcomputer")
        #expect(LinkPhoneView.symbol(for: "iPad") == "ipad")
        #expect(LinkPhoneView.symbol(for: nil) == "iphone")
    }

    @Test("CompanionLinks persists across instances (Keychain) and migrates a legacy single key")
    func test_companionLinks_persistAndMigrate() {
        let store = InMemorySecureStore()
        let links = CompanionLinks(store: store)
        links.add(inboxKey: "cccc3333")
        // A second instance reading the same store sees the device.
        #expect(CompanionLinks(store: store).inboxKeys == ["cccc3333"])
        // A legacy raw single key (pre-multi-device) migrates to one device.
        let legacy = InMemorySecureStore([.companionInboxKey: "deadbeefcafe1234"])
        #expect(CompanionLinks(store: legacy).inboxKeys == ["deadbeefcafe1234"])
    }

    // MARK: play results (den-spec play-results-v1)

    /// What a TV sent den-edge about the requests it took, opened as their requester opens them.
    @MainActor
    private final class PlayResultLog {
        private var pending: [(address: String, sealed: String)] = []
        lazy var results = PlayResults(post: { [self] address, sealed in await record(address, sealed) },
                                       now: { CompanionTests.now })

        private func record(_ address: String, _ sealed: String) { pending.append((address, sealed)) }

        /// Wait for each request's posts to land, then open them under the request id they name.
        func opened(for ids: [String]) async -> [String: [PlayResult]] {
            var byID: [String: [PlayResult]] = [:]
            for id in ids {
                await results.reporter(for: id)?.delivered()
                let address = PlayResultCodec.address(forRequest: id)
                byID[id] = pending.filter { $0.address == address }
                    .compactMap { PlayResultCodec.open($0.sealed, forRequest: id) }
            }
            return byID
        }
    }

    private static let requestID = "00112233445566778899aabbccddeeff"

    private func drainPlay(_ body: String, results: PlayResults, blocks: Bool = false,
                           router: Router = Router(), resolves: Bool = true) async {
        let inbox = makeInbox(http: RouteHTTP(routes: [Route(match: "/inbox/drain", status: 200, body: body)]),
                              now: { Self.now })
        let profile = companionSession(.existingOwner)
        let household = HouseholdModel(activeProfile: profile)   // makes the profile's runtime fence current
        defer { withExtendedLifetime(household) {} }
        let admission = CompanionPlaybackAdmission(
            fence: profile.runtime.fence, router: router, allowed: { true },
            parentalBlocks: { _ in blocks },
            resolve: { push in
                resolves ? PlayRoute(candidates: [URL(string: "https://media.example/movie.mp4")!],
                                     title: push.title, mediaID: push.identifier) : nil
            }, results: results)
        await inbox.drain(
            keys: ["abc123def456"], sealKeys: ["abc123def456": Self.playbackLinkKey],
            playbackOnly: ["abc123def456"],
            addonStore: AddonStore(defaults: UserDefaults(suiteName: "companion-test-\(UUID())")!),
            library: profile.library, canApply: { admission.isCurrent },
            allowsPlayback: { admission.acceptsPlayback }, onBlockedPlay: { admission.blocked($0) },
            onPlay: { await admission.play($0) }, blocksPlay: { await admission.blocks($0) }, results: results)
    }

    @Test("an admitted play says preparing, and its player is handed the request's reporter for playing")
    func test_playResults_admittedPlayPrepares() async throws {
        let log = PlayResultLog()
        let router = Router()
        await drainPlay(try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5), results: log.results,
                            router: router)
        let sent = await log.opened(for: [Self.requestID])
        #expect(sent[Self.requestID]?.map(\.state) == [.preparing], "a presented route is not a playing player")
        let route = try #require(router.playRoute)
        #expect(route.results === log.results.reporter(for: Self.requestID))
        route.results?.playing()
        #expect(await log.opened(for: [Self.requestID])[Self.requestID]?.map(\.state) == [.preparing, .playing])
    }

    @Test("a stale, over-the-limit or sourceless play says why it will not play")
    func test_playResults_refusals() async throws {
        let stale = PlayResultLog()
        await drainPlay(try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 600), results: stale.results)
        let staleSent = await stale.opened(for: [Self.requestID])[Self.requestID]
        #expect(staleSent?.map(\.state) == [.failed] && staleSent?.first?.reason == .expired)

        let blocked = PlayResultLog()
        await drainPlay(try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5), results: blocked.results,
                            blocks: true)
        let blockedSent = await blocked.opened(for: [Self.requestID])[Self.requestID]
        #expect(blockedSent?.map(\.state) == [.failed] && blockedSent?.first?.reason == .notAllowed)

        let sourceless = PlayResultLog()
        let router = Router()
        await drainPlay(try playBody(title: "Dune", tmdbId: 693134, secondsAgo: 5), results: sourceless.results,
                            router: router, resolves: false)
        let sourcelessSent = await sourceless.opened(for: [Self.requestID])[Self.requestID]
        #expect(sourcelessSent?.map(\.state) == [.preparing, .failed])
        #expect(sourcelessSent?.last?.reason == .noSource)
        #expect(router.playRoute == nil)
    }

    @Test("a newer fresh play in the same drain replaces an older one before it starts")
    func test_playResults_newerPlaySupersedes() async throws {
        let older = "00000000000000000000000000000001", newer = "00000000000000000000000000000002"
        let message = #"{"type":"play","tmdbId":693134,"mediaType":"movie","title":"Dune"}"#
        let entries = try [(older, 20.0), (newer, 5.0)].map { id, secondsAgo in
            try sealedEntry(message, linkKey: Self.playbackLinkKey, secondsAgo: secondsAgo, id: id)
        }
        let log = PlayResultLog()
        let router = Router()
        await drainPlay(#"{"messages":[\#(entries.joined(separator: ","))]}"#, results: log.results,
                            router: router)
        let sent = await log.opened(for: [older, newer])
        #expect(sent[older]?.map(\.state) == [.failed] && sent[older]?.first?.reason == .superseded)
        #expect(sent[newer]?.map(\.state) == [.preparing])
        #expect(router.playRoute?.results === log.results.reporter(for: newer), "only the newer play was started")
    }
}

private extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count - 1, by: 2).compactMap { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)
        })
    }

    init?(base64url: String) {
        let base64 = base64url.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

private extension String {
    /// Standard base64, as unpadded base64url.
    var base64url: String {
        replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
