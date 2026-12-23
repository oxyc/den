import DenKit
import Foundation
import Testing

@MainActor
protocol SQLiteBackedTestFixture {
    var sqliteFixtureOwners: [AnyObject] { get }
    var retireSQLiteFixture: () async -> Void { get }
    var removeSQLiteFixture: () throws -> Void { get }
}

extension SQLiteBackedTestFixture {
    var retireSQLiteFixture: () async -> Void { {} }
}

struct SQLiteFixtureRetirementError: Error, CustomStringConvertible {
    let ownerTypes: [String]

    var description: String {
        "SQLite fixture still has retained owners: \(ownerTypes.joined(separator: ", "))"
    }
}

@MainActor
private final class WeakSQLiteFixtureOwner {
    weak var value: AnyObject?
    let typeName: String

    init(_ value: AnyObject) {
        self.value = value
        typeName = String(reflecting: type(of: value))
    }
}

@MainActor
struct SQLiteFixtureRetirement {
    private let owners: [WeakSQLiteFixtureOwner]
    private let cleanup: () throws -> Void

    init(owners: [AnyObject], cleanup: @escaping () throws -> Void) {
        self.owners = owners.map(WeakSQLiteFixtureOwner.init)
        self.cleanup = cleanup
    }

    func remove(timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while owners.contains(where: { $0.value != nil }), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let retained = owners.filter { $0.value != nil }.map(\.typeName)
        guard retained.isEmpty else {
            throw SQLiteFixtureRetirementError(ownerTypes: retained)
        }
        try cleanup()
    }
}

@MainActor
func withRetiredSQLiteFixture<Fixture: SQLiteBackedTestFixture, Value>(
    _ makeFixture: () throws -> Fixture,
    operation: @MainActor (Fixture) async throws -> Value
) async throws -> Value {
    let run = try await runSQLiteFixture(makeFixture, operation: operation)
    do {
        try await run.retirement.remove()
    } catch {
        if case let .failure(operationError) = run.result {
            Issue.record("SQLite fixture cleanup also failed: \(error)")
            throw operationError
        }
        throw error
    }
    return try run.result.get()
}

@MainActor
func withRetiredSQLiteFixture<Fixture: SQLiteBackedTestFixture, Value>(
    _ makeFixture: () async throws -> Fixture,
    operation: @MainActor (Fixture) async throws -> Value
) async throws -> Value {
    let run = try await runSQLiteFixture(makeFixture, operation: operation)
    do {
        try await run.retirement.remove()
    } catch {
        if case let .failure(operationError) = run.result {
            Issue.record("SQLite fixture cleanup also failed: \(error)")
            throw operationError
        }
        throw error
    }
    return try run.result.get()
}

@MainActor
private func runSQLiteFixture<Fixture: SQLiteBackedTestFixture, Value>(
    _ makeFixture: () throws -> Fixture,
    operation: @MainActor (Fixture) async throws -> Value
) async throws -> (result: Result<Value, Error>, retirement: SQLiteFixtureRetirement) {
    var fixture: Fixture? = try makeFixture()
    let result: Result<Value, Error>
    do { result = .success(try await operation(fixture!)) }
    catch { result = .failure(error) }
    let retirement = SQLiteFixtureRetirement(
        owners: fixture!.sqliteFixtureOwners,
        cleanup: fixture!.removeSQLiteFixture
    )
    do {
        let retire = fixture!.retireSQLiteFixture
        await retire()
    }
    fixture = nil
    return (result, retirement)
}

@MainActor
private func runSQLiteFixture<Fixture: SQLiteBackedTestFixture, Value>(
    _ makeFixture: () async throws -> Fixture,
    operation: @MainActor (Fixture) async throws -> Value
) async throws -> (result: Result<Value, Error>, retirement: SQLiteFixtureRetirement) {
    var fixture: Fixture? = try await makeFixture()
    let result: Result<Value, Error>
    do { result = .success(try await operation(fixture!)) }
    catch { result = .failure(error) }
    let retirement = SQLiteFixtureRetirement(
        owners: fixture!.sqliteFixtureOwners,
        cleanup: fixture!.removeSQLiteFixture
    )
    do {
        let retire = fixture!.retireSQLiteFixture
        await retire()
    }
    fixture = nil
    return (result, retirement)
}

func removeSQLiteFixtureRoot(_ root: URL) throws {
    guard FileManager.default.fileExists(atPath: root.path) else { return }
    try FileManager.default.removeItem(at: root)
}

@MainActor
final class SQLiteFixtureOwners {
    private var values: [AnyObject] = []
    private var retirements: [@MainActor () async -> Void] = []

    func observe(_ value: AnyObject, retiring: @escaping @MainActor () async -> Void) {
        values.append(value)
        retirements.append(retiring)
    }

    var observed: [AnyObject] { values }

    func retire() async {
        let pending = retirements
        retirements.removeAll()
        for retirement in pending { await retirement() }
        values.removeAll()
    }
}

@MainActor
final class SQLiteTestRoot: SQLiteBackedTestFixture {
    let root: URL
    private var owners: [AnyObject] = []
    private var ownerRetirements: [@MainActor () async -> Void] = []
    var beforeReleasingOwners: @MainActor () async -> Void = {}
    private let removal: () throws -> Void

    init(prefix: String, afterRemoval: @escaping () -> Void = {}) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let root = root
        removal = {
            defer { afterRemoval() }
            try removeSQLiteFixtureRoot(root)
        }
    }

    func observe(_ owner: AnyObject) {
        owners.append(owner)
    }

    func observe(_ owner: AnyObject, retiring: @escaping @MainActor () async -> Void) {
        owners.append(owner)
        ownerRetirements.append(retiring)
    }

    var sqliteFixtureOwners: [AnyObject] { owners }

    var retireSQLiteFixture: () async -> Void {
        { [weak self] in
            guard let self else { return }
            await beforeReleasingOwners()
            let retirements = ownerRetirements
            ownerRetirements.removeAll()
            for retirement in retirements { await retirement() }
            owners.removeAll()
        }
    }

    var removeSQLiteFixture: () throws -> Void { removal }
}

private actor RetainedSQLiteTaskGate {
    enum WaitError: Error { case timedOut }

    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Error>?
    private var enteredTimeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func hold() async {
        entered = true
        enteredTimeout?.cancel()
        enteredTimeout = nil
        enteredWaiter?.resume()
        enteredWaiter = nil
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered(timeout: Duration = .seconds(10)) async throws {
        guard !entered else { return }
        try await withCheckedThrowingContinuation { waiter in
            enteredWaiter = waiter
            enteredTimeout = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                timeoutWaitingForEntry()
            }
        }
    }

    private func timeoutWaitingForEntry() {
        enteredWaiter?.resume(throwing: WaitError.timedOut)
        enteredWaiter = nil
        enteredTimeout = nil
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
@Suite("SQLite test fixture retirement")
struct SQLiteFixtureRetirementTests {
    @Test("cleanup refuses to unlink a real SQLite store retained by unfinished work")
    func retainedTaskBlocksDeletionUntilReleased() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-retained-sqlite-task-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("library.sqlite").path
        let gate = RetainedSQLiteTaskGate()
        var task: Task<Void, Never>?
        let retirement: SQLiteFixtureRetirement
        let entryError: Error?
        do {
            let store = try SQLiteLibraryStore(path: path)
            task = Task.detached(priority: .high) {
                await gate.hold()
                _ = await store.item(MediaIdentifier(550, .movie))
            }
            retirement = SQLiteFixtureRetirement(owners: [store]) {
                try removeSQLiteFixtureRoot(root)
            }
            do {
                try await gate.waitUntilEntered()
                entryError = nil
            } catch {
                entryError = error
            }
        }
        if let entryError {
            await gate.release()
            await task?.value
            task = nil
            do {
                try await retirement.remove()
            } catch {
                Issue.record("SQLite fixture cleanup also failed: \(error)")
            }
            throw entryError
        }

        await #expect(throws: SQLiteFixtureRetirementError.self) {
            try await retirement.remove(timeout: .zero)
        }
        #expect(FileManager.default.fileExists(atPath: path),
                "refused cleanup must preserve the database and any live journals")

        await gate.release()
        await task?.value
        task = nil
        try await retirement.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
