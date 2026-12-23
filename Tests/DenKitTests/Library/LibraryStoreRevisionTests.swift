import Foundation
import Testing
@testable import DenKit

/// A store's revision as callers on the concrete type see it. It once came back nil there: the protocol's extension
/// default was the async overload an async caller resolved to, ahead of the actor's own synchronous method.
@Suite("Library store revisions")
struct LibraryStoreRevisionTests {
    private static let record = LibraryStateMachine.addToWatchlist(
        LibraryRecord(id: MediaIdentifier(550, .movie), addedAt: Date(timeIntervalSince1970: 1), title: "Fight Club",
                      at: Date(timeIntervalSince1970: 0)),
        at: Date(timeIntervalSince1970: 2))

    @Test("SQLite: revision() on the concrete store moves with a write, and an unchanged store reads no rows")
    func sqlite() async throws {
        let store = try SQLiteLibraryStore(path: ":memory:")
        let before = try #require(await store.revision())
        try await store.upsert(Self.record)
        let after = try #require(await store.revision())
        #expect(after != before)
        #expect(await store.activeRecords(unlessAt: after).records == nil)
    }

    @Test("SQLite: the durable revision survives reopening, moves with every write, and differs for a new file")
    func sqliteDurable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("revision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library.sqlite").path
        var written: Int?
        do {
            let store = try SQLiteLibraryStore(path: path)
            let empty = try #require(await store.durableRevision())
            try await store.upsert(Self.record)
            written = await store.durableRevision()
            #expect(written != nil && written != empty)
        }
        let reopened = try SQLiteLibraryStore(path: path)
        #expect(await reopened.durableRevision() == written, "the same file, as it was left")
        // Another connection writing the same file moves it too, as a later launch would see.
        let other = try SQLiteLibraryStore(path: path)
        try await other.upsert(LibraryStateMachine.markWatched(Self.record, at: Date(timeIntervalSince1970: 3)))
        #expect(await reopened.durableRevision() != written)
        let fresh = try SQLiteLibraryStore(path: directory.appendingPathComponent("other.sqlite").path)
        try await fresh.upsert(Self.record)
        #expect(await fresh.durableRevision() != written, "a new file starts from its own random point")
        #expect(await InMemoryLibraryStore().durableRevision() == nil, "an in-memory store promises nothing")
    }

    @Test("KeyValueTable: a tracked table's revision moves with each write, survives reopening; untracked is nil")
    func keyValueTable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("revision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("table.sqlite").path
        var written: Int?
        do {
            let table = try KeyValueTable(path: path, table: "rows", tracksRevision: true)
            let empty = try #require(table.revision())
            try table.apply(put: [(key: "a", value: Data("1".utf8))])
            let one = try #require(table.revision())
            #expect(one != empty)
            try table.apply(put: [], delete: ["a"])
            written = table.revision()
            #expect(written != nil && written != one)
        }
        #expect(try KeyValueTable(path: path, table: "rows", tracksRevision: true).revision() == written)
        #expect(try KeyValueTable(path: ":memory:", table: "rows").revision() == nil)
    }

    @Test("in memory: revision() on the concrete store moves with a write, and an unchanged store reads no rows")
    func inMemory() async throws {
        let store = InMemoryLibraryStore()
        let before = try #require(await store.revision())
        try await store.upsert(Self.record)
        let after = try #require(await store.revision())
        #expect(after != before)
        #expect(await store.activeRecords(unlessAt: after).records == nil)
    }
}
