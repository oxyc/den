import Foundation
import Synchronization

/// The Hearth base URLs whose playback-sessions capabilities have answered as compatible. Hearth still refuses an
/// outdated client with 426 on every playback request, so the update gate does not rest on asking again before each
/// session start; asking once per host saves that round trip on every play. The apps pass `shared`, which lasts the
/// process.
public final class HearthCapabilityChecks: Sendable {
    public static let shared = HearthCapabilityChecks()
    private let compatible = Mutex<Set<URL>>([])

    public init() {}

    /// Asks `client`'s host for its capabilities unless it has already answered as compatible.
    func check(_ client: HearthPlaybackClient) async throws {
        guard !compatible.withLock({ $0.contains(client.baseURL) }) else { return }
        _ = try await client.capabilities()
        _ = compatible.withLock { $0.insert(client.baseURL) }
    }
}
