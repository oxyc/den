import Foundation

/// Serializes the final commit of a saved presentation snapshot with authority replacement. A generation check
/// without this commit lock still has a race between the check and the atomic file rename; holding the lock makes
/// either the old write finish before retirement or retirement win and refuse that write, including A→B→A changes.
public final class SavedPresentationWriteAuthority: @unchecked Sendable {
    public struct Lease: @unchecked Sendable {
        fileprivate let authority: SavedPresentationWriteAuthority
        fileprivate let generation: UInt64

        public var isCurrent: Bool { authority.isCurrent(generation) }

        /// Installs a fully written same-directory staging file while authority retirement is serialized with the
        /// final rename. Encoding and file writing stay outside the lock, so a policy change never waits on disk I/O.
        @discardableResult
        public func install(stagedFile: URL, at destination: URL) throws -> Bool {
            try authority.commit(generation: generation) {
                let files = FileManager.default
                if files.fileExists(atPath: destination.path) {
                    _ = try files.replaceItemAt(destination, withItemAt: stagedFile)
                } else {
                    try files.moveItem(at: stagedFile, to: destination)
                }
            }
        }
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0

    public init() {}

    public func lease() -> Lease {
        lock.lock()
        defer { lock.unlock() }
        return Lease(authority: self, generation: generation)
    }

    public func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    private func isCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expected
    }

    private func commit(generation expected: UInt64, _ body: () throws -> Void) rethrows -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expected else { return false }
        try body()
        return true
    }
}
