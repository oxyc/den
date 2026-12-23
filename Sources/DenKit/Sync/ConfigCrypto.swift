import CryptoKit
import Foundation

/// The HKDF derivations den-edge's ids come from.
public enum ConfigCrypto {
    /// The key a six-character link's library backup was sealed with (VX-09), derived from the link's `inboxKey`
    /// — kept only to find that backup and erase it (`LibraryBackup`).
    public static func libraryKey(fromInboxKey inboxKey: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(inboxKey.utf8)),
                               salt: Data("den/library/key/v1".utf8), info: Data(), outputByteCount: 32)
    }

    /// A library's id at den-edge — the record log's `/lib/{id}` (den-spec library-v2 §1), and a link backup's
    /// `/sync/{id}`. 16 bytes → 32 hex chars.
    public static func libraryId(for key: SymmetricKey) -> String {
        let id = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data("den/library/salt/v1".utf8),
                                        info: Data("den/library/id/v1".utf8), outputByteCount: 16)
        return id.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
    }
}
