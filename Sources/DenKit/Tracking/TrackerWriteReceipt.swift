import Foundation
import CryptoKit

public enum TrackerIdentity {
    public static func fingerprint(_ token: String?) -> String? {
        guard let token, !token.isEmpty else { return nil }
        return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Resolve a SIMKL credential to the stable user id returned by `/users/settings`. The token hash is
    /// only an index into this local map; it is never published as an account id and no token is persisted.
    public static func simkl(_ token: String?) -> String? {
        guard let hash = fingerprint(token) else { return nil }
        let accounts = UserDefaults.standard.dictionary(forKey: "den.simkl.accountIDs") as? [String: String]
        return accounts?[hash]
    }

    public static func recordSimkl(accountID: String, token: String) {
        guard !accountID.isEmpty, let hash = fingerprint(token) else { return }
        var accounts = UserDefaults.standard.dictionary(forKey: "den.simkl.accountIDs") as? [String: String] ?? [:]
        accounts[hash] = accountID
        UserDefaults.standard.set(accounts, forKey: "den.simkl.accountIDs")
    }
}

enum TrackerWriteReceipt {
    /// HTTP success can still contain unresolved IDs. Returns which buckets the provider could not resolve and
    /// how many each held; throws only when the write itself failed.
    ///
    /// It used to throw for any unresolved id and say nothing about which. That reads as "the write failed", so
    /// the whole batch was retained and retried — but `not_found` is a permanent answer about ids the provider
    /// does not know, so the retry could only fail the same way. One such id kept every command grouped with it
    /// queued for good: on one device, 27 of them.
    ///
    /// Counts, not ids: enough to say what did not land without logging a private response body.
    static func unresolved(_ data: Data) throws -> [String] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LibraryStoreError() }
        if object["error"] != nil { throw LibraryStoreError() }
        guard let missing = object["not_found"] as? [String: Any] else { return [] }
        return missing.compactMap { bucket, value in
            guard let items = value as? [Any], !items.isEmpty else { return nil }
            return "\(bucket) ×\(items.count)"
        }.sorted()
    }
}
