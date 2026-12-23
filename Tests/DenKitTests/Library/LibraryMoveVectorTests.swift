import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// den-spec's move vectors (`spec/vectors/library-v4-moves.json`, library-v4 §12 and §15 *Moves*). Den Web's
/// `keyReset.test.ts` replays the same file, so both clients move a library to the same rows.
@Suite("Library v4 move vectors (den-spec)")
struct LibraryMoveVectorTests {
    private struct Vectors: Decodable {
        struct Library: Decodable { let libraryKey: String; let id: String }
        struct Row: Decodable { let k: String; let v: String; let after: After? }
        struct After: Decodable { let k: String; let row: JSONValue?; let plaintext: String? }
        struct Case: Decodable { let name: String; let rows: [Row]; let refused: String? }
        let device: String
        let from: Library
        let to: Library
        // swiftlint:disable:next identifier_name
        let first_batch: [String: String]
        let cases: [Case]
    }

    private let vectors: Vectors

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        vectors = try JSONDecoder().decode(Vectors.self,
                                           from: Data(contentsOf: root.appending(path: "spec/vectors/library-v4-moves.json")))
    }

    private func keys(_ library: Vectors.Library) throws -> LibraryWire.Keys {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: try #require(Data(base64Encoded: library.libraryKey))))
        #expect(keys.id == library.id)
        return keys
    }

    @Test("every case moves to exactly the rows the vectors name, or is refused leaving the old library as it was")
    func moves() async throws {
        let from = try keys(vectors.from), to = try keys(vectors.to)
        let url = URL(string: "https://edge.example")!
        for vector in vectors.cases {
            let old = FakeLibraryEdge(wireMinimum: 4)
            old.state.withLock { state in
                for row in vector.rows {
                    state.head += 1
                    state.rows[row.k] = LibraryLogClient.Entry(k: row.k, seq: state.head, v: row.v)
                }
            }
            let source = try LibraryLog(store: InMemoryLibraryStore(), client: LibraryLogClient(http: old, baseURL: url, keys: from),
                                        keys: from, device: vectors.device, statePath: ":memory:")
            _ = await source.pull()

            switch await source.moving(device: vectors.device) {
            case .failure(let refusal):
                #expect(vector.refused == "update_required" && refusal == .updateRequired, "\(vector.name)")
                #expect(old.state.withLock { $0.rows.count } == vector.rows.count, "\(vector.name)")
            case .success(let move):
                #expect(vector.refused == nil, "\(vector.name)")
                let fresh = FakeLibraryEdge(missing: true)
                let destination = try LibraryLog(store: InMemoryLibraryStore(),
                                                 client: LibraryLogClient(http: fresh, baseURL: url, keys: to, member: from),
                                                 keys: to, device: vectors.device, statePath: ":memory:")
                #expect(await destination.takeMoved(move))
                #expect(fresh.state.withLock(\.firstBatchMinimum) == vectors.first_batch["x-den-wire-min"])
                #expect(fresh.state.withLock(\.firstBatchMember) == vectors.first_batch["x-den-library-member"])
                let stored = fresh.state.withLock(\.rows)
                let expected = vector.rows.compactMap(\.after)
                #expect(Set(stored.keys) == Set(expected.map(\.k)), "\(vector.name)")
                for after in expected {
                    let row = try #require(stored[after.k], "\(vector.name): \(after.k)")
                    if let plaintext = after.plaintext {
                        #expect(try LibraryWire.open(k: after.k, v: row.v, keys: to) == LibraryWire.fromBase64url(plaintext))
                    } else {
                        let want = try JSONDecoder().decode(WireRow.self, from: JSONEncoder().encode(after.row))
                        #expect(LibraryWire.openEntry(k: after.k, v: row.v, keys: to) == .row(want), "\(vector.name): \(after.k)")
                    }
                }
            }
        }
    }
}
