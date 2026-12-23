import CryptoKit
import Foundation
import Testing
@testable import DenKit

struct LibraryLogFixtureRetirementError: Error, CustomStringConvertible {
    let retainedLogCount: Int

    var description: String {
        "Library log fixture still has \(retainedLogCount) retained log(s)"
    }
}

@MainActor
private final class WeakLibraryLog {
    weak var value: LibraryLog?

    init(_ value: LibraryLog) {
        self.value = value
    }
}

@MainActor
final class LibraryLogFixture {
    let root: URL
    let statePath: String
    private var logs: [LibraryLog] = []

    init(prefix: String) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        statePath = root.appendingPathComponent("library.sqlite").path
    }

    func log(_ make: (String) throws -> LibraryLog) rethrows -> LibraryLog {
        let log = try make(statePath)
        logs.append(log)
        return log
    }

    func observe(_ log: LibraryLog) {
        logs.append(log)
    }

    fileprivate func retirement() -> LibraryLogFixtureRetirement {
        let retirement = LibraryLogFixtureRetirement(logs: logs, root: root)
        logs.removeAll()
        return retirement
    }
}

@MainActor
fileprivate struct LibraryLogFixtureRetirement {
    private let logs: [WeakLibraryLog]
    private let root: URL

    init(logs: [LibraryLog], root: URL) {
        self.logs = logs.map(WeakLibraryLog.init)
        self.root = root
    }

    func remove(timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while logs.contains(where: { $0.value != nil }), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let retainedLogCount = logs.count { $0.value != nil }
        guard retainedLogCount == 0 else {
            throw LibraryLogFixtureRetirementError(retainedLogCount: retainedLogCount)
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.removeItem(at: root)
    }
}

@MainActor
func withLibraryLogFixture<Value>(
    prefix: String,
    operation: @MainActor (LibraryLogFixture) async throws -> Value
) async throws -> Value {
    var fixture: LibraryLogFixture? = try LibraryLogFixture(prefix: prefix)
    let result: Result<Value, any Error>
    do {
        result = .success(try await operation(fixture!))
    } catch {
        result = .failure(error)
    }
    let retirement = fixture!.retirement()
    fixture = nil
    do {
        try await retirement.remove()
    } catch {
        if case let .failure(operationError) = result {
            Issue.record("Library log fixture cleanup also failed: \(error)")
            throw operationError
        }
        throw error
    }
    return try result.get()
}

@MainActor
@Suite("Library log fixture retirement")
struct LibraryLogFixtureTests {
    @Test("cleanup refuses to unlink a retained LibraryLog")
    func retainedLogBlocksRemoval() async throws {
        var fixture: LibraryLogFixture? = try LibraryLogFixture(prefix: "retained-library-log")
        let root = fixture!.root
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        var log: LibraryLog? = try fixture!.log { path in
            let client = LibraryLogClient(http: FakeLibraryEdge(),
                                          baseURL: URL(string: "https://edge.example")!, keys: keys)
            return try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                                  device: "aaaaaaaaaaaaaaaa", statePath: path)
        }
        #expect(log != nil)
        let retirement = fixture!.retirement()
        fixture = nil

        await #expect(throws: LibraryLogFixtureRetirementError.self) {
            try await retirement.remove(timeout: .zero)
        }
        #expect(FileManager.default.fileExists(atPath: root.path),
                "refused cleanup must preserve the database and its WAL/SHM sidecars")

        log = nil
        try await retirement.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
