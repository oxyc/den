import CryptoKit
import Foundation

/// `NSCache` documents thread-safe get/set access but has not adopted Swift's `Sendable` marker.
private final class DiskCacheFileURLCache: @unchecked Sendable {
    private let storage = NSCache<NSString, NSURL>()

    init() { storage.countLimit = 4_096 }

    func value(for key: NSString) -> URL? { storage.object(forKey: key) as URL? }
    func insert(_ value: URL, for key: NSString) { storage.setObject(value as NSURL, forKey: key) }
}

/// Recently used encoded cache entries. The bytes still contain their expiry, validators and stale windows, so a
/// memory hit follows exactly the same Cache-Control decision as a disk hit. Shared across stores to keep one hard
/// process budget rather than multiplying a memory allowance by every HTTP client.
private final class DiskCacheHotEntryCache: @unchecked Sendable {
    static let shared = DiskCacheHotEntryCache()
    private let storage = NSCache<NSString, NSData>()
    private let storageLock = NSLock()
    private let mutationLock = NSLock()

    private init() {
        storage.totalCostLimit = 48 * 1024 * 1024
        storage.countLimit = 1_024
    }

    func value(for url: URL) -> Data? {
        storageLock.withLock { storage.object(forKey: url.path as NSString) as Data? }
    }
    func insert(_ data: Data, for url: URL) {
        storageLock.withLock {
            storage.setObject(data as NSData, forKey: url.path as NSString, cost: data.count)
        }
    }
    func remove(_ url: URL) {
        storageLock.withLock {
            storage.removeObject(forKey: url.path as NSString)
        }
    }
    func removeAll() {
        storageLock.withLock {
            storage.removeAllObjects()
        }
    }
    func coordinateFileMutation<T>(_ operation: () throws -> T) rethrows -> T {
        try mutationLock.withLock(operation)
    }
}

public extension TimeInterval {
    static func days(_ count: Double) -> TimeInterval { count * 86_400 }
    static func hours(_ count: Double) -> TimeInterval { count * 3600 }
    static func minutes(_ count: Double) -> TimeInterval { count * 60 }
}

/// A reusable persistent (disk-backed) cache: `key → Data` with a per-entry TTL,
/// surviving across launches. Keys are SHA-256-hashed into filenames, so a secret in
/// the key (e.g. an `api_key` query param) never lands on disk as plaintext.
/// Concurrency-safe (an actor), with an injected `TimeSource` so expiry is testable
/// (TESTING §13 — no wall clock in logic).
///
/// Besides its expiry, an entry carries two later deadlines for HTTP use — how long it may be served stale
/// while revalidating, and how long it may stand in for an origin that is failing — plus the response's status
/// and the headers worth replaying.
public actor DiskCacheStore {
    /// A decoded hot entry avoids reparsing the envelope, decoding its header JSON and statting the same body and
    /// sidecar on every cache hit. Every mutation below invalidates this layer; freshness is still evaluated from
    /// the cached deadlines against `time.now` on each read, so this changes no HTTP cache semantics.
    private final class DecodedEntryCache: @unchecked Sendable {
        private final class Box: NSObject {
            let value: Decoded
            init(_ value: Decoded) { self.value = value }
        }

        private let storage = NSCache<NSString, Box>()

        init() {
            storage.totalCostLimit = 8 * 1024 * 1024
            storage.countLimit = 512
        }

        func value(for url: URL) -> Decoded? { storage.object(forKey: url.path as NSString)?.value }
        func insert(_ value: Decoded, for url: URL) {
            storage.setObject(Box(value), forKey: url.path as NSString, cost: value.payload.count)
        }
        func remove(_ url: URL) { storage.removeObject(forKey: url.path as NSString) }
        func removeAll() { storage.removeAllObjects() }
    }

    private nonisolated static let decodedEntries = DecodedEntryCache()

    private let directory: URL
    private let time: any TimeSource
    /// Cache the SHA-256 path calculation, which showed up as the largest cache-filesystem leaf in the phone
    /// trace. NSCache is thread-safe and bounded; duplicate concurrent calculations are harmless.
    private nonisolated let fileURLs = DiskCacheFileURLCache()
    private nonisolated let hotEntries = DiskCacheHotEntryCache.shared
    /// A store that can't write says so once, not on every request it can't keep.
    private var reportedWriteFailure = false

    public init(directory: URL, time: any TimeSource = SystemTimeSource()) {
        self.directory = directory
        self.time = time
        Self.makeDirectory(directory)
    }

    /// A persistent cache under Caches (falls back to temp), in `den/<name>`. Every one of these is a cache the
    /// app can rebuild from the network, and a real Apple TV refuses writes to Application Support (Cocoa 513) —
    /// a store there never kept anything on device. The system may purge Caches under storage pressure; that
    /// costs a re-fetch, never data.
    public static func persistent(named name: String, time: any TimeSource = SystemTimeSource()) -> DiskCacheStore {
        DiskCacheStore(directory: baseDirectory.appendingPathComponent(name), time: time)
    }

    /// `Caches/den`, the parent of every named store.
    private static var baseDirectory: URL {
        (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("den")
    }

    private static func makeDirectory(_ directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            DenLog.shared.warning(.http, "disk cache: cannot create \(directory.lastPathComponent): \(DenLog.errorClass(error))")
        }
    }

    private nonisolated func fileURL(for key: String) -> URL {
        let cacheKey = key as NSString
        if let cached = fileURLs.value(for: cacheKey) { return cached }
        let hash = SHA256.hash(data: Data(key.utf8)).hexString
        let url = directory.appendingPathComponent(hash)
        fileURLs.insert(url, for: cacheKey)
        return url
    }

    /// Revalidation changes freshness and validators, not the response entity. Keep that small metadata update in a
    /// sidecar instead of atomically rewriting a potentially multi-megabyte cached body after every `304`.
    private nonisolated func metadataURL(for key: String) -> URL {
        fileURL(for: key).appendingPathExtension("metadata")
    }

    private nonisolated func decodedEntry(for key: String) -> Decoded? {
        let bodyURL = fileURL(for: key)
        if let kept = Self.decodedEntries.value(for: bodyURL) { return kept }
        return hotEntries.coordinateFileMutation {
            // A concurrent first reader may have populated it while this one waited for the mutation fence.
            if let kept = Self.decodedEntries.value(for: bodyURL) { return kept }
            guard let raw = rawEntryWhileCoordinated(at: bodyURL), var entry = Self.decode(raw) else { return nil }
            entry = entry.withBodyFileNumber(Self.fileNumber(bodyURL))
            let metadataURL = metadataURL(for: key)
            if let metadataData = rawEntryWhileCoordinated(at: metadataURL),
               let metadata = try? JSONDecoder().decode(RevalidationMetadata.self, from: metadataData),
               metadata.bodyFileNumber == entry.bodyFileNumber {
                entry = entry.applying(metadata)
            }
            Self.decodedEntries.insert(entry, for: bodyURL)
            return entry
        }
    }

    /// Caller owns the process-wide file-mutation lock, so a purge/write cannot land between disk read and insert.
    private nonisolated func rawEntryWhileCoordinated(at url: URL) -> Data? {
        if let kept = hotEntries.value(for: url) { return kept }
        guard let data = try? Data(contentsOf: url) else { return nil }
        hotEntries.insert(data, for: url)
        return data
    }

    // Reads run concurrently, off both the caller's actor and this one: they touch only the immutable `directory`
    // and `time`, and every write replaces its file atomically (temp file + rename), so a read sees a whole old
    // entry or a whole new one. Only writes, removals and the revalidation set are serialised on the actor.

    @concurrent public nonisolated func value(for key: String) async -> Data? {
        await freshEntry(for: key)?.data
    }

    /// The fresh entity and its persisted deadline. Unlike `entry(for:)`, an expired value is removed and returned
    /// as a miss. Callers with their own memory tier use this to inherit the disk deadline exactly.
    @concurrent public nonisolated func freshEntry(for key: String) async -> Cached? {
        guard let entry = decodedEntry(for: key) else { return nil }
        let expiry = Date(timeIntervalSince1970: entry.expiry)
        let now = time.now
        guard expiry > now else {
            await removeIfExpired(key)
            return nil
        }
        return cached(entry, now: now)
    }

    /// Delete `key`'s entry if it is still expired: a write may have replaced it since the read that found it
    /// expired, and that newer entry must stay.
    func removeIfExpired(_ key: String) {
        let url = fileURL(for: key)
        hotEntries.coordinateFileMutation {
            guard let raw = rawEntryWhileCoordinated(at: url), var entry = Self.decode(raw) else { return }
            let metadataURL = metadataURL(for: key)
            if let rawMetadata = rawEntryWhileCoordinated(at: metadataURL),
               let metadata = try? JSONDecoder().decode(RevalidationMetadata.self, from: rawMetadata),
               metadata.bodyFileNumber == Self.fileNumber(url) {
                entry = entry.applying(metadata)
            }
            guard
                  Date(timeIntervalSince1970: entry.expiry) <= time.now else { return }
            hotEntries.remove(url)
            hotEntries.remove(metadataURL)
            Self.decodedEntries.remove(url)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: metadataURL)
        }
    }

    /// The entry (fresh or STALE) without deleting an expired one — for stale-while-revalidate and
    /// stale-if-error. Carries the HTTP validators (`ETag` / `Last-Modified`) captured at store time so a
    /// revalidation can be conditional (→ 304).
    @concurrent public nonisolated func entry(for key: String) async -> Cached? {
        guard let e = decodedEntry(for: key) else { return nil }
        return cached(e, now: time.now)
    }

    private nonisolated func cached(_ entry: Decoded, now: Date) -> Cached {
        let staleUntil = Date(timeIntervalSince1970: entry.staleUntil)
        let errorUntil = Date(timeIntervalSince1970: entry.errorUntil)
        let expiry = Date(timeIntervalSince1970: entry.expiry)
        return Cached(data: entry.payload, isFresh: expiry > now, expiry: expiry,
                      etag: entry.etag, lastModified: entry.lastModified, status: entry.status,
                      headers: entry.headers, canServeStale: staleUntil > now,
                      canServeOnError: errorUntil > now, staleUntil: staleUntil, errorUntil: errorUntil,
                      bodyFileNumber: entry.bodyFileNumber)
    }

    public struct Cached: Sendable {
        public let data: Data
        public let isFresh: Bool
        /// The exact deadline persisted with this entity. Memory accelerators layered over the disk cache must
        /// retain this deadline rather than starting a second full TTL when they hydrate from disk.
        public let expiry: Date
        /// HTTP validators from the stored response, for a conditional revalidation.
        public let etag: String?
        public let lastModified: String?
        /// The stored response's status: 200, or a 404 its origin said may be kept.
        public let status: Int
        /// The stored response headers worth replaying on a hit.
        public let headers: [String: String]
        /// Past expiry but inside its stale-while-revalidate window: servable now, refreshed in the background.
        public let canServeStale: Bool
        /// Inside its stale-if-error window: servable in place of a failing origin.
        public let canServeOnError: Bool
        public let staleUntil: Date
        public let errorUntil: Date
        /// Exact immutable body generation used to fence a late conditional response.
        let bodyFileNumber: UInt64?
    }

    /// How long past its expiry an entry may still be served: while a revalidation runs, and while the origin fails.
    public struct Staleness: Sendable {
        public var whileRevalidating: TimeInterval
        public var ifError: TimeInterval
        public init(whileRevalidating: TimeInterval, ifError: TimeInterval) {
            self.whileRevalidating = whileRevalidating
            self.ifError = ifError
        }
        public static let none = Staleness(whileRevalidating: 0, ifError: 0)
    }

    // On-disk layout (v2): `[4 magic "DKC2"][8 expiry][8 staleUntil][8 errorUntil][2 status]
    // [2 etagLen][etag][2 lastModLen][lastMod][4 headersLen][headers JSON][payload]`, all host-endian (the cache is
    // local, never shared across machines). A 4-byte magic (not a 1-byte version) so an older layout or corruption
    // can't ~1/256 collide the guard and get its bytes reinterpreted as a valid entry — a mismatch decodes to nil
    // (a miss) and is re-fetched.
    private static let magic: [UInt8] = Array("DKC2".utf8)
    private struct Decoded {
        let expiry: Double
        let staleUntil: Double
        let errorUntil: Double
        let status: Int
        let etag: String?
        let lastModified: String?
        let headers: [String: String]
        let payload: Data
        let bodyFileNumber: UInt64?

        func applying(_ metadata: RevalidationMetadata) -> Decoded {
            Decoded(expiry: metadata.expiry, staleUntil: metadata.staleUntil,
                    errorUntil: metadata.errorUntil, status: metadata.status,
                    etag: metadata.etag, lastModified: metadata.lastModified,
                    headers: metadata.headers, payload: payload, bodyFileNumber: bodyFileNumber)
        }

        func withBodyFileNumber(_ value: UInt64?) -> Decoded {
            Decoded(expiry: expiry, staleUntil: staleUntil, errorUntil: errorUntil,
                    status: status, etag: etag, lastModified: lastModified,
                    headers: headers, payload: payload, bodyFileNumber: value)
        }
    }

    private struct RevalidationMetadata: Codable {
        /// The inode of the immutable body this metadata describes. An interrupted atomic replacement may leave an
        /// old sidecar behind; it must never lend that body's freshness or validators to the replacement.
        let bodyFileNumber: UInt64
        let expiry: Double
        let staleUntil: Double
        let errorUntil: Double
        let status: Int
        let etag: String?
        let lastModified: String?
        let headers: [String: String]
    }

    private nonisolated static func fileNumber(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return number.uint64Value
    }

    private static func decode(_ raw: Data) -> Decoded? {
        var i = raw.startIndex
        func slice(_ n: Int) -> Data? {
            guard n >= 0, raw.distance(from: i, to: raw.endIndex) >= n else { return nil }
            let end = raw.index(i, offsetBy: n); defer { i = end }; return raw[i..<end]
        }
        func double() -> Double? { slice(8).map { $0.withUnsafeBytes { $0.loadUnaligned(as: Double.self) } } }
        guard let m = slice(magic.count), Array(m) == magic,
              let expiry = double(), let staleUntil = double(), let errorUntil = double(),
              let statusData = slice(2) else { return nil }
        let status = Int(statusData.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
        func field() -> String?? {   // outer nil = malformed; inner nil = an absent/empty validator
            guard let lenData = slice(2) else { return nil }
            let len = Int(lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
            guard let strData = slice(len) else { return nil }
            return .some(strData.isEmpty ? nil : String(data: strData, encoding: .utf8))
        }
        guard let etag = field(), let lastModified = field(), let headersLen = slice(4) else { return nil }
        let len = Int(headersLen.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard let headersData = slice(len) else { return nil }
        let headers = len == 0 ? [:]
            : (try? JSONSerialization.jsonObject(with: headersData)) as? [String: String] ?? [:]
        return Decoded(expiry: expiry, staleUntil: staleUntil, errorUntil: errorUntil, status: status,
                       etag: etag, lastModified: lastModified, headers: headers, payload: Data(raw[i...]),
                       bodyFileNumber: nil)
    }

    /// Claim a background revalidation for `key`; false if one is already running (dedupe).
    public func beginRevalidation(_ key: String) -> Bool { revalidating.insert(key).inserted }
    public func endRevalidation(_ key: String) { revalidating.remove(key) }
    private var revalidating: Set<String> = []

    /// Store `data` fresh for `ttl`, then servable stale for `stale`'s windows beyond that.
    public func store(_ data: Data, for key: String, ttl: TimeInterval,
                      etag: String? = nil, lastModified: String? = nil,
                      status: Int = 200, headers: [String: String] = [:], stale: Staleness = .none) {
        let expiry = time.now.addingTimeInterval(ttl)
        write(data, for: key, expiry: expiry,
              staleUntil: expiry.addingTimeInterval(max(0, stale.whileRevalidating)),
              errorUntil: expiry.addingTimeInterval(max(0, stale.ifError)),
              etag: etag, lastModified: lastModified, status: status, headers: headers)
    }

    /// Refresh only an unchanged entity's HTTP metadata. The payload file remains byte-for-byte untouched; the
    /// next hit overlays this small sidecar on its stored body. The equality guard prevents an old conditional
    /// request from refreshing a replacement that won a race while the request was in flight.
    public func refreshMetadata(of cached: Cached, for key: String, ttl: TimeInterval,
                                etag: String?, lastModified: String?, status: Int,
                                headers: [String: String], stale: Staleness) {
        let expiry = time.now.addingTimeInterval(ttl)
        updateMetadata(
            of: cached, for: key, expiry: expiry,
            staleUntil: expiry.addingTimeInterval(max(0, stale.whileRevalidating)),
            errorUntil: expiry.addingTimeInterval(max(0, stale.ifError)),
            etag: etag, lastModified: lastModified, status: status, headers: headers
        )
    }

    private func updateMetadata(of cached: Cached, for key: String, expiry: Date,
                                staleUntil: Date, errorUntil: Date,
                                etag: String?, lastModified: String?, status: Int,
                                headers: [String: String]) {
        guard let current = decodedEntry(for: key), cached.bodyFileNumber != nil,
              current.bodyFileNumber == cached.bodyFileNumber, current.payload == cached.data,
              current.status == cached.status, current.etag == cached.etag,
              current.lastModified == cached.lastModified else { return }
        let metadata = RevalidationMetadata(
            bodyFileNumber: Self.fileNumber(fileURL(for: key)) ?? 0,
            expiry: expiry.timeIntervalSince1970, staleUntil: staleUntil.timeIntervalSince1970,
            errorUntil: errorUntil.timeIntervalSince1970, status: status,
            etag: etag, lastModified: lastModified, headers: headers
        )
        guard let data = try? JSONEncoder().encode(metadata) else { return }
        let url = metadataURL(for: key)
        hotEntries.coordinateFileMutation {
            do {
                try data.write(to: url, options: .atomic)
                hotEntries.insert(data, for: url)
                Self.decodedEntries.remove(fileURL(for: key))
            } catch {
                Self.makeDirectory(directory)
                do {
                    try data.write(to: url, options: .atomic)
                    hotEntries.insert(data, for: url)
                    Self.decodedEntries.remove(fileURL(for: key))
                } catch {
                    guard !reportedWriteFailure else { return }
                    reportedWriteFailure = true
                    DenLog.shared.warning(.http, "disk cache \(directory.lastPathComponent) cannot refresh metadata: \(DenLog.errorClass(error))")
                }
            }
        }
    }

    /// Keep serving `cached` without asking the origin for `window`, but never past `limit`: the backoff after a
    /// failed fetch. Its stale deadlines are kept as they were, so repeated backoffs can't extend its life.
    public func hold(_ cached: Cached, for key: String, window: TimeInterval, notPast limit: Date) {
        updateMetadata(of: cached, for: key, expiry: min(time.now.addingTimeInterval(window), limit),
                       staleUntil: cached.staleUntil, errorUntil: cached.errorUntil,
                       etag: cached.etag, lastModified: cached.lastModified,
                       status: cached.status, headers: cached.headers)
    }

    /// Drop the entry for `key` — an origin that now answers it with a 401/403/404/410.
    public func remove(_ key: String) {
        let url = fileURL(for: key)
        let metadataURL = metadataURL(for: key)
        hotEntries.coordinateFileMutation {
            hotEntries.remove(url)
            hotEntries.remove(metadataURL)
            Self.decodedEntries.remove(url)
            for target in [url, metadataURL] where FileManager.default.fileExists(atPath: target.path) {
                do {
                    try FileManager.default.removeItem(at: target)
                } catch {
                    DenLog.shared.warning(.http, "disk cache: cannot remove an entry in \(directory.lastPathComponent): \(DenLog.errorClass(error))")
                }
            }
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func write(_ data: Data, for key: String, expiry: Date, staleUntil: Date, errorUntil: Date,
                       etag: String?, lastModified: String?, status: Int, headers: [String: String]) {
        var blob = Data(Self.magic)
        for stamp in [expiry, staleUntil, errorUntil] {
            withUnsafeBytes(of: stamp.timeIntervalSince1970) { blob.append(contentsOf: $0) }
        }
        withUnsafeBytes(of: UInt16(clamping: status)) { blob.append(contentsOf: $0) }
        Self.appendField(&blob, etag)
        Self.appendField(&blob, lastModified)
        let headerData = headers.isEmpty ? Data() : (try? JSONSerialization.data(withJSONObject: headers)) ?? Data()
        withUnsafeBytes(of: UInt32(clamping: headerData.count)) { blob.append(contentsOf: $0) }
        blob.append(headerData)
        blob.append(data)
        let url = fileURL(for: key)
        let metadataURL = metadataURL(for: key)
        hotEntries.coordinateFileMutation {
            do {
                try blob.write(to: url, options: .atomic)
                hotEntries.insert(blob, for: url)
                Self.decodedEntries.remove(url)
                hotEntries.remove(metadataURL)
                try? FileManager.default.removeItem(at: metadataURL)
            } catch {
                // Caches can be purged from under a running app; recreate the directory and try once more.
                Self.makeDirectory(directory)
                do {
                    try blob.write(to: url, options: .atomic)
                    hotEntries.insert(blob, for: url)
                    Self.decodedEntries.remove(url)
                    hotEntries.remove(metadataURL)
                    try? FileManager.default.removeItem(at: metadataURL)
                } catch {
                    guard !reportedWriteFailure else { return }
                    reportedWriteFailure = true
                    DenLog.shared.warning(
                        .http, "disk cache \(directory.lastPathComponent) cannot write, so keeps nothing: \(DenLog.errorClass(error))"
                    )
                }
            }
        }
    }

    /// Append a length-prefixed (`UInt16`) optional string field to the blob. A too-long validator is
    /// truncated to fit the length prefix — a corrupt validator only costs a full re-fetch, never worse.
    private static func appendField(_ blob: inout Data, _ value: String?) {
        let bytes = Array((value ?? "").utf8).prefix(Int(UInt16.max))
        let len = UInt16(bytes.count)
        withUnsafeBytes(of: len) { blob.append(contentsOf: $0) }
        blob.append(contentsOf: bytes)
    }

    public func clear() {
        hotEntries.coordinateFileMutation {
            // NSCache deliberately exposes no keys and may evict behind our back. A namespace clear is rare;
            // empty the bounded process-hot layer rather than maintain an unbounded shadow key set.
            hotEntries.removeAll()
            Self.decodedEntries.removeAll()
            try? FileManager.default.removeItem(at: directory)
            Self.makeDirectory(directory)
        }
    }

    /// Test seam: compare the process-hot answer with the authoritative atomic file without deleting either.
    func evictHotEntry(_ key: String) {
        let url = fileURL(for: key)
        hotEntries.remove(url)
        hotEntries.remove(metadataURL(for: key))
        Self.decodedEntries.remove(url)
    }

    /// Prune every den disk cache under `Caches/den` (call once at launch, off-main). The big versioned artifacts
    /// (the dataset index) live in their own directories, NOT under `den/`, so they're untouched by this.
    ///
    /// Also removes `Application Support/den`, where these stores lived before they moved to Caches: nothing
    /// reads it any more, and on a simulator or Mac it would otherwise hold its last contents for ever.
    public static func pruneAll(maxFilesPerCache: Int = 2000, maxBytesPerCache: Int = 50 * 1024 * 1024) {
        let fm = FileManager.default
        if let legacy = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("den"), fm.fileExists(atPath: legacy.path) {
            do {
                try fm.removeItem(at: legacy)
            } catch {
                DenLog.shared.warning(.http, "disk cache: cannot remove the old Application Support caches: \(DenLog.errorClass(error))")
            }
        }
        guard let dirs = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else { return }
        for dir in dirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            DiskCacheStore(directory: dir).prune(maxFiles: maxFilesPerCache, maxBytes: maxBytesPerCache)
        }
    }

    /// Cap the cache directory to `maxFiles` **and** `maxBytes`, evicting the least-recently-modified
    /// first until under BOTH bounds. The byte budget is the hard ceiling (the file cap alone can't stop
    /// a cache of unexpectedly large entries from ballooning); together they guarantee a bounded footprint
    /// regardless of entry size. Expired entries are also dropped on read. Cheap (directory metadata
    /// only). `nonisolated`: touches only the immutable `directory` + FileManager, no actor state.
    public nonisolated func prune(maxFiles: Int = 2000, maxBytes: Int = 50 * 1024 * 1024) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory,
                                                     includingPropertiesForKeys: Array(keys)) else { return }
        /// One cache file as the eviction pass sees it.
        struct Entry { let url: URL; let age: Date; let size: Int }
        let entries = urls.map { url -> Entry in
            let v = try? url.resourceValues(forKeys: keys)
            return Entry(url: url, age: v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0)
        }
        let baseURLs = Set(entries.filter { $0.url.pathExtension != "metadata" }.map(\.url))
        // Metadata is meaningful only beside its body. Purging an orphan now also prevents it from counting against
        // the namespace limits forever after an interrupted external cache cleanup.
        let orphans = entries.filter {
            $0.url.pathExtension == "metadata" && !baseURLs.contains($0.url.deletingPathExtension())
        }
        for orphan in orphans {
            hotEntries.remove(orphan.url)
            Self.decodedEntries.remove(orphan.url.deletingPathExtension())
            try? fm.removeItem(at: orphan.url)
        }
        let kept = entries.filter { entry in !orphans.contains { $0.url == entry.url } }
        var files = entries.count
        files -= orphans.count
        var bytes = kept.reduce(0) { $0 + $1.size }
        guard files > maxFiles || bytes > maxBytes else { return }
        let metadataByBase = Dictionary(uniqueKeysWithValues: kept.compactMap { entry in
            entry.url.pathExtension == "metadata" ? (entry.url.deletingPathExtension(), entry) : nil
        })
        let bodies = kept.filter { $0.url.pathExtension != "metadata" }
        for entry in bodies.sorted(by: {
            max($0.age, metadataByBase[$0.url]?.age ?? .distantPast)
                < max($1.age, metadataByBase[$1.url]?.age ?? .distantPast)
        }) {
            guard files > maxFiles || bytes > maxBytes else { break }
            hotEntries.remove(entry.url)
            Self.decodedEntries.remove(entry.url)
            try? fm.removeItem(at: entry.url)
            files -= 1
            bytes -= entry.size
            if let metadata = metadataByBase[entry.url] {
                hotEntries.remove(metadata.url)
                try? fm.removeItem(at: metadata.url)
                files -= 1
                bytes -= metadata.size
            }
        }
    }
}
