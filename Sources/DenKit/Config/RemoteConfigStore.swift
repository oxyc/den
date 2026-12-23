import Foundation

/// The last remote config den-edge answered, kept on disk so a launch can apply it before the network answers.
/// Only a decoded 2xx answer is ever saved (`ConfigModel.refresh`), so what is read back is a config the service
/// once expressed, never a fallback.
public struct RemoteConfigStore: Sendable {
    private let url: URL

    public init(url: URL) { self.url = url }

    /// In Caches: the Apple TV refuses Application Support, and a purged cache only costs the next launch the wait.
    public static func caches() -> RemoteConfigStore? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            .map { RemoteConfigStore(url: $0.appendingPathComponent("den-remote-config.json")) }
    }

    public func load() -> RemoteConfig? {
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let minimum = SemanticVersion(saved.minSupportedVersion) else { return nil }
        return RemoteConfig(
            minSupportedVersion: minimum, recommendedVersion: saved.recommendedVersion.flatMap(SemanticVersion.init),
            features: saved.features,
            notice: saved.notice.map { ConfigNotice(message: $0.message, level: $0.level) })
    }

    public func save(_ config: RemoteConfig) {
        let saved = Saved(
            minSupportedVersion: config.minSupportedVersion.description,
            recommendedVersion: config.recommendedVersion?.description, features: config.features,
            notice: config.notice.map { Saved.Notice(message: $0.message, level: $0.level) })
        do {
            try JSONEncoder().encode(saved).write(to: url, options: .atomic)
        } catch {
            DenLog.shared.warning(.config, "config save failed (\(DenLog.errorClass(error)))")
        }
    }

    private struct Saved: Codable {
        let minSupportedVersion: String
        let recommendedVersion: String?
        let features: [String: Bool]
        let notice: Notice?
        struct Notice: Codable { let message: String; let level: String }
    }
}
