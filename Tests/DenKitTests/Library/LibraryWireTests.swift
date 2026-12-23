import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// den-spec's vectors (the `spec/` submodule). Den Web's wire.ts runs the same ones, so passing both means the TV
/// and the browser read and write the same rows.
@Suite("Library wire v2 (den-spec)")
struct LibraryWireTests {
    private struct LibraryVectors: Decodable {
        struct Derived: Decodable { let id: String; let token: String; let member: String }
        struct Row: Decodable { let name: String; let k: String; let nonce: String; let plaintext: String; let v: String }
        let libraryKey: String
        let derived: Derived
        let rows: [Row]
    }

    private struct ClockCase: Decodable {
        let last: WireStamp
        let now: Int64
        let issued: WireStamp
        let seen: WireStamp?
    }

    private static func spec(_ file: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appending(path: "spec/vectors/\(file)"))
    }

    private let vectors: LibraryVectors
    private let keys: LibraryWire.Keys

    init() throws {
        vectors = try JSONDecoder().decode(LibraryVectors.self, from: Self.spec("library-v2.json"))
        keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: try #require(LibraryWire.fromHex(vectors.libraryKey))))
    }

    @Test("derives the library id, write token, and separate member proof")
    func test_derivedKeys() {
        #expect(keys.id == vectors.derived.id)
        #expect(keys.token == vectors.derived.token)
        #expect(keys.member == vectors.derived.member)
    }

    @Test("seals each vector row to the same k and v, and opens it back")
    func test_sealAndOpen() throws {
        for row in vectors.rows {
            let nonce = try AES.GCM.Nonce(data: try #require(LibraryWire.fromHex(row.nonce)))
            let sealed = try LibraryWire.seal(Data(row.plaintext.utf8), name: row.name, keys: keys, nonce: nonce)
            #expect(sealed.k == row.k)
            #expect(sealed.v == row.v)
            #expect(try LibraryWire.open(k: row.k, v: row.v, keys: keys) == Data(row.plaintext.utf8))
            #expect(try LibraryWire.openRow(k: row.k, v: row.v, keys: keys).name == row.name)
        }
    }

    @Test("a row decodes and re-encodes to the same JSON")
    func test_rowRoundTrip() throws {
        for row in vectors.rows {
            let decoded = try LibraryWire.openRow(k: row.k, v: row.v, keys: keys)
            let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary
            let original = try JSONSerialization.jsonObject(with: Data(row.plaintext.utf8)) as? NSDictionary
            #expect(reencoded == original)
        }
    }

    @Test("refuses a row moved to another key, or under another library key")
    func test_refusals() throws {
        let (first, second) = (vectors.rows[0], vectors.rows[1])
        #expect(throws: LibraryWire.WireError.decryptFailed) { try LibraryWire.open(k: second.k, v: first.v, keys: keys) }
        let stranger = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(count: 32)))
        #expect(throws: LibraryWire.WireError.decryptFailed) { try LibraryWire.open(k: first.k, v: first.v, keys: stranger) }
    }

    @Test("merges each den-spec case the same in either order")
    func test_mergeCases() throws {
        let file = try #require(try JSONSerialization.jsonObject(with: Self.spec("merge-v2.json")) as? [String: Any])
        let base = try #require(file["base"] as? [String: Any])
        func row(_ overrides: Any?) throws -> TitleRow {
            let fields = base.merging(try #require(overrides as? [String: Any])) { _, override in override }
            return try JSONDecoder().decode(TitleRow.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        for merge in try #require(file["merge"] as? [[String: Any]]) {
            let (lhs, rhs, merged) = (try row(merge["a"]), try row(merge["b"]), try row(merge["merged"]))
            #expect(try TitleRow.merge(lhs, rhs) == merged, "\(merge["case"] ?? "")")
            #expect(try TitleRow.merge(rhs, lhs) == merged, "\(merge["case"] ?? "")")
        }
    }

    @Test("merges each den-spec settings case the same in either order, a cleared setting as null")
    func test_settingsMergeCases() throws {
        let file = try #require(try JSONSerialization.jsonObject(with: Self.spec("merge-v2.json")) as? [String: Any])
        let cases = try #require(file["settings"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for merge in cases {
            let rows = try ["a", "b", "merged"].map { side in
                try JSONDecoder().decode(SettingsRow.self, from: JSONSerialization.data(withJSONObject: merge[side] ?? [:]))
            }
            #expect(try SettingsRow.merge(rows[0], rows[1]) == rows[2], "\(merge["case"] ?? "")")
            #expect(try SettingsRow.merge(rows[1], rows[0]) == rows[2], "\(merge["case"] ?? "")")
            let reencoded = try JSONDecoder().decode(SettingsRow.self, from: JSONEncoder().encode(rows[2]))
            #expect(reencoded == rows[2])
        }
    }

    @Test("the clock issues what each den-spec case expects")
    func test_clockCases() throws {
        let file = try #require(try JSONSerialization.jsonObject(with: Self.spec("merge-v2.json")) as? [String: Any])
        let cases = try JSONDecoder().decode([ClockCase].self,
                                             from: JSONSerialization.data(withJSONObject: file["clock"] ?? []))
        #expect(!cases.isEmpty)
        for clockCase in cases {
            var clock = HybridClock(device: clockCase.issued.d, last: clockCase.last)
            if let seen = clockCase.seen { clock.see(seen) }
            #expect(try clock.issue(atMilliseconds: clockCase.now) == clockCase.issued)
        }
    }

    @Test("fields this build doesn't know survive a round trip, and a merge keeps the newer version's")
    func test_unknownFields() throws {
        let plaintext = try #require(vectors.rows.first?.plaintext)
        var fields = try #require(try JSONSerialization.jsonObject(with: Data(plaintext.utf8)) as? [String: Any])
        fields["future"] = ["nested": [1, "two", NSNull()]]
        let older = try JSONDecoder().decode(TitleRow.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(older.unknown["future"] == .object(["nested": .array([.number(1), .string("two"), .null])]))
        let again = try JSONDecoder().decode(TitleRow.self, from: JSONEncoder().encode(older))
        #expect(again == older)

        var newer = older
        newer.status = WireStamped(.watched, at: WireStamp(t: 1_800_000_000_000, c: 0, d: "bbbb"))
        newer.unknown["future"] = .string("newer")
        #expect(try TitleRow.merge(older, newer).unknown["future"] == .string("newer"))
        #expect(try TitleRow.merge(newer, older).unknown["future"] == .string("newer"))
    }
}
