import Foundation

public enum HearthActivityClientError: Error, Equatable, Sendable {
    case updateRequired(minimumClientVersion: Int?, minimumLibraryWire: Int?)
    case retryable(status: Int?)
    case terminal(status: Int, code: String)
    case malformedResponse
}

/// HTTP transport client for Hearth's `activity-events-v1` ingress (`oxyc/den-hearth#319`).
public struct HearthActivityClient: Sendable {
    public static let contractVersion = 1
    public static let clientBuild = 1535
    public static let libraryWire = 6

    public struct Capabilities: Equatable, Sendable {
        public let addonActivity: Int
        public let minimumClientVersion: Int
        public let minimumLibraryWire: Int
    }

    public enum UploadOutcome: Equatable, Sendable {
        case queued
        case duplicate
        case settled(reason: String?)
    }

    public let baseURL: URL
    public let product: HearthPlaybackProduct
    private let http: any HTTPClient
    private let clientVersion: Int
    private let contractVersion: Int
    private let libraryWire: Int

    public init(
        http: any HTTPClient,
        baseURL: URL,
        product: HearthPlaybackProduct,
        clientVersion: Int = HearthActivityClient.clientBuild,
        contractVersion: Int = HearthActivityClient.contractVersion,
        libraryWire: Int = HearthActivityClient.libraryWire
    ) {
        self.http = http
        self.baseURL = baseURL
        self.product = product
        self.clientVersion = clientVersion
        self.contractVersion = contractVersion
        self.libraryWire = libraryWire
    }

    public func capabilities() async throws -> Capabilities {
        let data = try await send(path: "capabilities", method: "GET", body: nil)
        guard let wire = try? JSONDecoder().decode(ActivityCapabilitiesWire.self, from: data),
              wire.v == 1, wire.addonActivity == 1,
              wire.minimumClientVersion > 0, wire.minimumLibraryWire > 0 else {
            throw HearthActivityClientError.malformedResponse
        }
        guard wire.minimumClientVersion <= clientVersion, wire.minimumLibraryWire <= libraryWire else {
            throw HearthActivityClientError.updateRequired(
                minimumClientVersion: wire.minimumClientVersion,
                minimumLibraryWire: wire.minimumLibraryWire
            )
        }
        return Capabilities(
            addonActivity: wire.addonActivity,
            minimumClientVersion: wire.minimumClientVersion,
            minimumLibraryWire: wire.minimumLibraryWire
        )
    }

    public func listSettings(profileID: String) async throws -> [AddonActivityConsent] {
        let encoded = try JSONEncoder().encode(ActivitySettingsListRequestWire(profileId: profileID))
        let data = try await send(path: "settings", method: "POST", body: encoded)
        guard let wire = try? JSONDecoder().decode(ActivitySettingsListResponseWire.self, from: data),
              wire.v == 1, wire.profileId == profileID else {
            throw HearthActivityClientError.malformedResponse
        }
        return wire.settings.map { entry in
            AddonActivityConsent(
                profileID: wire.profileId, addon: entry.addon,
                player: entry.player, library: entry.library
            )
        }
    }

    public func setConsent(
        profileID: String,
        addon: String,
        scope: AddonActivityScope,
        enabled: Bool
    ) async throws -> AddonActivityConsent {
        let request = ActivitySettingsUpdateRequestWire(
            profileId: profileID, addon: addon, scope: scope, enabled: enabled
        )
        let encoded = try JSONEncoder().encode(request)
        let data = try await send(path: "settings", method: "POST", body: encoded)
        guard let wire = try? JSONDecoder().decode(ActivitySettingsUpdateResponseWire.self, from: data),
              wire.v == 1, wire.profileId == profileID, wire.addon == addon else {
            throw HearthActivityClientError.malformedResponse
        }
        return AddonActivityConsent(
            profileID: wire.profileId, addon: wire.addon,
            player: wire.player, library: wire.library
        )
    }

    public func upload(_ event: AddonActivityEvent) async throws -> UploadOutcome {
        let encoded = try JSONEncoder().encode(event)
        let data = try await send(path: "events", method: "POST", body: encoded)
        guard let wire = try? JSONDecoder().decode(ActivityEventResponseWire.self, from: data),
              wire.v == 1 else {
            throw HearthActivityClientError.malformedResponse
        }
        switch wire.status {
        case "queued": return .queued
        case "duplicate": return .duplicate
        case "settled": return .settled(reason: wire.reason)
        default: throw HearthActivityClientError.malformedResponse
        }
    }

    private func send(path: String, method: String, body: Data?) async throws -> Data {
        let url = baseURL.appendingPathComponent("activity").appendingPathComponent(path)
        guard AddonClient.acceptsAddonURL(url), clientVersion > 0 else {
            throw HearthActivityClientError.malformedResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(contractVersion), forHTTPHeaderField: "x-den-addon-activity")
        request.setValue(product.rawValue, forHTTPHeaderField: "x-den-client")
        request.setValue(String(clientVersion), forHTTPHeaderField: "x-den-client-version")
        request.setValue(String(libraryWire), forHTTPHeaderField: "x-den-library-wire")
        if method == "GET" { request.setValue("no-store", forHTTPHeaderField: "Cache-Control") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.boundedData(for: request, maxBytes: 512 * 1024)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HearthActivityClientError.retryable(status: nil)
        }
        if response.statusCode == 426 {
            let upgrade = try? JSONDecoder().decode(ActivityUpgradeWire.self, from: data)
            throw HearthActivityClientError.updateRequired(
                minimumClientVersion: upgrade?.minimumClientVersion,
                minimumLibraryWire: upgrade?.minimumLibraryWire
            )
        }
        if response.statusCode == 408 || response.statusCode == 429 || (500...599).contains(response.statusCode) {
            throw HearthActivityClientError.retryable(status: response.statusCode)
        }
        guard (200...299).contains(response.statusCode) else {
            let failure = try? JSONDecoder().decode(ActivityErrorWire.self, from: data)
            throw HearthActivityClientError.terminal(
                status: response.statusCode,
                code: failure?.error ?? "activity_\(response.statusCode)"
            )
        }
        return data
    }
}

private struct ActivityCapabilitiesWire: Decodable {
    let v: Int
    let addonActivity: Int
    let minimumClientVersion: Int
    let minimumLibraryWire: Int
}

private struct ActivityUpgradeWire: Decodable {
    let minimumClientVersion: Int?
    let minimumLibraryWire: Int?
}

private struct ActivityErrorWire: Decodable {
    let error: String
}

private struct ActivitySettingsListRequestWire: Encodable {
    let profileId: String
}

private struct ActivitySettingsEntryWire: Decodable {
    let addon: String
    let player: AddonActivityScopeConsent
    let library: AddonActivityScopeConsent
}

private struct ActivitySettingsListResponseWire: Decodable {
    let v: Int
    let profileId: String
    let settings: [ActivitySettingsEntryWire]
}

private struct ActivitySettingsUpdateRequestWire: Encodable {
    let profileId: String
    let addon: String
    let scope: AddonActivityScope
    let enabled: Bool
}

private struct ActivitySettingsUpdateResponseWire: Decodable {
    let v: Int
    let profileId: String
    let addon: String
    let player: AddonActivityScopeConsent
    let library: AddonActivityScopeConsent
}

private struct ActivityEventResponseWire: Decodable {
    let v: Int
    let eventId: String?
    let status: String
    let reason: String?
}
