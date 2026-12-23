import Foundation
import Testing
@testable import DenKit

@Suite("Hearth wake target")
struct WakeControllerTargetTests {
    @Test("registration carries public identifiers only")
    func registration() async throws {
        let http = MockHTTPClient().on("/den/CFG/wake/target", .status(204))
        let client = AddonClient(httpClient: http, baseURL: URL(string: "http://192.168.1.2:8090/den/CFG")!)
        let target = WakeControllerTarget(
            deviceId: "0123456789abcdef",
            name: "Living room",
            householdInbox: String(repeating: "a", count: 64),
            assistantLane: String(repeating: "b", count: 32),
            bundleId: "fi.oxy.den.TEAM"
        )

        #expect(await client.registerWakeTarget(target))
        let request = try #require(http.lastRequest)
        #expect(request.httpMethod == "PUT")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["v"] as? Int == 1)
        #expect(json["deviceId"] as? String == target.deviceId)
        #expect(json["householdInbox"] as? String == target.householdInbox)
        #expect(json["assistantLane"] as? String == target.assistantLane)
        #expect(json["bundleId"] as? String == "fi.oxy.den.TEAM")
        #expect(json["playKey"] == nil && json["inboxCredential"] == nil && json["sealed"] == nil)
    }

    @Test("an old or unreachable Hearth is a retryable refusal")
    func unsupported() async {
        let http = MockHTTPClient().setFallback(.status(404))
        let client = AddonClient(httpClient: http, baseURL: URL(string: "https://hearth.example/den/CFG")!)
        let target = WakeControllerTarget(deviceId: String(repeating: "0", count: 16), name: "TV",
                                          householdInbox: String(repeating: "a", count: 64),
                                          assistantLane: String(repeating: "b", count: 32),
                                          bundleId: "fi.oxy.den")
        #expect(await client.registerWakeTarget(target) == false)
    }
}
