import Foundation

/// The public half of a TV/controller mapping. None of these values can drain or open a play queue.
public struct WakeControllerTarget: Codable, Equatable, Sendable {
    public let v = 1
    public let deviceId: String
    public let name: String
    public let householdInbox: String
    public let assistantLane: String
    public let bundleId: String

    public init(deviceId: String, name: String, householdInbox: String, assistantLane: String, bundleId: String) {
        self.deviceId = deviceId
        self.name = name
        self.householdInbox = householdInbox
        self.assistantLane = assistantLane
        self.bundleId = bundleId
    }

    private enum CodingKeys: String, CodingKey {
        case v, deviceId, name, householdInbox, assistantLane, bundleId
    }
}

extension AddonClient {
    /// Atomically replace this logical TV's mapping at the Hearth install which owns the authenticated config path.
    /// An old Hearth answers 404 and the caller simply tries again after the next foreground/sync.
    public func registerWakeTarget(_ target: WakeControllerTarget) async -> Bool {
        let url = baseURL.appendingPathComponent("wake/target")
        guard url.scheme == "https" || Self.isLocalHost(url) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(target)
            _ = try await send(request, maxBytes: 4 * 1024)
            return true
        } catch {
            DenLog.shared.info(.addon, "\(address) wake target not registered: \(DenLog.errorClass(error))")
            return false
        }
    }
}
