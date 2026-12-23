import Foundation

/// The one-time credential returned when a library member enrolls a household wake controller.
public struct WakeControllerEnrollment: Equatable, Sendable {
    /// The controller's public 16-byte identifier, lowercase hex.
    public let controller: String
    /// `<controller>.<secret>`; transfer it to the controller once and do not persist it on the TV.
    public let credential: String

    public init(controller: String, credential: String) {
        self.controller = controller
        self.credential = credential
    }
}

/// One TV a household wake controller has registered, as den-edge's `GET /wake/targets` lists it. `lane` is the TV's
/// assistant lane (`Pairing.assistantLane` of its play key), the only TV identity den-edge and the controller share.
public struct WakeTargetStatus: Equatable, Sendable {
    public let lane: String
    /// A controller holding a current lease can wake the receiver and launch Den on it.
    public let wakeable: Bool
    /// The TV drained its assistant lane in the last 40 s. den-edge asks the controller to wake only an offline TV.
    public let online: Bool

    public init(lane: String, wakeable: Bool, online: Bool) {
        self.lane = lane
        self.wakeable = wakeable
        self.online = online
    }
}

public enum WakeControllerClientError: Error, Equatable, Sendable {
    /// den-edge refused the request. The status preserves distinctions such as full (409) and throttled (429).
    case server(Int)
    /// A 201 answer did not carry the exact credential contract.
    case badResponse
}

/// The member-authenticated den-edge API used to enroll a local Hearth wake controller.
public struct WakeControllerClient: Sendable {
    static let memberHeader = "x-den-library-member"

    private let http: any HTTPClient
    private let baseURL: URL
    private let member: String

    public init(http: any HTTPClient, baseURL: URL, keys: LibraryWire.Keys) {
        self.http = http
        self.baseURL = baseURL
        member = "\(keys.id):\(keys.member)"
    }

    /// Enroll a controller for this library. The credential is returned only once by den-edge.
    public func enroll(name: String) async throws -> WakeControllerEnrollment {
        var request = URLRequest(url: baseURL.appending(path: "wake/controllers"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(member, forHTTPHeaderField: Self.memberHeader)
        request.httpBody = try JSONEncoder().encode(["name": name])

        let (data, response) = try await http.boundedData(for: request, maxBytes: 4 * 1024)
        guard response.statusCode == 201 else { throw WakeControllerClientError.server(response.statusCode) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["controller", "credential"],
              let controller = object["controller"] as? String,
              let credential = object["credential"] as? String,
              Self.valid(controller: controller, credential: credential)
        else { throw WakeControllerClientError.badResponse }
        return WakeControllerEnrollment(controller: controller, credential: credential)
    }

    /// The TVs this library's controllers have registered. A sender uses it before queueing a command for a TV that is
    /// not listening: den-edge turns that append into a wake only for a wakeable, offline lane.
    public func targets() async throws -> [WakeTargetStatus] {
        var request = URLRequest(url: baseURL.appending(path: "wake/targets"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.setValue(member, forHTTPHeaderField: Self.memberHeader)
        let (data, response) = try await http.boundedData(for: request, maxBytes: 32 * 1024)
        guard response.statusCode == 200 else { throw WakeControllerClientError.server(response.statusCode) }
        struct Listing: Decodable {
            struct Target: Decodable {
                let tv: String
                let wakeable: Bool
                let online: Bool
            }
            let targets: [Target]
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else {
            throw WakeControllerClientError.badResponse
        }
        return listing.targets.map { WakeTargetStatus(lane: $0.tv, wakeable: $0.wakeable, online: $0.online) }
    }

    private static func valid(controller: String, credential: String) -> Bool {
        guard controller.utf8.count == 32,
              controller.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
        else { return false }
        let parts = credential.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == Substring(controller) else { return false }
        let encoded = String(parts[1])
        guard encoded.utf8.count == 43, let secret = LibraryWire.fromBase64url(encoded), secret.count == 32 else {
            return false
        }
        return LibraryWire.base64url(secret) == encoded
    }
}
