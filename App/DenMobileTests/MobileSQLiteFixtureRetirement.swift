import DenKit
import DenLibraryClient
import Foundation
import Testing

@MainActor
protocol MobileSQLiteBackedTestFixture {
    var sqliteFixtureOwners: [AnyObject] { get }
    var retireSQLiteFixture: () async -> Void { get }
    var removeSQLiteFixture: () throws -> Void { get }
}

extension MobileSQLiteBackedTestFixture {
    var retireSQLiteFixture: () async -> Void { {} }
}

struct MobileSQLiteFixtureRetirementError: Error, CustomStringConvertible {
    let ownerTypes: [String]

    var description: String {
        "mobile SQLite fixture still has retained owners: \(ownerTypes.joined(separator: ", "))"
    }
}

@MainActor
private final class WeakMobileSQLiteFixtureOwner {
    weak var value: AnyObject?
    let typeName: String

    init(_ value: AnyObject) {
        self.value = value
        typeName = String(reflecting: type(of: value))
    }
}

@MainActor
struct MobileSQLiteFixtureRetirement {
    private let owners: [WeakMobileSQLiteFixtureOwner]
    private let cleanup: () throws -> Void

    init(owners: [AnyObject], cleanup: @escaping () throws -> Void) {
        self.owners = owners.map(WeakMobileSQLiteFixtureOwner.init)
        self.cleanup = cleanup
    }

    func remove(timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while owners.contains(where: { $0.value != nil }), clock.now < deadline {
            if Task.isCancelled {
                await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let retained = owners.filter { $0.value != nil }.map(\.typeName)
        guard retained.isEmpty else {
            throw MobileSQLiteFixtureRetirementError(ownerTypes: retained)
        }
        try cleanup()
    }
}

@MainActor
func withRetiredMobileSQLiteFixture<Fixture: MobileSQLiteBackedTestFixture, Value>(
    _ makeFixture: () async throws -> Fixture,
    operation: @MainActor (Fixture) async throws -> Value
) async throws -> Value {
    var fixture: Fixture? = try await makeFixture()
    let result: Result<Value, Error>
    do { result = .success(try await operation(fixture!)) } catch { result = .failure(error) }
    let retirement = MobileSQLiteFixtureRetirement(
        owners: fixture!.sqliteFixtureOwners,
        cleanup: fixture!.removeSQLiteFixture
    )
    let retire = fixture!.retireSQLiteFixture
    await retire()
    fixture = nil
    do {
        try await retirement.remove()
    } catch {
        if case let .failure(operationError) = result {
            Issue.record("Mobile SQLite fixture cleanup also failed: \(error)")
            throw operationError
        }
        throw error
    }
    return try result.get()
}

@MainActor
@Suite("Mobile SQLite fixture retirement")
struct MobileSQLiteFixtureRetirementTests {
    @Test("cleanup preserves a real database until every registered owner releases it")
    func retainedOwnerBlocksDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-retained-sqlite-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("library.sqlite").path
        var store: SQLiteLibraryStore? = try SQLiteLibraryStore(path: path)
        let retirement = MobileSQLiteFixtureRetirement(owners: [store!]) {
            try FileManager.default.removeItem(at: root)
        }

        await #expect(throws: MobileSQLiteFixtureRetirementError.self) {
            try await retirement.remove(timeout: .zero)
        }
        #expect(FileManager.default.fileExists(atPath: path))

        store = nil
        try await retirement.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("cancelled cleanup stays bounded while a registered owner survives")
    func cancelledCleanupWaitsWithoutSpinning() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-cancelled-sqlite-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("library.sqlite").path
        var store: SQLiteLibraryStore? = try SQLiteLibraryStore(path: path)
        let retirement = MobileSQLiteFixtureRetirement(owners: [store!]) {
            try FileManager.default.removeItem(at: root)
        }
        let gate = MobileSQLiteFixtureRetirementGate()
        var cleanupFinished = false
        let cleanup: Task<Result<Void, Error>, Never> = Task { @MainActor in
            await gate.hold()
            defer { cleanupFinished = true }
            do {
                try await retirement.remove(timeout: .milliseconds(100))
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        await gate.waitUntilEntered()

        let clock = ContinuousClock()
        let started = clock.now
        cleanup.cancel()
        await gate.release()
        try? await Task.sleep(for: .milliseconds(10))
        #expect(!cleanupFinished,
                "cancelled cleanup must suspend between ownership checks instead of busy-spinning")

        switch await cleanup.value {
        case .success:
            Issue.record("cleanup must reject a SQLite fixture whose registered owner survived cancellation")
        case let .failure(error):
            #expect(error is MobileSQLiteFixtureRetirementError)
        }
        let elapsed = started.duration(to: clock.now)
        #expect(elapsed >= .milliseconds(50), "cancellation must not bypass the bounded ownership wait")
        #expect(elapsed < .seconds(1), "cancelled fixture retirement must remain bounded")
        #expect(FileManager.default.fileExists(atPath: path),
                "cancelled cleanup must preserve SQLite while a registered owner survives")

        store = nil
        try await retirement.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

private actor MobileSQLiteFixtureRetirementGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async {
        while !entered { await Task.yield() }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
