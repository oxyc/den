import Foundation

/// Fetches `den-edge /config` (CC-09). `fetch()` preserves the launch fail-open
/// contract. Refresh owners use `fetchAvailable()` so an outage cannot be
/// mistaken for an explicit permissive response and lift an existing gate.
public final class RemoteConfigClient: Sendable {
    private let http: any HTTPClient
    private let baseURL: URL
    private let log: DenLog

    public init(httpClient: any HTTPClient, baseURL: URL, log: DenLog = .shared) {
        self.http = httpClient
        self.baseURL = baseURL
        self.log = log
    }

    public func fetch() async -> RemoteConfig {
        await fetchAvailable() ?? .permissiveDefault
    }

    /// Returns `nil` when transport, HTTP status or decoding prevents the service from expressing a config.
    /// Callers with an accepted config must retain it; only a decoded 2xx response has authority to replace it.
    public func fetchAvailable() async -> RemoteConfig? {
        let url = baseURL.appendingPathComponent("config")
        do {
            let (data, response) = try await http.data(for: URLRequest(url: url))
            guard (200...299).contains(response.statusCode) else {
                log.warning(.config, "config fetch HTTP \(response.statusCode) — retaining accepted config")
                return nil
            }
            return try Self.decode(data)
        } catch {
            log.warning(.config, "config fetch failed (\(DenLog.errorClass(error))) — retaining accepted config")
            return nil
        }
    }

    static func decode(_ data: Data) throws -> RemoteConfig {
        let dto = try JSONDecoder().decode(Wire.self, from: data)
        guard let minVersion = SemanticVersion(dto.minSupportedVersion) else {
            throw ConfigError.badVersion(dto.minSupportedVersion)
        }
        return RemoteConfig(
            minSupportedVersion: minVersion,
            recommendedVersion: dto.recommendedVersion.flatMap(SemanticVersion.init),
            features: dto.features ?? [:],
            notice: dto.notice.map { ConfigNotice(message: $0.message, level: $0.level ?? "info") })
    }

    enum ConfigError: Error, Equatable { case badVersion(String) }

    private struct Wire: Decodable {
        let minSupportedVersion: String
        let recommendedVersion: String?
        let features: [String: Bool]?
        let notice: NoticeWire?
        struct NoticeWire: Decodable { let message: String; let level: String? }
    }
}
