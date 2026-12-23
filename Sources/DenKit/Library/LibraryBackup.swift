import CryptoKit
import Foundation

/// The library backup a six-character link read at den-edge `/sync` (VX-09), sealed under a key derived from the
/// link's `inboxKey` — which den-edge generated, so den-edge could open it. Every device pairs now and reads the
/// record log, so all that's left is erasing a backup such a link left behind.
public struct LibraryBackup: Sendable {
    private let client: SyncClient
    private let id: String

    public init(client: SyncClient, inboxKey: String) {
        self.client = client
        id = ConfigCrypto.libraryId(for: ConfigCrypto.libraryKey(fromInboxKey: inboxKey))
    }

    /// Remove this link's backup, so a device the TV no longer trusts can't fetch it.
    @discardableResult
    public func forget() async -> Bool {
        await client.delete(syncId: id)
    }
}
