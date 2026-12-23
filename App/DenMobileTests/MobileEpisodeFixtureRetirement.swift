import DenLibraryClient
import Foundation
import Testing

@MainActor
final class WeakEpisodeLibraryReference {
    weak var value: EpisodeLibraryModel?

    init(_ value: EpisodeLibraryModel? = nil) {
        self.value = value
    }
}

struct EpisodeFixtureRetirementError: Error, CustomStringConvertible {
    let root: URL

    var description: String {
        "episode fixture still retains its SQLite store at \(root.path)"
    }
}

@MainActor
func removeEpisodeFixtureRoot(
    _ root: URL, afterReleasing retainedStore: WeakEpisodeLibraryReference,
    timeout: Duration = .seconds(2)
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while retainedStore.value != nil, clock.now < deadline {
        if Task.isCancelled {
            // Teardown still owns the database after test cancellation. Poll on an uncancelled child instead of
            // spinning until the timeout because a cancelled task's sleep returns immediately.
            await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value
        } else {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    guard retainedStore.value == nil else {
        throw EpisodeFixtureRetirementError(root: root)
    }
    try FileManager.default.removeItem(at: root)
}

@MainActor
func withRetiredEpisodeFixture<Value>(
    prefix: String, deviceID: String,
    operation: @MainActor (EpisodeLibraryModel) async throws -> Value
) async throws -> Value {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let retainedStore = WeakEpisodeLibraryReference()
    let run = await runEpisodeFixture(
        root: root, deviceID: deviceID, retainedStore: retainedStore, operation: operation
    )
    do {
        try await removeEpisodeFixtureRoot(root, afterReleasing: retainedStore)
    } catch {
        if case let .failure(operationError) = run {
            Issue.record("Episode fixture cleanup also failed: \(error)")
            throw operationError
        }
        throw error
    }
    return try run.get()
}

@MainActor
private func runEpisodeFixture<Value>(
    root: URL, deviceID: String, retainedStore: WeakEpisodeLibraryReference,
    operation: @MainActor (EpisodeLibraryModel) async throws -> Value
) async -> Result<Value, Error> {
    do {
        var episodes: EpisodeLibraryModel? = try EpisodeLibraryModel(
            path: root.appendingPathComponent("episodes.sqlite").path, deviceID: deviceID
        )
        retainedStore.value = episodes
        let result: Result<Value, Error>
        do { result = .success(try await operation(episodes!)) } catch { result = .failure(error) }
        episodes!.setRuntimeActive(false)
        episodes = nil
        return result
    } catch {
        return .failure(error)
    }
}
