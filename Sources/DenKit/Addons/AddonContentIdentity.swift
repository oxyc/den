import Foundation

/// Stable provider-neutral content identity (`content-identity-v1`).
///
/// The three strings together are the identity; decoders never trim, case-fold,
/// normalize, or invent an identifier in another namespace.
public struct AddonContentIdentity: Codable, Hashable, Sendable {
    public let namespace: String
    public let type: String
    public let id: String

    public init(namespace: String, type: String, id: String) {
        self.namespace = namespace
        self.type = type
        self.id = id
    }

    public static func tmdb(_ identifier: MediaIdentifier) -> Self {
        Self(
            namespace: "tmdb",
            type: identifier.mediaType == .movie ? "movie" : "tv",
            id: String(identifier.id.rawValue)
        )
    }

    public var isValid: Bool {
        !namespace.isEmpty && namespace.utf8.count <= 64
            && !type.isEmpty && type.utf8.count <= 64
            && !id.isEmpty && id.utf8.count <= 512
    }

    public var isAddonOwned: Bool {
        isValid && Self.isValidAddonAuthority(namespace)
    }

    public static func isValidAddonAuthority(_ authority: String) -> Bool {
        guard authority.hasPrefix("addon:") else { return false }
        let hex = authority.dropFirst(6)
        guard hex.count == 32 else { return false }
        return hex.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    /// Maps back to a TMDB `MediaIdentifier` ONLY when the identity itself is canonical `tmdb`.
    public var tmdbIdentifier: MediaIdentifier? {
        guard namespace == "tmdb", let mediaType: MediaType = switch type {
        case "movie": .movie
        case "tv": .tv
        default: nil
        } else { return nil }
        guard !id.isEmpty, id.first != "0",
              id.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let raw = Int(id), raw > 0 else { return nil }
        return MediaIdentifier(id: TMDBID(raw), mediaType: mediaType)
    }

    /// Canonical `c1:` storage key (`content-identity-v1` §1): unpadded base64url of RFC 8785 JCS.
    public var storageKey: String {
        let jcs = "{\"id\":\(jcsString(id)),\"namespace\":\(jcsString(namespace)),\"type\":\(jcsString(type))}"
        return "c1:\(base64URL(Data(jcs.utf8)))"
    }
}

/// Stable provider-neutral video identity (`content-identity-v1`).
///
/// Addon video IDs are preserved verbatim without inventing TMDB episode coordinates.
public struct AddonVideoIdentity: Codable, Hashable, Sendable {
    public let content: AddonContentIdentity
    public let id: String

    public init(content: AddonContentIdentity, id: String) {
        self.content = content
        self.id = id
    }

    public var isValid: Bool {
        content.isValid && !id.isEmpty && id.utf8.count <= 512
    }

    /// Canonical `v1:` storage key (`content-identity-v1` §1): unpadded base64url of RFC 8785 JCS.
    public var storageKey: String {
        let contentJCS = "{\"id\":\(jcsString(content.id)),"
            + "\"namespace\":\(jcsString(content.namespace)),"
            + "\"type\":\(jcsString(content.type))}"
        let jcs = "{\"content\":\(contentJCS),\"id\":\(jcsString(id))}"
        return "v1:\(base64URL(Data(jcs.utf8)))"
    }
}

/// Profile maturity enforcement for addon content (`content-identity-v1` §3, `profiles-v1`).
///
/// Missing addon maturity metadata (`nil`) is always unknown, never `0`.
public struct AddonContentPolicyGate: Hashable, Sendable {
    public enum UnknownRatings: String, Codable, Hashable, Sendable {
        case allow
        case block
    }

    public let maximumAge: Int?
    public let unknownRatings: UnknownRatings
    public let approvedKeys: Set<String>

    public init(
        maximumAge: Int? = nil,
        unknownRatings: UnknownRatings = .allow,
        approvedKeys: Set<String> = []
    ) {
        self.maximumAge = maximumAge
        self.unknownRatings = unknownRatings
        self.approvedKeys = approvedKeys
    }

    public static let unrestricted = Self(maximumAge: nil, unknownRatings: .allow, approvedKeys: [])

    public func allows(identity: AddonContentIdentity, minimumAge: Int?) -> Bool {
        if approvedKeys.contains(identity.storageKey) { return true }
        guard let minimumAge else { return unknownRatings == .allow }
        guard let maximumAge else { return true }
        return minimumAge <= maximumAge
    }
}

/// Tracker eligibility resolution (`content-identity-v1` §3).
public enum AddonTrackerResolution: Equatable, Sendable {
    case deliver(AddonContentIdentity)
    case skippedUnsupportedIdentity
}

public enum AddonTrackerIdentityResolver {
    /// Resolves whether a tracker adapter may deliver an item (`content-identity-v1` §3).
    ///
    /// Primary identity wins when supported; otherwise a unique supported non-live external mapping is used.
    /// Live items, absent mappings, and ambiguous mappings settle as `skippedUnsupportedIdentity`.
    public static func resolve(
        primary: AddonContentIdentity,
        external: [AddonContentIdentity],
        supportedNamespaces: Set<String>,
        isLive: Bool = false
    ) -> AddonTrackerResolution {
        guard !isLive, primary.isValid, primary.type != "live" else {
            return .skippedUnsupportedIdentity
        }
        if supportedNamespaces.contains(primary.namespace) {
            return .deliver(primary)
        }
        let matching = external.filter { candidate in
            candidate.isValid
                && candidate.type != "live"
                && supportedNamespaces.contains(candidate.namespace)
        }
        guard matching.count == 1, let unique = matching.first else {
            return .skippedUnsupportedIdentity
        }
        return .deliver(unique)
    }
}

/// Namespaced saved state, progress, and playback receipts (`addon-state-v1`).
public struct AddonSavedEntry: Codable, Equatable, Sendable {
    public let content: AddonContentIdentity
    public let saved: Bool
    public let updatedAt: Int64

    public init(content: AddonContentIdentity, saved: Bool, updatedAt: Int64) {
        self.content = content
        self.saved = saved
        self.updatedAt = updatedAt
    }
}

public struct AddonProgressEntry: Codable, Equatable, Sendable {
    public let video: AddonVideoIdentity
    public let fraction: Double
    public let seconds: Double
    public let updatedAt: Int64

    public init(video: AddonVideoIdentity, fraction: Double, seconds: Double, updatedAt: Int64) {
        self.video = video
        self.fraction = min(1, max(0, fraction.isFinite ? fraction : 0))
        self.seconds = max(0, seconds.isFinite ? seconds : 0)
        self.updatedAt = updatedAt
    }
}

public struct AddonPlaybackReceipt: Codable, Equatable, Sendable {
    public let id: String
    public let video: AddonVideoIdentity
    public let progress: Double
    public let seconds: Double
    public let completed: Bool
    public let endedAt: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        video: AddonVideoIdentity,
        progress: Double,
        seconds: Double,
        completed: Bool,
        endedAt: Int64
    ) {
        self.id = id
        self.video = video
        self.progress = min(1, max(0, progress.isFinite ? progress : 0))
        self.seconds = max(0, seconds.isFinite ? seconds : 0)
        self.completed = completed
        self.endedAt = endedAt
    }

    public var storageKey: String { "r1:\(id)" }
}

/// Synced open settings row (`addon-state-v1`) shared with Den Web / Edge.
public struct AddonContentState: Equatable, Sendable {
    public static let rowName = "addon-state-v1"
    public static let maxEntriesPerKind = 10_000

    public var saved: [String: AddonSavedEntry]
    public var progress: [String: AddonProgressEntry]
    public var receipts: [String: AddonPlaybackReceipt]

    public init(
        saved: [String: AddonSavedEntry] = [:],
        progress: [String: AddonProgressEntry] = [:],
        receipts: [String: AddonPlaybackReceipt] = [:]
    ) {
        self.saved = saved
        self.progress = progress
        self.receipts = receipts
    }

    public func isSaved(_ content: AddonContentIdentity) -> Bool {
        saved[content.storageKey]?.saved ?? false
    }

    public func progress(for video: AddonVideoIdentity) -> AddonProgressEntry? {
        progress[video.storageKey]
    }

    public mutating func setSaved(_ content: AddonContentIdentity, saved isSaved: Bool, now: Date = Date()) {
        guard content.isAddonOwned else { return }
        let entry = AddonSavedEntry(
            content: content, saved: isSaved, updatedAt: Int64(now.timeIntervalSince1970 * 1_000)
        )
        saved[content.storageKey] = entry
    }

    public mutating func setProgress(
        _ video: AddonVideoIdentity, fraction: Double, seconds: Double, now: Date = Date()
    ) {
        guard video.isValid, video.content.isAddonOwned else { return }
        let entry = AddonProgressEntry(
            video: video, fraction: fraction, seconds: seconds,
            updatedAt: Int64(now.timeIntervalSince1970 * 1_000)
        )
        progress[video.storageKey] = entry
    }

    public mutating func recordReceipt(_ receipt: AddonPlaybackReceipt) {
        guard receipt.video.isValid, receipt.video.content.isAddonOwned, !receipt.id.isEmpty else { return }
        receipts[receipt.storageKey] = receipt
        let fraction = receipt.completed ? 1.0 : receipt.progress
        progress[receipt.video.storageKey] = AddonProgressEntry(
            video: receipt.video, fraction: fraction, seconds: receipt.seconds, updatedAt: receipt.endedAt
        )
    }

    public static func encodeSaved(_ entry: AddonSavedEntry) -> ConfigValue? {
        struct Wire: Encodable {
            let kind = "saved"
            let content: AddonContentIdentity
            let saved: Bool
            let updatedAt: Int64
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard entry.content.isAddonOwned,
              let data = try? encoder.encode(
                  Wire(content: entry.content, saved: entry.saved, updatedAt: entry.updatedAt)
              ),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return .string(text)
    }

    public static func encodeProgress(_ entry: AddonProgressEntry) -> ConfigValue? {
        struct Wire: Encodable {
            let kind = "progress"
            let video: AddonVideoIdentity
            let fraction: Double
            let seconds: Double
            let updatedAt: Int64
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard entry.video.isValid, entry.video.content.isAddonOwned,
              let data = try? encoder.encode(
                  Wire(video: entry.video, fraction: entry.fraction,
                       seconds: entry.seconds, updatedAt: entry.updatedAt)
              ),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return .string(text)
    }

    public static func encodeReceipt(_ receipt: AddonPlaybackReceipt) -> ConfigValue? {
        struct Wire: Encodable {
            let kind = "receipt"
            let identityVersion = 1
            let id: String
            let video: AddonVideoIdentity
            let progress: Double
            let seconds: Double
            let completed: Bool
            let endedAt: Int64
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard receipt.video.isValid, receipt.video.content.isAddonOwned, !receipt.id.isEmpty,
              let data = try? encoder.encode(
                  Wire(id: receipt.id, video: receipt.video, progress: receipt.progress,
                       seconds: receipt.seconds, completed: receipt.completed, endedAt: receipt.endedAt)
              ),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return .string(text)
    }

    public func settingsEntries() -> [String: ConfigValue?] {
        var rows: [String: ConfigValue?] = [:]
        for (key, entry) in saved where key == entry.content.storageKey {
            if let value = Self.encodeSaved(entry) { rows[key] = value }
        }
        for (key, entry) in progress where key == entry.video.storageKey {
            if let value = Self.encodeProgress(entry) { rows[key] = value }
        }
        for (key, receipt) in receipts where key == receipt.storageKey {
            if let value = Self.encodeReceipt(receipt) { rows[key] = value }
        }
        return rows
    }

    public static func decode(from settings: [String: ConfigValue?]) -> Self {
        struct Probe: Decodable { let kind: String }
        let decoder = JSONDecoder()
        var result = Self()
        for (key, wrapped) in settings {
            guard case .string(let text)? = wrapped else { continue }
            let data = Data(text.utf8)
            guard let probe = try? decoder.decode(Probe.self, from: data) else { continue }
            switch probe.kind {
            case "saved":
                if result.saved.count < maxEntriesPerKind,
                   let entry = decodeSaved(data, key: key, using: decoder) {
                    result.saved[key] = entry
                }
            case "progress":
                if result.progress.count < maxEntriesPerKind,
                   let entry = decodeProgress(data, key: key, using: decoder) {
                    result.progress[key] = entry
                }
            case "receipt":
                if result.receipts.count < maxEntriesPerKind,
                   let receipt = decodeReceipt(data, key: key, using: decoder) {
                    result.receipts[key] = receipt
                }
            default:
                continue
            }
        }
        return result
    }

    private static func decodeSaved(_ data: Data, key: String, using decoder: JSONDecoder) -> AddonSavedEntry? {
        struct Wire: Decodable { let content: AddonContentIdentity; let saved: Bool; let updatedAt: Int64 }
        guard let wire = try? decoder.decode(Wire.self, from: data),
              wire.content.isAddonOwned, key == wire.content.storageKey else { return nil }
        return AddonSavedEntry(content: wire.content, saved: wire.saved, updatedAt: wire.updatedAt)
    }

    private static func decodeProgress(_ data: Data, key: String, using decoder: JSONDecoder) -> AddonProgressEntry? {
        struct Wire: Decodable {
            let video: AddonVideoIdentity; let fraction, seconds: Double; let updatedAt: Int64
        }
        guard let wire = try? decoder.decode(Wire.self, from: data),
              wire.video.isValid, wire.video.content.isAddonOwned, key == wire.video.storageKey,
              wire.fraction.isFinite, (0...1).contains(wire.fraction),
              wire.seconds.isFinite, wire.seconds >= 0 else { return nil }
        return AddonProgressEntry(
            video: wire.video, fraction: wire.fraction, seconds: wire.seconds, updatedAt: wire.updatedAt
        )
    }

    private static func decodeReceipt(_ data: Data, key: String, using decoder: JSONDecoder) -> AddonPlaybackReceipt? {
        struct Wire: Decodable {
            let identityVersion: Int; let id: String; let video: AddonVideoIdentity
            let progress, seconds: Double; let completed: Bool; let endedAt: Int64
        }
        guard let wire = try? decoder.decode(Wire.self, from: data),
              wire.identityVersion == 1, !wire.id.isEmpty,
              wire.video.isValid, wire.video.content.isAddonOwned, key == "r1:\(wire.id)",
              wire.progress.isFinite, (0...1).contains(wire.progress),
              wire.seconds.isFinite, wire.seconds >= 0 else { return nil }
        return AddonPlaybackReceipt(
            id: wire.id, video: wire.video, progress: wire.progress,
            seconds: wire.seconds, completed: wire.completed, endedAt: wire.endedAt
        )
    }
}

private func jcsString(_ value: String) -> String {
    var out = "\""
    out.reserveCapacity(value.count + 2)
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x00..<0x20:
            out += String(format: "\\u%04x", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
