import DenKit
import Foundation
import Testing

@MainActor
@Suite("Addon activity spec vectors (activity-events-v1)")
struct AddonActivityVectorTests {
    private static let addonA = "addon:11111111111111111111111111111111"
    private static let hearthBase = URL(string: "https://hearth.example/den/cfg")!

    private struct VectorIdentities {
        let content: AddonContentIdentity
        let video: AddonVideoIdentity
        let videoLocator: AddonActivityLocator
        let contentLocator: AddonActivityLocator
    }

    private func loadVectors() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("spec/vectors/activity-events-v1.json")
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func parseIdentities(from root: [String: Any]) throws -> VectorIdentities {
        let identityDict = try #require(root["identity"] as? [String: Any])
        let content = AddonContentIdentity(
            namespace: try #require(identityDict["namespace"] as? String),
            type: try #require(identityDict["type"] as? String),
            id: try #require(identityDict["id"] as? String)
        )
        let videoDict = try #require(root["video"] as? [String: Any])
        let video = AddonVideoIdentity(content: content, id: try #require(videoDict["id"] as? String))
        let locatorDict = try #require(root["locator"] as? [String: Any])
        let videoLocator = AddonActivityLocator(
            type: try #require(locatorDict["type"] as? String),
            contentId: try #require(locatorDict["contentId"] as? String),
            videoId: locatorDict["videoId"] as? String
        )
        let contentLocatorDict = try #require(root["contentLocator"] as? [String: Any])
        let contentLocator = AddonActivityLocator(
            type: try #require(contentLocatorDict["type"] as? String),
            contentId: try #require(contentLocatorDict["contentId"] as? String),
            videoId: nil
        )
        return VectorIdentities(
            content: content, video: video, videoLocator: videoLocator, contentLocator: contentLocator
        )
    }

    @Test("replays every mappingCase vector from spec/vectors/activity-events-v1.json")
    func replaysSpecMappingVectors() throws {
        let root = try loadVectors()
        let ids = try parseIdentities(from: root)
        let cases = try #require(root["mappingCases"] as? [[String: Any]])
        #expect(cases.count == 7)
        for item in cases {
            try verifyMappingCase(item, ids: ids)
        }
    }

    private func verifyMappingCase(_ item: [String: Any], ids: VectorIdentities) throws {
        let name = try #require(item["name"] as? String)
        let rawEvents: [[String: Any]] = if let single = item["event"] as? [String: Any] {
            [single]
        } else {
            try #require(item["events"] as? [[String: Any]])
        }
        let rawExpected: [[String: Any]] = if let single = item["expected"] as? [String: Any] {
            [single]
        } else {
            try #require(item["expected"] as? [[String: Any]])
        }
        #expect(rawEvents.count == rawExpected.count, "case \(name)")
        for (rawEvent, expected) in zip(rawEvents, rawExpected) {
            let rawKind = try #require(rawEvent["kind"] as? String)
            let kind = try #require(AddonActivityKind(rawValue: rawKind))
            let hasVideo = rawEvent["video"] != nil
            let state = (rawEvent["state"] as? String).flatMap(AddonActivityProgressState.init(rawValue:))
            let pos = (rawEvent["positionMillis"] as? NSNumber)?.uint64Value
            let dur = (rawEvent["durationMillis"] as? NSNumber)?.uint64Value
            let event = AddonActivityEvent(
                eventId: "vec-\(name)", profileId: "owner", addon: ids.content.namespace,
                kind: kind, occurredAt: 1_790_000_000_000,
                content: ids.content, video: hasVideo ? ids.video : nil,
                locator: hasVideo ? ids.videoLocator : ids.contentLocator,
                state: state, positionMillis: pos, durationMillis: dur, consentGeneration: 1
            )
            let mapped = try #require(StremioActivityRequest.map(event), "case \(name)")
            #expect(mapped.resource == (expected["resource"] as? String), "case \(name)")
            #expect(mapped.type == (expected["type"] as? String), "case \(name)")
            #expect(mapped.id == (expected["id"] as? String), "case \(name)")
            #expect(mapped.extra == (expected["extra"] as? [String: String]), "case \(name)")
        }
    }

    @Test("replays every cutoverCase vector from spec/vectors/activity-events-v1.json")
    func replaysSpecCutoverVectors() async throws {
        let root = try loadVectors()
        let cases = try #require(root["cutoverCases"] as? [[String: Any]])
        #expect(cases.count == 4)
        for item in cases {
            let req = try #require(item["request"] as? [String: Any])
            let productRaw = try #require(req["product"] as? String)
            let clientVersion = try #require(req["clientVersion"] as? Int)
            let contractVersion = try #require(req["contractVersion"] as? Int)
            let libraryWire = try #require(req["libraryWire"] as? Int)
            let expectedStatus = try #require(item["expected"] as? Int)
            guard let product = HearthPlaybackProduct(rawValue: productRaw) else { continue }

            let okBody = #"{"v":1,"addonActivity":1,"minimumClientVersion":1535,"minimumLibraryWire":6}"#
            let errBody = #"{"v":1,"addonActivity":1,"minimumClientVersion":1535,"minimumLibraryWire":6,"error":"update_required"}"#
            let stub = StubActivityHTTP(replies: [
                expectedStatus == 200 ? .json(200, okBody) : .json(426, errBody),
            ])
            let client = HearthActivityClient(
                http: stub, baseURL: Self.hearthBase, product: product,
                clientVersion: clientVersion, contractVersion: contractVersion, libraryWire: libraryWire
            )
            if expectedStatus == 200 {
                let caps = try await client.capabilities()
                #expect(caps.addonActivity == 1)
                #expect(caps.minimumClientVersion == 1535)
                #expect(caps.minimumLibraryWire == 6)
            } else {
                await #expect(throws: HearthActivityClientError.updateRequired(
                    minimumClientVersion: 1535, minimumLibraryWire: 6
                )) {
                    _ = try await client.capabilities()
                }
            }
            let headers = await stub.lastHeaders()
            #expect(headers["x-den-addon-activity"] == String(contractVersion))
            #expect(headers["x-den-client"] == product.rawValue)
            #expect(headers["x-den-client-version"] == String(clientVersion))
            #expect(headers["x-den-library-wire"] == String(libraryWire))
        }
    }

    @Test("replays every queueCase vector from spec/vectors/activity-events-v1.json")
    func replaysSpecQueueVectors() async throws {
        let root = try loadVectors()
        let cases = try #require(root["queueCases"] as? [[String: Any]])
        #expect(cases.count == 8)
        for item in cases {
            try await replayQueueCase(item)
        }
    }

    private func replayQueueCase(_ item: [String: Any]) async throws {
        let name = try #require(item["name"] as? String)
        let consent = try parseConsent(from: item)
        let results = try #require(item["results"] as? [String])
        let expectedCalls = try #require(item["expectedCalls"] as? [String])

        let connectivity = OnlineFlag(true)
        let httpReplies: [StubActivityHTTP.Reply] = results.compactMap { result in
            switch result {
            case "offline": nil
            case "timeout": .transportError
            case "ok": .json(202, #"{"v":1,"status":"queued"}"#)
            default: .json(400, #"{"error":"bad_event"}"#)
            }
        }
        let http = StubActivityHTTP(replies: httpReplies)
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { connectivity.isOnline }
        )
        service.applyConsent(consent)
        try enqueueVectorEvents(try #require(item["events"] as? [[String: Any]]), consent: consent, in: service)

        var clock: UInt64 = 3_000
        for result in results {
            if result == "offline" {
                connectivity.isOnline = false
                await service.drainOnce(now: clock)
                connectivity.isOnline = true
            } else {
                await service.drainOnce(now: clock)
                clock += 60_000
            }
        }
        let uploadedIDs = await http.uploadedEventIDs()
        #expect(uploadedIDs == expectedCalls, "vector '\(name)' expected \(expectedCalls), got \(uploadedIDs)")
    }

    private func parseConsent(from item: [String: Any]) throws -> AddonActivityConsent {
        let consentDict = try #require(item["consent"] as? [String: Any])
        let playerDict = try #require(consentDict["player"] as? [String: Any])
        let libraryDict = try #require(consentDict["library"] as? [String: Any])
        let profileID = (item["profileId"] as? String) ?? "owner"
        let addonID = (item["addon"] as? String) ?? Self.addonA
        return AddonActivityConsent(
            profileID: profileID, addon: addonID,
            player: AddonActivityScopeConsent(
                enabled: try #require(playerDict["enabled"] as? Bool),
                generation: (try #require(playerDict["generation"] as? NSNumber)).uint64Value,
                enabledAt: (try #require(playerDict["enabledAt"] as? NSNumber)).uint64Value
            ),
            library: AddonActivityScopeConsent(
                enabled: try #require(libraryDict["enabled"] as? Bool),
                generation: (try #require(libraryDict["generation"] as? NSNumber)).uint64Value,
                enabledAt: (try #require(libraryDict["enabledAt"] as? NSNumber)).uint64Value
            )
        )
    }

    private func enqueueVectorEvents(
        _ rawEvents: [[String: Any]], consent: AddonActivityConsent, in service: AddonActivityService
    ) throws {
        for raw in rawEvents {
            let rawKind = try #require(raw["kind"] as? String)
            let kind = try #require(AddonActivityKind(rawValue: rawKind))
            let evProfile = try #require(raw["profileId"] as? String)
            let evAddon = try #require(raw["addon"] as? String)
            let evID = try #require(raw["eventId"] as? String)
            let occurredAt = (try #require(raw["occurredAt"] as? NSNumber)).uint64Value
            let gen = (try #require(raw["consentGeneration"] as? NSNumber)).uint64Value
            let origin = (raw["origin"] as? Bool) ?? true
            let policyAllowed = (raw["policyAllowed"] as? Bool) ?? true
            let evContent = AddonContentIdentity(namespace: evAddon, type: "series", id: "stock:shared")
            let evVideo = AddonVideoIdentity(content: evContent, id: "stock:shared:s1e2")
            let isPlayer = kind.scope == .player
            // Enqueue under the vector's stamped generation, then reconcile to the final consent so
            // stale-generation pruning is exercised directly by the service.
            if gen > 0, gen != consent.scope(kind.scope).generation {
                var seeded = consent
                seeded.setScope(kind.scope, to: .init(enabled: true, generation: gen, enabledAt: 0))
                service.applyConsent(seeded)
            }
            service.capture(
                profileID: evProfile, policyAllowed: policyAllowed,
                kind: kind, content: evContent,
                video: isPlayer ? evVideo : nil,
                locator: isPlayer ? .addonVideo(evVideo) : .addonContent(evContent),
                state: kind == .progress ? .paused : nil,
                positionMillis: isPlayer ? 1200 : nil,
                durationMillis: isPlayer ? 2_400_000 : nil,
                eventID: evID, occurredAt: occurredAt, origin: origin
            )
            service.applyConsent(consent)
        }
    }
}
