import Foundation

public enum HearthReadClientError: Error, Equatable, Sendable {
    case updateRequired(minimumClientVersion: Int?, minimumLibraryWire: Int?)
    case blockedByPolicy
    case refused(status: Int, code: String)
    case malformedResponse
    case transport
}

/// Provider-neutral Hearth read-resources client (`read-resources-v1`).
///
/// Discovers configured addon catalogs, extras, metadata, videos, neutral sources, and subtitles
/// using namespaced `content-identity-v1` identities without requiring TMDB mappings.
public struct HearthReadClient: Sendable {
    public static let contractVersion = 1
    public static let clientBuild = 1534
    public static let libraryWire = 6

    public struct Capabilities: Equatable, Sendable {
        public let minimumClientVersion: Int
        public let minimumLibraryWire: Int
        public let readResources: Int
    }

    public let baseURL: URL
    public let product: HearthPlaybackProduct
    public let context: HearthReadProjectionContext
    private let http: any HTTPClient
    private let clientVersion: Int

    public init(
        http: any HTTPClient,
        baseURL: URL,
        product: HearthPlaybackProduct,
        context: HearthReadProjectionContext,
        clientVersion: Int = HearthReadClient.clientBuild
    ) {
        self.http = http
        self.baseURL = baseURL
        self.product = product
        self.context = context
        self.clientVersion = clientVersion
    }

    /// Extracts `/den/<config>` bases from configured manifest URLs (skipping `/den/~...` routes).
    public static func readBases(_ manifests: [URL]) -> [URL] {
        var seen = Set<URL>()
        return manifests.compactMap { url in
            let parts = url.pathComponents.filter { $0 != "/" }
            guard parts.count == 3, parts[0] == "den", !parts[1].hasPrefix("~"),
                  parts[2] == "manifest.json" else { return nil }
            let base = url.deletingLastPathComponent()
            return seen.insert(base).inserted ? base : nil
        }
    }

    public func capabilities() async throws -> Capabilities {
        let (data, _) = try await send(path: "capabilities", method: "GET", body: nil)
        guard let wire = try? JSONDecoder().decode(ReadCapabilitiesWire.self, from: data),
              wire.v == 1, wire.readResources == 1,
              wire.minimumClientVersion > 0, wire.minimumLibraryWire > 0 else {
            throw HearthReadClientError.malformedResponse
        }
        guard wire.minimumClientVersion <= clientVersion,
              wire.minimumLibraryWire <= Self.libraryWire else {
            throw HearthReadClientError.updateRequired(
                minimumClientVersion: wire.minimumClientVersion,
                minimumLibraryWire: wire.minimumLibraryWire
            )
        }
        return Capabilities(
            minimumClientVersion: wire.minimumClientVersion,
            minimumLibraryWire: wire.minimumLibraryWire,
            readResources: wire.readResources
        )
    }

    public func addons() async throws -> [HearthReadAddon] {
        let (data, _) = try await sendOperation("addons", request: EmptyReadObject())
        guard let wire = try? JSONDecoder().decode(ReadAddonsResponseWire.self, from: data) else {
            throw HearthReadClientError.malformedResponse
        }
        return wire.addons.compactMap { $0.value() }
    }

    public func catalog(
        authority: String,
        catalog: HearthReadCatalog,
        arguments: [String: HearthReadArgumentValue] = [:]
    ) async throws -> [HearthReadCatalogItem] {
        guard AddonContentIdentity.isValidAddonAuthority(authority) else {
            throw HearthReadClientError.malformedResponse
        }
        let body = ReadCatalogRequestWire(
            authority: authority, catalogId: catalog.catalogID, type: catalog.type,
            arguments: arguments.mapValues(ReadArgumentWire.init)
        )
        let (data, responseURL) = try await sendOperation("catalog", request: body)
        guard let wire = try? JSONDecoder().decode(ReadCatalogResponseWire.self, from: data) else {
            throw HearthReadClientError.malformedResponse
        }
        let origin = responseURL ?? baseURL
        let gate = context.policyGate
        return wire.items.compactMap { item in
            guard let parsed = item.value(relativeTo: origin),
                  parsed.identity.isAddonOwned,
                  gate.allows(identity: parsed.identity, minimumAge: parsed.minimumAge) else { return nil }
            return parsed
        }
    }

    public func metadata(identity: AddonContentIdentity) async throws -> HearthReadMetadata {
        guard identity.isAddonOwned else { throw HearthReadClientError.malformedResponse }
        let body = ReadMetadataRequestWire(
            authority: identity.namespace,
            content: identity,
            locator: ReadLocatorWire(addon: identity.namespace, type: identity.type, id: identity.id),
            arguments: [:]
        )
        let (data, responseURL) = try await sendOperation("metadata", request: body)
        guard let wire = try? JSONDecoder().decode(ReadMetadataWire.self, from: data),
              let parsed = wire.value(relativeTo: responseURL ?? baseURL),
              parsed.identity == identity else {
            throw HearthReadClientError.malformedResponse
        }
        guard context.policyGate.allows(identity: parsed.identity, minimumAge: parsed.minimumAge) else {
            throw HearthReadClientError.blockedByPolicy
        }
        return parsed
    }

    public func sources(video: AddonVideoIdentity) async throws -> HearthReadSourceAnswer {
        guard video.isValid, video.content.isAddonOwned else { throw HearthReadClientError.malformedResponse }
        let body = ReadVideoResourceRequestWire(
            authority: video.content.namespace,
            content: video.content,
            video: video,
            locator: ReadLocatorWire(addon: video.content.namespace, type: video.content.type, id: video.id),
            arguments: [:]
        )
        let (data, responseURL) = try await sendOperation("sources", request: body)
        guard let wire = try? JSONDecoder().decode(ReadSourceAnswerWire.self, from: data) else {
            throw HearthReadClientError.malformedResponse
        }
        return wire.value(relativeTo: responseURL ?? baseURL)
    }

    public func subtitles(video: AddonVideoIdentity) async throws -> [HearthReadSubtitleTrack] {
        guard video.isValid, video.content.isAddonOwned else { throw HearthReadClientError.malformedResponse }
        let body = ReadVideoResourceRequestWire(
            authority: video.content.namespace,
            content: video.content,
            video: video,
            locator: ReadLocatorWire(addon: video.content.namespace, type: video.content.type, id: video.id),
            arguments: [:]
        )
        let (data, responseURL) = try await sendOperation("subtitles", request: body)
        guard let wire = try? JSONDecoder().decode(ReadSubtitleAnswerWire.self, from: data) else {
            throw HearthReadClientError.malformedResponse
        }
        let origin = responseURL ?? baseURL
        return wire.tracks.compactMap { $0.value(relativeTo: origin) }
    }

    private func sendOperation<Body: Encodable>(
        _ operation: String,
        request body: Body
    ) async throws -> (Data, URL?) {
        let encoded = try JSONEncoder().encode(
            ReadOperationEnvelope(projectionContext: context, request: body)
        )
        return try await send(path: operation, method: "POST", body: encoded)
    }

    private func send(path: String, method: String, body: Data?) async throws -> (Data, URL?) {
        let url = baseURL.appendingPathComponent("read").appendingPathComponent(path)
        guard AddonClient.acceptsAddonURL(url), clientVersion > 0 else {
            throw HearthReadClientError.malformedResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(Self.contractVersion), forHTTPHeaderField: "x-den-read-resources")
        request.setValue(product.rawValue, forHTTPHeaderField: "x-den-client")
        request.setValue(String(clientVersion), forHTTPHeaderField: "x-den-client-version")
        request.setValue(String(Self.libraryWire), forHTTPHeaderField: "x-den-library-wire")
        request.setValue(context.interfaceLocale, forHTTPHeaderField: "x-den-interface-locale")
        if method == "GET" { request.setValue("no-store", forHTTPHeaderField: "Cache-Control") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.boundedData(for: request, maxBytes: 4 * 1_024 * 1_024)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HearthReadClientError.transport
        }
        if response.statusCode == 426 {
            let upgrade = try? JSONDecoder().decode(ReadUpgradeWire.self, from: data)
            throw HearthReadClientError.updateRequired(
                minimumClientVersion: upgrade?.minimumClientVersion,
                minimumLibraryWire: upgrade?.minimumLibraryWire
            )
        }
        guard (200...299).contains(response.statusCode) else {
            let failure = try? JSONDecoder().decode(ReadErrorWire.self, from: data)
            let code = failure?.error ?? "read_\(response.statusCode)"
            if response.statusCode == 403, code == "blocked_by_policy" {
                throw HearthReadClientError.blockedByPolicy
            }
            throw HearthReadClientError.refused(status: response.statusCode, code: code)
        }
        return (data, response.url)
    }
}
