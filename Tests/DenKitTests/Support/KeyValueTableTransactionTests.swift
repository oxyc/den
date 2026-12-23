import Foundation
import Testing
@testable import DenKit

/// `KeyValueTable.transaction`: one user action's writes as one commit, all or nothing.
@Suite("KeyValueTable transactions")
struct KeyValueTableTransactionTests {
    private struct Boom: Error {}

    private static func row(_ text: String) -> (key: String, value: Data) { (key: text, value: Data(text.utf8)) }

    private static func withFile(_ body: (String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory.appendingPathComponent("table.sqlite").path)
    }

    @Test("writes inside a transaction reach other connections together, when it ends")
    func commitsOnceAtTheEnd() throws {
        try Self.withFile { path in
            let table = try KeyValueTable(path: path, table: "rows")
            let reader = try KeyValueTable(path: path, table: "rows")
            try table.transaction {
                try table.apply(put: [Self.row("a")])
                try table.apply(put: [Self.row("b")], delete: [])
                #expect(reader.all().isEmpty, "nothing is committed before the outermost scope ends")
            }
            #expect(Set(reader.all().keys) == ["a", "b"])
        }
    }

    @Test("a throw out of the transaction rolls every write in it back")
    func rollsBackWhole() throws {
        let table = try KeyValueTable(path: ":memory:", table: "rows")
        try table.apply(put: [Self.row("kept")])
        #expect(throws: Boom.self) {
            try table.transaction {
                try table.apply(put: [Self.row("a")])
                try table.apply(put: [], delete: ["kept"])
                throw Boom()
            }
        }
        #expect(Set(table.all().keys) == ["kept"])
    }

    @Test("a nested scope that throws undoes only its own writes")
    func nestedScopeIsASavepoint() throws {
        let table = try KeyValueTable(path: ":memory:", table: "rows")
        let value = try table.transaction { () throws -> Int in
            try table.apply(put: [Self.row("a")])
            try? table.transaction {
                try table.apply(put: [Self.row("b")])
                throw Boom()
            }
            try table.apply(put: [Self.row("c")])
            return 7
        }
        #expect(value == 7)
        #expect(Set(table.all().keys) == ["a", "c"])
    }

    @Test("an exact-key durable check reads one primary-key row from a large receipt table")
    func exactKeyRead() throws {
        let table = try KeyValueTable(path: ":memory:", table: "rows")
        let neighbors = (0..<10_000).map { Self.row("receipt-\($0)") }
        try table.apply(put: neighbors + [(key: "wanted", value: Data("exact".utf8))])

        #expect(try table.read("wanted") == Data("exact".utf8))
        #expect(try table.read("absent") == nil)
    }

    @Test("another thread's write waits for the transaction instead of joining it")
    func otherThreadsWait() throws {
        try Self.withFile { path in
            let table = try KeyValueTable(path: path, table: "rows")
            let entered = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                entered.wait()
                try? table.apply(put: [Self.row("other")])
                done.signal()
            }
            #expect(throws: Boom.self) {
                try table.transaction {
                    try table.apply(put: [Self.row("mine")])
                    entered.signal()
                    Thread.sleep(forTimeInterval: 0.05)
                    throw Boom()
                }
            }
            done.wait()
            #expect(Set(table.all().keys) == ["other"], "the rollback took only this transaction's write")
        }
    }
}
