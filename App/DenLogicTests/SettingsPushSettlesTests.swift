import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// den-edge's `/lib` record log in memory for a v4 library: per-row compare-and-set on `base`, one sequence counter,
/// and the wire minimum on every answer. Counts the writes that land, so a test can see a push that should send
/// nothing.
final class V4Edge: HTTPClient, @unchecked Sendable {
    private struct Row { let k: String; let seq: Int; let v: String }
    private let lock = NSLock()
    private var rows: [String: Row] = [:]
    private var head = 0
    private var landed = 0
    private var failBatch = false
    private var history: [Row] = []
    private var serveHistory = false
    private var requests: [(method: String, path: String)] = []

    var writes: Int { lock.withLock { landed } }
    var recordedRequests: [(method: String, path: String)] { lock.withLock { requests } }
    func setBatchFailure(_ failed: Bool) { lock.withLock { failBatch = failed } }
    func appendReceiptTail(_ tail: [(k: String, v: String)]) {
        lock.withLock {
            serveHistory = true
            for item in tail {
                head += 1
                let row = Row(k: item.k, seq: head, v: item.v)
                rows[item.k] = row
                history.append(row)
            }
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let shouldFail = lock.withLock {
            requests.append((request.httpMethod ?? "GET", url.path))
            return failBatch && url.path.hasSuffix("/batch")
        }
        if shouldFail { throw URLError(.timedOut) }
        let body: [String: Any] = lock.withLock {
            if url.path.hasSuffix("/changes") {
                let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "since" }?.value.flatMap { Int($0) } ?? 0
                let limit = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "limit" }?.value.flatMap { Int($0) } ?? 500
                let available = (serveHistory ? history : Array(rows.values))
                    .filter { $0.seq > since }.sorted { $0.seq < $1.seq }
                let entries = available.prefix(limit)
                    .map { ["k": $0.k, "seq": $0.seq, "v": $0.v] as [String: Any] }
                return ["entries": entries, "head": head, "more": available.count > entries.count,
                        "generation": "gen1"]
            }
            guard url.path.hasSuffix("/batch") else { return [:] }
            let sent = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())
                as? [String: [[String: Any]]])?["writes"] ?? []
            var applied: [[String: Any]] = [], conflicts: [[String: Any]] = []
            for write in sent {
                guard let k = write["k"] as? String, let base = write["base"] as? Int,
                      let v = write["v"] as? String else { continue }
                guard (rows[k]?.seq ?? 0) == base else {
                    conflicts.append(["k": k, "seq": rows[k]?.seq ?? 0, "v": rows[k]?.v ?? NSNull()])
                    continue
                }
                head += 1
                landed += 1
                rows[k] = Row(k: k, seq: head, v: v)
                history.append(Row(k: k, seq: head, v: v))
                applied.append(["k": k, "seq": head])
            }
            return ["head": head, "applied": applied, "conflicts": conflicts, "generation": "gen1"]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["x-den-wire-min": "4"])!
        return (try JSONSerialization.data(withJSONObject: body), response)
    }
}

private final class Keychain: SecureStore, @unchecked Sendable {
    var values: [SecretKey: String] = [:]
    func string(for key: SecretKey) -> String? { values[key] }
    func set(_ value: String?, for key: SecretKey) -> Bool { values[key] = value; return true }
    func removeAll() { values = [:] }
}

/// A push that has nothing new to say writes nothing.
@MainActor
@Suite("Settings rows settle after one push")
struct SettingsPushSettlesTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))

    @Test("a TV stages nothing on the pushes after its first")
    func test_laterPushesSendNothing() async throws {
        let edge = V4Edge()
        let defaults = try #require(UserDefaults(suiteName: "settings-settle-\(UUID())"))
        let device = "abcdef0123456789"
        defaults.set(device, forKey: LibraryDevices.deviceIDKey)
        defaults.set(true, forKey: "den.hideAnime")
        let devices = LibraryDevices(defaults: defaults)
        let keychain = Keychain()
        keychain.values[.tmdbAPIKey] = "tmdb-key"
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain,
                                       trust: TrustedKeyStore(defaults: defaults), devices: devices) { _ in }
        let client = LibraryLogClient(http: edge, baseURL: try #require(URL(string: "https://edge.example")), keys: keys)
        let tv = try LibraryLog(store: InMemoryLibraryStore(), settings: bridge, client: client, keys: keys,
                                device: device, statePath: ":memory:")
        await tv.sync()
        let first = edge.writes
        #expect(first > 0, "the first push writes the TV's settings")
        for _ in 0..<10 { await tv.sync() }
        #expect(edge.writes == first, "nothing changed, so nothing went out again")
    }

    @Test("a setting is delivered only after an authenticated exact value-and-clock readback")
    func exactSettingDeliveryReceipt() async throws {
        let edge = V4Edge()
        let defaults = try #require(UserDefaults(suiteName: "settings-receipt-\(UUID())"))
        let keychain = Keychain()
        let pin = ParentalControls.hashPIN("1234", salt: Data(repeating: 3, count: 16))
        keychain.values[.parentalPIN] = pin
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }
        let client = LibraryLogClient(http: edge, baseURL: try #require(URL(string: "https://edge.example")),
                                      keys: keys)
        let tv = try LibraryLog(store: InMemoryLibraryStore(), settings: bridge, client: client, keys: keys,
                                device: "abcdef0123456789", statePath: ":memory:")

        edge.setBatchFailure(true)
        await tv.sync()
        #expect(await tv.confirmSettingDelivery(group: "keys", key: "parentalPIN",
                                                expected: .string(pin)) == false)

        edge.setBatchFailure(false)
        await tv.sync()
        #expect(await tv.confirmSettingDelivery(group: "keys", key: "parentalPIN", expected: .string(pin)))
        #expect(await tv.confirmSettingDelivery(group: "keys", key: "parentalPIN",
                                                expected: .string("different")) == false)
        let requests = edge.recordedRequests
        #expect(requests.contains { $0.method == "POST" && $0.path.hasSuffix("/batch") })
        #expect(requests.last?.method == "GET" && requests.last?.path.hasSuffix("/changes") == true)
    }

    @Test("a later PIN replacement beyond the first receipt page fails closed")
    func paginatedSettingDeliveryReceipt() async throws {
        let edge = V4Edge()
        let defaults = try #require(UserDefaults(suiteName: "settings-receipt-pages-\(UUID())"))
        let keychain = Keychain()
        let expected = ParentalControls.hashPIN("1234", salt: Data(repeating: 3, count: 16))
        keychain.values[.parentalPIN] = expected
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }
        let client = LibraryLogClient(http: edge, baseURL: try #require(URL(string: "https://edge.example")),
                                      keys: keys)
        let tv = try LibraryLog(store: InMemoryLibraryStore(), settings: bridge, client: client, keys: keys,
                                device: "abcdef0123456789", statePath: ":memory:")
        await tv.sync()

        var tail: [(k: String, v: String)] = []
        for index in 0..<500 {
            let row = SettingsRow(schema: 2, name: "receipt-noise-\(index)", values: [:])
            tail.append(try LibraryWire.seal(.settings(row), keys: keys))
        }
        let replacement = ParentalControls.hashPIN("5678", salt: Data(repeating: 4, count: 16))
        let conflict = SettingsRow(schema: 2, name: "keys", values: [
            "parentalPIN": WireStamped(.string(replacement), at: WireStamp(t: 9_999, c: 0, d: "remote")),
        ])
        tail.append(try LibraryWire.seal(.settings(conflict), keys: keys))
        edge.appendReceiptTail(tail)

        #expect(await tv.confirmSettingDelivery(group: "keys", key: "parentalPIN",
                                                expected: .string(expected)) == false)
        let receiptReads = edge.recordedRequests.filter { $0.method == "GET" && $0.path.hasSuffix("/changes") }
        #expect(receiptReads.count >= 3, "the initial sync plus both receipt pages were read")
    }
}
