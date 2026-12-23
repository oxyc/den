import DenKit
import Foundation

/// Rebuildable presentation state lives outside the paired household directory. Retire its exact random Visitor
/// authority in the same transaction as the local activity namespace so no stale launch snapshot can reappear.
enum MobileVisitorPresentationStorage {
    private static let defaultsPrefixes = [
        "den.mobile.billboard.personal.v2.",
        "den.mobile.atlas.taxonomy.v1.",
        "den.mobile.home.discovery-policy.v1.",
    ]

    static func retire(namespaceID: String, visitorID: UUID,
                       defaults: UserDefaults = .standard,
                       shelfDirectory: URL = SavedShelfStore.directory) throws {
        let authority = "household:\(namespaceID):profile:"
            + visitorID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            + ":visitor"
        try SavedShelfStore.remove(profile: "mobile:\(authority)", directory: shelfDirectory)
        for key in defaults.dictionaryRepresentation().keys where keyContains(key, authority: authority) {
            defaults.removeObject(forKey: key)
        }
    }

    private static func keyContains(_ key: String, authority: String) -> Bool {
        for prefix in defaultsPrefixes where key.hasPrefix(prefix) {
            var encoded = String(key.dropFirst(prefix.count))
                .replacingOccurrences(of: "_", with: "/")
                .replacingOccurrences(of: "-", with: "+")
            encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
            guard let data = Data(base64Encoded: encoded),
                  let decoded = String(data: data, encoding: .utf8) else { continue }
            if decoded.hasPrefix(authority + "\u{0}") { return true }
        }
        return false
    }
}
