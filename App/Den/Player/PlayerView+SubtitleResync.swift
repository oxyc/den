import CryptoKit
import DenKit
import Foundation

/// The server owns the aligned SRT; the TV only remembers that this exact episode/release/subtitle
/// combination has a confirmed result and the measured baseline it should display. No stream URL or
/// addon credential is persisted: the key is a SHA-256 digest and the routed URL is rebuilt with the
/// current scout ticket on the next play.
enum SubtitleResyncReceiptStore {
    struct Receipt: Codable, Equatable {
        let offset: Double?
        let viaSparse: Bool
        let audioStreamIndex: Int?
    }

    private struct Entry: Codable {
        let key: String
        let receipt: Receipt
        let updatedAt: Date
    }

    private static let defaultsKey = "den.subtitleResyncReceipts.v1"
    private static let cap = 500

    static func receipt(contentKey: String?, releaseIdentity: String?, subtitleURL: URL,
                        defaults: UserDefaults = .standard) -> Receipt? {
        guard let key = key(contentKey: contentKey, releaseIdentity: releaseIdentity,
                            subtitleURL: subtitleURL) else { return nil }
        return entries(defaults).last { $0.key == key }?.receipt
    }

    static func remember(contentKey: String?, releaseIdentity: String?, subtitleURL: URL,
                         offset: Double?, viaSparse: Bool, audioStreamIndex: Int? = nil,
                         defaults: UserDefaults = .standard) {
        guard offset?.isFinite != false,
              let key = key(contentKey: contentKey, releaseIdentity: releaseIdentity,
                            subtitleURL: subtitleURL) else { return }
        var stored = entries(defaults).filter { $0.key != key }
        stored.append(Entry(key: key, receipt: Receipt(offset: offset, viaSparse: viaSparse,
                                                       audioStreamIndex: audioStreamIndex), updatedAt: Date()))
        if stored.count > cap { stored.removeFirst(stored.count - cap) }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    private static func entries(_ defaults: UserDefaults) -> [Entry] {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return decoded
    }

    private static func key(contentKey: String?, releaseIdentity: String?, subtitleURL: URL) -> String? {
        guard let contentKey, !contentKey.isEmpty,
              let releaseIdentity, !releaseIdentity.isEmpty else { return nil }
        var components = URLComponents(url: subtitleURL, resolvingAgainstBaseURL: false)
        let operational = Set(["resync", "resync_key", "resync_audio", "sparse"])
        let stableQuery = (components?.queryItems ?? []).filter { !operational.contains($0.name) }
            .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        components?.queryItems = stableQuery.isEmpty ? nil : stableQuery
        components?.fragment = nil
        let stableSubtitle = components?.url?.absoluteString ?? subtitleURL.absoluteString
        let material = "\(contentKey)\u{0}\(releaseIdentity.lowercased())\u{0}\(stableSubtitle)"
        return SHA256.hash(data: Data(material.utf8)).hexString
    }
}

extension PlayerView {
    private struct SubtitleResyncProbe {
        let status: Int
        let degraded: String?
        let offset: Double?
    }

    /// Ask den-subtitles to align the sidecar, retrying with its sparse-reference opt-in only when
    /// that is the strict request's explicit refusal reason.
    static func resyncOutcome(for sub: PlayerHost.ExternalSub, against streamURL: URL,
                              releaseIdentity: String? = nil,
                              audioStreamIndex: Int? = nil,
                              http: any HTTPClient) async -> PlayerHost.SubtitleResyncOutcome {
        guard let strictURL = resyncURL(subtitleURL: sub.url, against: streamURL,
                                       releaseIdentity: releaseIdentity,
                                       audioStreamIndex: audioStreamIndex, viaSparse: false) else {
            return .failed(.invalidSubtitleURL)
        }
        guard let strictProbe = await probe(strictURL, http: http) else { return .failed(.network) }
        if (200...299).contains(strictProbe.status) {
            // A degraded 200 serves the original subtitle, but alignment itself failed.
            guard let degraded = strictProbe.degraded else {
                return .synced(url: strictURL, viaSparse: false, offset: strictProbe.offset)
            }
            return .failed(failureReason(degraded))
        }
        guard strictProbe.degraded == "sparse" else {
            return .failed(strictProbe.degraded.map(failureReason) ?? .http(strictProbe.status))
        }
        let sparseURL = PlayerHostController.sparseFallbackURL(strictURL)
        guard let sparseProbe = await probe(sparseURL, http: http),
              (200...299).contains(sparseProbe.status), sparseProbe.degraded == nil else {
            return .failed(.referenceUnavailable)
        }
        return .synced(url: sparseURL, viaSparse: true, offset: sparseProbe.offset)
    }

    /// The service header is a protocol token, never presentation copy. Unknown future tokens collapse to a
    /// localized service failure instead of crossing the outcome boundary as English-like wire data.
    private static func failureReason(_ token: String) -> PlayerHost.SubtitleResyncFailureReason {
        switch token {
        case "sync_failed": .alignment
        case "service_unavailable": .serviceUnavailable
        default: .service
        }
    }

    static func restoredResync(contentKey: String?, stream: PlayingStream,
                               subtitleURL: URL,
                               defaults: UserDefaults = .standard) -> PlayerHost.ResyncedSubtitle? {
        guard let streamURL = stream.url,
              let receipt = SubtitleResyncReceiptStore.receipt(contentKey: contentKey,
                                                               releaseIdentity: stream.identity,
                                                               subtitleURL: subtitleURL,
                                                               defaults: defaults),
              let url = resyncURL(subtitleURL: subtitleURL, against: streamURL,
                                  releaseIdentity: stream.identity,
                                  audioStreamIndex: receipt.audioStreamIndex,
                                  viaSparse: receipt.viaSparse) else { return nil }
        return PlayerHost.ResyncedSubtitle(url: url, offset: receipt.offset)
    }

    /// Preserve addon identity/configuration while replacing operation parameters from an old request.
    private static func resyncURL(subtitleURL: URL, against streamURL: URL,
                                  releaseIdentity: String?, audioStreamIndex: Int?, viaSparse: Bool) -> URL? {
        guard var components = URLComponents(url: subtitleURL, resolvingAgainstBaseURL: false) else { return nil }
        var query = components.queryItems ?? []
        query.removeAll {
            $0.name == "resync" || $0.name == "resync_key" || $0.name == "resync_audio" || $0.name == "sparse"
        }
        query.append(URLQueryItem(name: "resync", value: streamURL.absoluteString))
        if let releaseIdentity, !releaseIdentity.isEmpty {
            let key = SHA256.hash(data: Data(releaseIdentity.utf8)).hexString
            query.append(URLQueryItem(name: "resync_key", value: key))
        }
        if let audioStreamIndex, audioStreamIndex >= 0 {
            query.append(URLQueryItem(name: "resync_audio", value: String(audioStreamIndex)))
        }
        if viaSparse { query.append(URLQueryItem(name: "sparse", value: "1")) }
        components.queryItems = query
        return components.url
    }

    private static func probe(_ url: URL, http: any HTTPClient) async -> SubtitleResyncProbe? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        // Avoid turning one expensive alignment into three sequential server jobs.
        request.sendOnce()
        request.allowHeldAnswer(timeout: 105)
        guard let (_, response) = try? await http.data(for: request) else { return nil }
        let offset = response.value(forHTTPHeaderField: "X-Den-Subtitle-Offset-Ms")
            .flatMap(Double.init).map { $0 / 1_000 }
        return SubtitleResyncProbe(status: response.statusCode,
                                   degraded: response.value(forHTTPHeaderField: "X-Den-Degraded"),
                                   offset: offset)
    }
}
