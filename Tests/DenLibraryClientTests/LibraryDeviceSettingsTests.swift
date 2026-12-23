import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Shared companion device settings")
struct LibraryDeviceSettingsTests {
    private let mobile = "0011223344556677"
    private let television = "8899aabbccddeeff"

    @Test("iOS publishes a compatible heartbeat without TV capabilities")
    func mobileHeartbeat() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: " Alex’s iPhone ", now: { now })
        await settings.apply(["devices": [
            "\(mobile).play": .string(Pairing.newPlayKey()),
            "\(mobile).control": .int(1),
            "\(mobile).pending": .stringArray(["https://token.example/manifest.json?secret=yes"]),
        ]])

        let values = await settings.settings()["devices"] ?? [:]
        #expect(values["\(mobile).name"] == .some(.string("Alex’s iPhone")))
        #expect(values["\(mobile).kind"] == .some(.string("browser")))
        #expect(values["\(mobile).seen"] == .some(.int(1_800_000_000_000)))
        #expect(values["\(mobile).format"] == .some(.int(LibraryDocument.format)))
        #expect(values["\(mobile).play"] == .some(nil))
        #expect(values["\(mobile).control"] == .some(nil))
        #expect(values["\(mobile).pending"] == .some(nil))
        #expect(!values.values.contains(.some(.stringArray(["https://token.example/manifest.json?secret=yes"]))))
    }

    @Test("live directory preserves another client's sensitive and future fields without persistence")
    func livePreservation() async {
        let play = Pairing.newPlayKey()
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPad")
        await settings.apply(["devices": [
            "\(television).name": .string("Samsung TV"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(play),
            "\(television).pending": .stringArray(["https://private.example/manifest.json?key=secret"]),
            "\(television).future-capability": .intArray([2, 3]),
        ]])

        let values = await settings.settings()["devices"] ?? [:]
        #expect(values["\(television).play"] == .some(.string(play)))
        #expect(values["\(television).pending"]
            == .some(.stringArray(["https://private.example/manifest.json?key=secret"])))
        #expect(values["\(television).future-capability"] == .some(.intArray([2, 3])))
        let projected = await settings.devices()
        #expect(projected.first(where: { $0.id == television })?.pendingCount == 1)
    }

    @Test("a later complete cursor snapshot fills fields missing from an early hydration")
    func repeatedHydration() async {
        let play = Pairing.newPlayKey()
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPhone")

        await settings.hydrateSettings([:])
        _ = await settings.settings()
        await settings.hydrateSettings(["devices": [
            "\(television).name": .string("LG TV"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(play),
        ]])

        let devices = await settings.devices()
        let targets = await settings.playTargetDevices()
        #expect(devices.contains(where: { $0.id == television && $0.name == "LG TV" }))
        #expect(targets.map(\.id) == [television])
    }

    @Test("play availability exposes only display-safe compatible TVs")
    func playAvailability() async {
        let other = "aabbccddeeff0011"
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPad")
        await settings.apply(["devices": [
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(Pairing.newPlayKey()),
            "\(other).name": .string("Browser"),
            "\(other).kind": .string("browser"),
            "\(other).play": .string(Pairing.newPlayKey()),
        ]])

        let targets = await settings.playTargetDevices()
        #expect(targets.map(\.id) == [television])
        #expect(targets.first?.name == "Living room")

        await settings.apply(["devices": ["\(television).play": .string("malformed")]])
        #expect(await settings.playTargetDevices().isEmpty)
    }

    @Test("transport prefers its awake writer and otherwise the sole listening TV")
    func transportListeningRoute() async {
        let den = Data(repeating: 0x11, count: 32)
        let bedroom = Data(repeating: 0x22, count: 32)
        let bedroomID = "8899aabbccddee00"
        let settings = await routingSettings([(television, den), (bedroomID, bedroom)])
        let edge = ListeningInboxEdge(states: [
            Pairing.linkCredential(den): .notListening,
            Pairing.linkCredential(bedroom): .listening,
        ])
        let result = await settings.sendTransport(transportPush, intendedTargetID: television,
                                                  using: InboxClient(http: edge, baseURL: edgeURL))

        #expect(result == .sent(targetID: bedroomID))
        #expect(await edge.appendedCredentials() == [Pairing.linkCredential(bedroom)])
    }

    @Test("transport refuses sleeping and ambiguous receivers")
    func transportRefusesUnsafeRoutes() async {
        let den = Data(repeating: 0x11, count: 32)
        let bedroom = Data(repeating: 0x22, count: 32)
        let kitchen = Data(repeating: 0x33, count: 32)
        let bedroomID = "8899aabbccddee00"
        let kitchenID = "8899aabbccddee11"
        let settings = await routingSettings([
            (television, den), (bedroomID, bedroom), (kitchenID, kitchen),
        ])
        let sleeping = ListeningInboxEdge(states: [
            Pairing.linkCredential(den): .notListening,
            Pairing.linkCredential(bedroom): .notListening,
            Pairing.linkCredential(kitchen): .notListening,
        ])
        #expect(await settings.sendTransport(transportPush, intendedTargetID: television,
                                             using: InboxClient(http: sleeping, baseURL: edgeURL))
            == .unreachable(targetID: television))
        #expect(await sleeping.appendedCredentials().isEmpty)

        // A wake controller for the exact writer's lane: the command is queued there, which is den-edge's wake trigger.
        let lane = Pairing.assistantLane(den)
        let waking = await settings.sendTransport(
            transportPush, intendedTargetID: television,
            using: InboxClient(http: sleeping, baseURL: edgeURL), wakeable: { $0 == lane }
        )
        guard case .waking(let targetID, _) = waking else {
            Issue.record("expected waking, got \(waking)")
            return
        }
        #expect(targetID == television)
        #expect(await sleeping.appendedCredentials() == [Pairing.linkCredential(den)])

        let ambiguous = ListeningInboxEdge(states: [
            Pairing.linkCredential(den): .notListening,
            Pairing.linkCredential(bedroom): .listening,
            Pairing.linkCredential(kitchen): .listening,
        ])
        #expect(await settings.sendTransport(transportPush, intendedTargetID: television,
                                             using: InboxClient(http: ambiguous, baseURL: edgeURL)) == .unavailable)
        #expect(await ambiguous.appendedCredentials().isEmpty)
    }

    @Test("transport retains the exact writer only when every listening probe is unsupported")
    func transportLegacyProbeFallback() async {
        let den = Data(repeating: 0x11, count: 32)
        let bedroom = Data(repeating: 0x22, count: 32)
        let settings = await routingSettings([(television, den), ("8899aabbccddee00", bedroom)])
        let edge = ListeningInboxEdge(states: [:])

        #expect(await settings.sendTransport(transportPush, intendedTargetID: television,
                                             using: InboxClient(http: edge, baseURL: edgeURL))
            == .sent(targetID: television))
        #expect(await edge.appendedCredentials() == [Pairing.linkCredential(den)])
    }

    @Test("a waking retry never moves from its exact writer")
    func transportWakingRetryStaysExact() async {
        let den = Data(repeating: 0x11, count: 32)
        let bedroom = Data(repeating: 0x22, count: 32)
        let settings = await routingSettings([(television, den), ("8899aabbccddee00", bedroom)])
        let edge = ListeningInboxEdge(states: [
            Pairing.linkCredential(den): .notListening,
            Pairing.linkCredential(bedroom): .notListening,
        ])
        let client = InboxClient(http: edge, baseURL: edgeURL)
        let initial = await settings.sendTransport(
            transportPush, intendedTargetID: television, using: client, wakeable: { _ in true }
        )
        guard case .waking(_, let receipt) = initial else {
            Issue.record("expected waking, got \(initial)")
            return
        }

        await edge.setStates([
            Pairing.linkCredential(den): .listening,
            Pairing.linkCredential(bedroom): .notListening,
        ])
        #expect(await settings.listeningState(for: receipt, using: client) == .listening)
        await edge.setStates([
            Pairing.linkCredential(den): .notListening,
            Pairing.linkCredential(bedroom): .listening,
        ])
        #expect(await settings.retryTransport(transportPush, for: receipt, using: client)
            == .sent(targetID: television))
        #expect(await edge.appendedCredentials() == [Pairing.linkCredential(den), Pairing.linkCredential(den)],
                "the one waking retry must remain on its exact writer after a liveness race")
    }

    @Test("tombstones and aliases converge across companion instances")
    func convergence() async {
        let legacy = "legacy-mobile-installation"
        let first = LibraryDeviceSettings(identity: .init(id: mobile, aliases: [legacy]), name: "iPhone")
        let secondID = "aabbccddeeff0011"
        let second = LibraryDeviceSettings(identity: .init(id: secondID), name: "iPad")

        await first.apply(["devices": [
            "\(legacy).name": .string("Old iPhone"),
            "\(legacy).future": .bool(true),
            "\(television).name": .string("LG TV"),
            "\(television).kind": .string("tv"),
            "\(television).future": .string("preserve me"),
        ]])
        await second.apply(await first.settings())
        await second.remove(television)
        await first.apply(await second.settings())

        let firstValues = await first.settings()["devices"] ?? [:]
        let secondValues = await second.settings()["devices"] ?? [:]
        #expect(firstValues["\(mobile).future"] == .some(.bool(true)))
        #expect(firstValues["\(legacy).future"] == .some(nil))
        for field in ["name", "kind", "seen", "pending", "format", "play", "control", "played"] {
            #expect(firstValues["\(television).\(field)"] == .some(nil))
        }
        #expect(firstValues["\(television).future"] == .some(nil))
        #expect(Set(await first.devices().map(\.id)) == [mobile, secondID])
        #expect(firstValues.filter { !$0.key.hasPrefix("\(legacy).") }
            == secondValues.filter { !$0.key.hasPrefix("\(legacy).") })
    }

    @Test("seen is stable for one day and future timestamps are repaired")
    func seenCadence() async {
        final class Clock: @unchecked Sendable {
            var value = Date(timeIntervalSince1970: 100)
        }
        let clock = Clock()
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPhone", now: { clock.value })
        let first = await settings.settings()["devices"]?["\(mobile).seen"]
        clock.value.addTimeInterval(LibraryDeviceSettings.seenInterval - 1)
        #expect(await settings.settings()["devices"]?["\(mobile).seen"] == first)
        clock.value.addTimeInterval(2)
        #expect(await settings.settings()["devices"]?["\(mobile).seen"] != first)

        await settings.apply(["devices": ["\(mobile).seen": .int(Int.max)]])
        #expect(await settings.settings()["devices"]?["\(mobile).seen"]
            == .some(.int(Int(clock.value.timeIntervalSince1970 * 1_000))))
        await settings.apply(["devices": ["\(mobile).seen": .int(Int.min)]])
        #expect(await settings.settings()["devices"]?["\(mobile).seen"]
            == .some(.int(Int(clock.value.timeIntervalSince1970 * 1_000))))
    }

    @Test("renaming immediately updates only the display-safe mobile heartbeat")
    func renameHeartbeat() async {
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPhone")
        #expect(await settings.rename("  Alex’s iPad  "))
        #expect(!(await settings.rename("Alex’s iPad")))

        let device = await settings.devices().first
        #expect(device?.id == mobile)
        #expect(device?.name == "Alex’s iPad")
        #expect(device?.kind == LibraryDeviceSettings.compatibleMobileKind)
        #expect(device?.controlVersion == nil)
        #expect(device?.pendingCount == 0)
    }

    @Test("shared presentation classifies compatibility heartbeats without changing wire kind")
    func presentation() {
        let devices = [
            LibraryDeviceDirectory.Device(id: mobile, name: "Alex’s iPhone", kind: "browser", seen: nil),
            LibraryDeviceDirectory.Device(id: television, name: "Living room", kind: "tv", seen: nil,
                                          controlVersion: 1),
            LibraryDeviceDirectory.Device(id: "aabbccddeeff0011", name: "iPad Pro", kind: "browser", seen: nil),
            LibraryDeviceDirectory.Device(id: "aabbccddeeff0022", name: "Mac · Safari", kind: "browser", seen: nil),
        ].map { LibraryDevicePresentation(device: $0, localDeviceID: mobile) }

        #expect(devices.map(\.category) == [.phone, .television, .tablet, .computer])
        #expect(devices[0].isCurrent)
        #expect(!devices[0].canRemove)
        #expect(devices[1].supportsPlaybackControl)
        #expect(devices[1].canRemove)
        #expect(devices[2].canRemove)
        #expect(devices[3].canRemove)
    }

    private var edgeURL: URL { URL(string: "https://edge.example")! }
    private var transportPush: PlaybackTransportPush {
        PlaybackTransportPush(action: .pause, tmdbId: 550, mediaType: .movie,
                              season: nil, episode: nil)
    }

    private func routingSettings(_ targets: [(String, Data)]) async -> LibraryDeviceSettings {
        let settings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPhone")
        var values = [String: ConfigValue?]()
        for (id, key) in targets {
            values["\(id).name"] = .string(id == television ? "Living room" : "Other TV")
            values["\(id).kind"] = .string("tv")
            values["\(id).play"] = .string(base64url(key))
            values["\(id).control"] = .int(1)
        }
        await settings.apply(["devices": values])
        return settings
    }

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private actor ListeningInboxEdge: HTTPClient {
    private var states: [String: InboxListeningState]
    private var appended: [String] = []

    init(states: [String: InboxListeningState]) { self.states = states }

    func appendedCredentials() -> [String] { appended }
    func setStates(_ states: [String: InboxListeningState]) { self.states = states }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://invalid")!
        let credential = request.value(forHTTPHeaderField: DenEdgeLink.header) ?? ""
        if url.path == "/inbox/listening" {
            switch states[credential] ?? .unavailable {
            case .listening:
                return answer(url, status: 200, body: #"{"listening":true}"#)
            case .notListening:
                return answer(url, status: 200, body: #"{"listening":false}"#)
            case .unavailable:
                return answer(url, status: 404, body: "{}")
            }
        }
        if url.path == "/inbox/append" {
            appended.append(credential)
            return answer(url, status: 200, body: #"{"ok":true}"#)
        }
        return answer(url, status: 404, body: "{}")
    }

    private func answer(_ url: URL, status: Int, body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                         headerFields: ["content-type": "application/json"])!)
    }
}
