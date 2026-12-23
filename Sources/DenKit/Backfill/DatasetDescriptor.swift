import Foundation

/// The descriptor a **Feature Provider** addon serves at `{addon}/dataset.json` (the Den superset `dataset`
/// resource).
///
/// The app reads `queries` and `embed` — which of the corpus questions this addon answers — and `signature`,
/// checked against a key the user pinned. `datasetVersion`, `taxonomyVersion` and `checksums` are what that
/// signature covers (`DatasetSignature.signingPayload`). Nothing is downloaded, and every other field a
/// provider sends is ignored.
public struct DatasetDescriptor: Codable, Sendable, Equatable {
    public let datasetVersion: String
    public let taxonomyVersion: String
    /// Every top-level `…Sha256` string field of the descriptor, by its key (`storeSha256`, …). Collected by
    /// suffix rather than declared one by one, because the signature covers all of them: an artifact the
    /// producer adds later is signed without a change here.
    public let checksums: [String: String]
    /// FP-3 — the provider's `ed25519:…` signature, verified only when the user pinned a key.
    public let signature: String?
    /// ADDON-03 — whether this addon can embed a free-text SEARCH query (it answers `POST /embed`, proxying
    /// den-embed). Absent/false → the app runs no semantic *query* search and never POSTs `/embed` (title +
    /// TMDB + any search catalog only); related/more-like-this are unaffected (on-device, no embed). Optional
    /// via `decodeIfPresent` so descriptors published before this field still decode.
    public let embed: Bool?
    /// This dataset addon declares it can embed search queries.
    public var providesEmbed: Bool { embed == true }
    /// Whether this addon answers index queries (den-atlas's `INDEX_QUERIES`) — `/index/…` and shared billboards.
    /// Absent in descriptors from before the field, and from an atlas with them off, which answers those routes 404.
    public let queries: Bool?
    /// This dataset addon can serve a featured billboard (`AddonClient.billboard`).
    public var providesQueries: Bool { queries == true }

    public init(datasetVersion: String, taxonomyVersion: String, checksums: [String: String] = [:],
                signature: String? = nil, embed: Bool? = nil, queries: Bool? = nil) {
        self.datasetVersion = datasetVersion
        self.taxonomyVersion = taxonomyVersion
        self.checksums = checksums
        self.signature = signature
        self.embed = embed
        self.queries = queries
    }

    /// Any JSON key, so the `…Sha256` fields can be found by name.
    private struct Key: CodingKey {
        let stringValue: String
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.init(stringValue) }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        datasetVersion = try container.decode(String.self, forKey: Key("datasetVersion"))
        taxonomyVersion = try container.decode(String.self, forKey: Key("taxonomyVersion"))
        signature = try container.decodeIfPresent(String.self, forKey: Key("signature"))
        embed = try container.decodeIfPresent(Bool.self, forKey: Key("embed"))
        queries = try container.decodeIfPresent(Bool.self, forKey: Key("queries"))
        var checksums: [String: String] = [:]
        // String values only, as the box's `sha_lines` reads them. A non-string one is left out rather than
        // failing the decode: that would drop an unpinned addon over a field nothing else reads, and for a
        // pinned one the missing line already makes the signature fail to verify.
        for key in container.allKeys where key.stringValue.hasSuffix("Sha256") {
            if let value = try? container.decode(String.self, forKey: key) { checksums[key.stringValue] = value }
        }
        self.checksums = checksums
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(datasetVersion, forKey: Key("datasetVersion"))
        try container.encode(taxonomyVersion, forKey: Key("taxonomyVersion"))
        try container.encodeIfPresent(signature, forKey: Key("signature"))
        try container.encodeIfPresent(embed, forKey: Key("embed"))
        try container.encodeIfPresent(queries, forKey: Key("queries"))
        for (key, value) in checksums { try container.encode(value, forKey: Key(key)) }
    }
}
