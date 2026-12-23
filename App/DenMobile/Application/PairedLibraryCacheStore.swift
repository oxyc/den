import DenKit
import Foundation

protocol PairedLibraryCacheFileManaging: AnyObject {
    func fileExists(atPath path: String) -> Bool
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                         attributes: [FileAttributeKey: Any]?) throws
    func moveItem(at srcURL: URL, to dstURL: URL) throws
    func removeItem(at URL: URL) throws
    func url(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask,
             appropriateFor url: URL?, create shouldCreate: Bool) throws -> URL
}

extension FileManager: PairedLibraryCacheFileManaging {}

/// One exact migration target from pre-PAR23 builds. It never creates or scans Documents and never touches a
/// sibling: absence is successful, idempotent retirement; protected-storage failure remains retryable.
struct RetiredMobileDiagnosticsStore: @unchecked Sendable {
    private static let legacyFilename = "atlas-debug.txt"
    private let configuredDocuments: URL?
    private let files: any PairedLibraryCacheFileManaging

    init(documents: URL? = nil, files: any PairedLibraryCacheFileManaging = FileManager.default) {
        configuredDocuments = documents
        self.files = files
    }

    func removeLegacyReport() throws {
        let documents = try configuredDocuments ?? files.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        let report = documents.appendingPathComponent(Self.legacyFilename, isDirectory: false)
        if files.fileExists(atPath: report.path) { try files.removeItem(at: report) }
    }
}

/// Moves a forgotten household out of the namespace a new link can open, without unlinking SQLite files while
/// cancelled or externally retained production work can still own their handles. Retired namespaces are erased on
/// the next application start, when no task or connection from the prior process can still exist.
struct PairedLibraryCacheStore: @unchecked Sendable {
    struct Staged {
        let active: URL
        let retired: URL
    }

    private let configuredRoot: URL?
    private let files: any PairedLibraryCacheFileManaging

    init(root: URL? = nil, files: any PairedLibraryCacheFileManaging = FileManager.default) {
        configuredRoot = root
        self.files = files
    }

    func activeDirectory(namespace: String) throws -> URL {
        try root(create: true).appendingPathComponent(namespace, isDirectory: true)
    }

    func stage(namespace: String) throws -> Staged? {
        let root = try root(create: true)
        let active = root.appendingPathComponent(namespace, isDirectory: true)
        guard files.fileExists(atPath: active.path) else { return nil }
        let retiredRoot = root.appendingPathComponent("Retired", isDirectory: true)
        try files.createDirectory(at: retiredRoot, withIntermediateDirectories: true, attributes: nil)
        let retired = retiredRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.moveItem(at: active, to: retired)
        return Staged(active: active, retired: retired)
    }

    /// Best-effort rollback when secure-session removal fails. Failure is safe: the old namespace remains retired,
    /// and reopening the still-valid secure session creates a clean rebuildable cache instead of sharing old handles.
    func restore(_ staged: Staged) -> Bool {
        do {
            try files.moveItem(at: staged.retired, to: staged.active)
            return true
        } catch {
            DenLog.shared.error(.library, "could not restore staged household cache: \(error)")
            return false
        }
    }

    func removeRetired() throws {
        let retired = try root(create: true).appendingPathComponent("Retired", isDirectory: true)
        if files.fileExists(atPath: retired.path) { try files.removeItem(at: retired) }
    }

    private func root(create: Bool) throws -> URL {
        if let configuredRoot {
            if create {
                try files.createDirectory(at: configuredRoot, withIntermediateDirectories: true, attributes: nil)
            }
            return configuredRoot
        }
        let support = try files.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        )
        let root = support.appendingPathComponent("Households", isDirectory: true)
        if create { try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil) }
        return root
    }
}
