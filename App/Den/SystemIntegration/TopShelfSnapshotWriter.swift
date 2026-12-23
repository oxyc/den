import DenKit
import Foundation
import Darwin

/// Staging is concurrent and off-main; only the tiny final rename/unlink is serialized. Reserving before a
/// build starts also orders same-profile builds that finish in reverse. The sequence lock never encloses an await
/// or fallback filesystem synchronization.
final class TopShelfSnapshotWriter: @unchecked Sendable {
    private enum CommitDisposition: Equatable { case unchanged, replaced }

    enum CommitError: LocalizedError {
        case readbackMismatch

        var errorDescription: String? {
            switch self {
            case .readbackMismatch: "the committed snapshot did not pass reader validation"
            }
        }
    }

    struct PublicationInput: Equatable, Sendable {
        let profileID: String
        let sessionID: String
        let libraryRevision: Int
        let presentationRevision: Int
        let continuingRevision: Int
        let interfaceLanguage: String
        let images: TMDBImage
        let newEpisodes: [TopShelfSnapshot.Item]
    }

    struct CleanupResult: Equatable, Sendable {
        let inspected: Int
        let removed: Int
        let hasMore: Bool
    }

    private struct Committed: Sendable {
        let input: PublicationInput?
        let snapshot: TopShelfSnapshot
    }

    static let renewalInterval = TopShelfSnapshotReader.lifetime / 2
    static let staleStageAge: TimeInterval = 60 * 60
    static let maximumCleanupEntries = 64
    static let maximumCleanupRemovals = 8

    private let destination: URL
    private let removeDestination: @Sendable (URL) -> POSIXErrorCode?
    private let replaceDestination: @Sendable (URL, URL) -> POSIXErrorCode?
    private let readback: @Sendable (URL, Date) -> TopShelfSnapshot?
    private let beforeFallbackClear: @Sendable () async -> Void
    private let didCommit: @Sendable () -> Void
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var committed: Committed?
    private var cleanupEnumerationCount = 0
    private var automaticCleanupTask: Task<[CleanupResult], Never>?

    init(container: URL,
         removeDestination: @escaping @Sendable (URL) -> POSIXErrorCode? = TopShelfSnapshotWriter.unlink,
         replaceDestination: @escaping @Sendable (URL, URL) -> POSIXErrorCode? = TopShelfSnapshotWriter.rename,
         readback: @escaping @Sendable (URL, Date) -> TopShelfSnapshot? = { container, now in
             TopShelfSnapshotReader.load(from: container, now: now)
         },
         beforeFallbackClear: @escaping @Sendable () async -> Void = {},
         didCommit: @escaping @Sendable () -> Void = {},
         automaticallyCleansStages: Bool = true) {
        destination = container.appendingPathComponent(TopShelfSnapshotReader.fileName)
        self.removeDestination = removeDestination
        self.replaceDestination = replaceDestination
        self.readback = readback
        self.beforeFallbackClear = beforeFallbackClear
        self.didCommit = didCommit
        if automaticallyCleansStages {
            automaticCleanupTask = Task.detached(priority: .background) { [weak self] in
                guard let self else { return [] }
                return await self.cleanupOrphanedStagesUntilDone()
            }
        }
    }

    func reserve() -> UInt64 { lock.withLock { sequence &+= 1; return sequence } }
    func isCurrent(_ candidate: UInt64) -> Bool { lock.withLock { candidate == sequence } }

    /// Invalidates every reservation synchronously. The ordinary unlink remains the short privacy boundary; when
    /// it is rejected, the caller exposes a pending state while `fallbackClear` does its blocking work off-main.
    func invalidate() { lock.withLock { sequence &+= 1; committed = nil } }

    func unlink() -> POSIXErrorCode? { removeDestination(destination) }

    func fallbackClear() async throws {
        try await Task.detached(priority: .utility) { [destination, removeDestination, beforeFallbackClear] in
            await beforeFallbackClear()
            // Permission or coordination may have changed while this work was queued. Retrying first avoids opening
            // an artifact another already-completed invalidation removed.
            guard let error = removeDestination(destination), error != .ENOENT else { return }
            let descriptor = open(destination.path, O_WRONLY | O_NOFOLLOW)
            guard descriptor >= 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                if code == .ENOENT { return }
                throw POSIXError(code)
            }
            defer { _ = close(descriptor) }
            while ftruncate(descriptor, 0) != 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            while fsync(descriptor) != 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }.value
    }

    /// A committed source revision can skip the projection and its policy fanout. Every caller still reserves first,
    /// so an unchanged pass fences an older suspended write. The bounded renewal rewrites before reader expiry.
    func shouldBuild(_ candidate: UInt64, input: PublicationInput, now: Date) -> Bool {
        lock.withLock {
            guard candidate == sequence else { return false }
            guard let committed, committed.input == input else { return true }
            return now.timeIntervalSince(committed.snapshot.generatedAt) >= Self.renewalInterval
        }
    }

    private func cancel(_ candidate: UInt64) {
        lock.withLock { if candidate == sequence { sequence &+= 1 } }
    }

    func write(_ snapshot: TopShelfSnapshot, input: PublicationInput?,
               authority: TitleAvailability.AuthorityToken? = nil,
               beforeCommit: @escaping @Sendable () async -> Void) async throws -> Bool {
        try await withTaskCancellationHandler {
            try await stageAndCommit(snapshot, input: input, authority: authority, beforeCommit: beforeCommit)
        } onCancel: {
            self.cancel(snapshot.sequence)
        }
    }

    private func stageAndCommit(_ snapshot: TopShelfSnapshot, input: PublicationInput?,
                                authority: TitleAvailability.AuthorityToken?,
                                beforeCommit: @escaping @Sendable () async -> Void) async throws -> Bool {
        try await Task.detached(priority: .utility) { [self] in
            guard isCurrent(snapshot.sequence), needsDurableWrite(snapshot, input: input) else { return false }
            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".top-shelf-\(UUID().uuidString).json")
            let descriptor = try Self.createLockedStage(at: temporary, data: JSONEncoder().encode(snapshot))
            defer {
                _ = flock(descriptor, LOCK_UN)
                _ = close(descriptor)
                _ = Darwin.unlink(temporary.path)
            }
            await beforeCommit()
            let replace: () throws -> CommitDisposition = {
                try self.lock.withLock {
                    guard snapshot.sequence == self.sequence else { return .unchanged }
                    if let committed = self.committed,
                       committed.snapshot.matchesContentAndAuthority(of: snapshot),
                       snapshot.generatedAt.timeIntervalSince(committed.snapshot.generatedAt)
                        < Self.renewalInterval {
                        self.committed = Committed(input: input, snapshot: committed.snapshot)
                        return .unchanged
                    }
                    if let error = self.replaceDestination(temporary, self.destination) { throw POSIXError(error) }
                    return .replaced
                }
            }
            // The authority token's lock encloses the final sequence check and rename. Invalidation updates that
            // same token generation, so a replacement held across `beforeCommit` cannot race a staged old rename.
            guard let disposition = try self.withAuthority(authority, perform: replace) else { return false }
            guard disposition == .replaced else { return false }

            // Reader I/O and JSON decode can be slow on a contended App Group volume. Keep both the writer lock
            // and provider-authority lock free, then require the exact owners again before recording success.
            let verified = self.readback(self.destination.deletingLastPathComponent(), snapshot.generatedAt)
            let accept: () throws -> Bool = {
                try self.lock.withLock {
                    guard snapshot.sequence == self.sequence else { return false }
                    guard verified == snapshot else { throw CommitError.readbackMismatch }
                    self.committed = Committed(input: input, snapshot: snapshot)
                    return true
                }
            }
            guard let accepted = try self.withAuthority(authority, perform: accept) else { return false }
            if accepted { didCommit() }
            return accepted
        }.value
    }

    private func withAuthority<Result>(_ authority: TitleAvailability.AuthorityToken?,
                                       perform: () throws -> Result) rethrows -> Result? {
        if let authority { return try authority.withCurrent(perform) }
        return try perform()
    }

    private func needsDurableWrite(_ snapshot: TopShelfSnapshot, input: PublicationInput?) -> Bool {
        lock.withLock {
            guard snapshot.sequence == sequence else { return false }
            guard let committed, committed.snapshot.matchesContentAndAuthority(of: snapshot) else { return true }
            if snapshot.generatedAt.timeIntervalSince(committed.snapshot.generatedAt) >= Self.renewalInterval {
                return true
            }
            self.committed = Committed(input: input, snapshot: committed.snapshot)
            return false
        }
    }

    /// Cleans only this writer's UUID stage namespace, only after a stale-age check on the locked descriptor. Each
    /// pass advances through a deterministic page, so unrelated App Group files cannot consume its budget and a
    /// page of fresh or locked stages cannot starve later orphans. A live writer holds the same advisory lock through
    /// rename, including while its `beforeCommit` await is held.
    func cleanupOrphanedStages(now: Date = Date()) async -> CleanupResult {
        await Task.detached(priority: .background) { [self, destination] in
            let candidates = cleanupCandidates(in: destination.deletingLastPathComponent())
            return Self.cleanupOrphanedStagesPage(candidates, startingAt: 0, now: now).result
        }.value
    }

    func waitForOrphanCleanup() async -> [CleanupResult] {
        await automaticCleanupTask?.value ?? []
    }

    func cleanupCandidateEnumerations() -> Int { lock.withLock { cleanupEnumerationCount } }

    private func cleanupOrphanedStagesUntilDone() async -> [CleanupResult] {
        let candidates = cleanupCandidates(in: destination.deletingLastPathComponent())
        guard !candidates.isEmpty else { return [CleanupResult(inspected: 0, removed: 0, hasMore: false)] }
        var passes: [CleanupResult] = []
        var start = candidates.startIndex
        repeat {
            let page = Self.cleanupOrphanedStagesPage(candidates, startingAt: start, now: Date())
            passes.append(page.result)
            guard page.result.hasMore else { return passes }
            start = page.nextIndex
            await Task.yield()
        } while !Task.isCancelled
        return passes
    }

    private func cleanupCandidates(in container: URL) -> [URL] {
        lock.withLock { cleanupEnumerationCount += 1 }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: container,
            includingPropertiesForKeys: nil
        ) else { return [] }
        return entries.filter { Self.isWriterStage($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func cleanupOrphanedStagesPage(
        _ candidates: [URL], startingAt start: Int, now: Date
    ) -> (result: CleanupResult, nextIndex: Int) {
        var index = start
        var inspected = 0
        var removed = 0
        while index < candidates.endIndex,
              inspected < Self.maximumCleanupEntries,
              removed < Self.maximumCleanupRemovals {
            let candidate = candidates[index]
            index += 1
            inspected += 1
            if Self.removeIfStaleAndUnlocked(candidate, now: now) { removed += 1 }
        }
        let hasMore = index < candidates.endIndex
        return (CleanupResult(inspected: inspected, removed: removed, hasMore: hasMore), index)
    }

    private static func unlink(_ url: URL) -> POSIXErrorCode? {
        guard Darwin.unlink(url.path) != 0 else { return nil }
        return POSIXErrorCode(rawValue: errno) ?? .EIO
    }

    private static func rename(_ source: URL, _ destination: URL) -> POSIXErrorCode? {
        guard Darwin.rename(source.path, destination.path) != 0 else { return nil }
        return POSIXErrorCode(rawValue: errno) ?? .EIO
    }

    private static func createLockedStage(at url: URL, data: Data) throws -> Int32 {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            guard flock(descriptor, LOCK_EX) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try data.withUnsafeBytes { rawBuffer in
                guard var base = rawBuffer.baseAddress else { return }
                var remaining = rawBuffer.count
                while remaining > 0 {
                    let count = Darwin.write(descriptor, base, remaining)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    remaining -= count
                    base = base.advanced(by: count)
                }
            }
            return descriptor
        } catch {
            _ = close(descriptor)
            _ = Darwin.unlink(url.path)
            throw error
        }
    }

    private static func isWriterStage(_ name: String) -> Bool {
        let prefix = ".top-shelf-"
        let suffix = ".json"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        return UUID(uuidString: String(name[start..<end])) != nil
    }

    private static func removeIfStaleAndUnlocked(_ url: URL, now: Date) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer {
            _ = flock(descriptor, LOCK_UN)
            _ = close(descriptor)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        var opened = stat()
        var current = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
              opened.st_mode & S_IFMT == S_IFREG else { return false }
        let modified = Date(timeIntervalSince1970: TimeInterval(opened.st_mtimespec.tv_sec)
            + TimeInterval(opened.st_mtimespec.tv_nsec) / 1_000_000_000)
        guard now.timeIntervalSince(modified) >= staleStageAge else { return false }
        return Darwin.unlink(url.path) == 0
    }
}

private extension TopShelfSnapshot {
    func matchesContentAndAuthority(of other: Self) -> Bool {
        version == other.version && profileID == other.profileID && sessionID == other.sessionID
            && interfaceLanguage == other.interfaceLanguage && sections == other.sections
    }
}
