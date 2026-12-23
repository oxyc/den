import CoreSpotlight
import CryptoKit
import Foundation

enum MobileSpotlightFingerprint {
    static func make(_ items: [CSSearchableItem]) -> SHA256.Digest {
        var fingerprint = SHA256()
        for item in items {
            fingerprint.update(lengthPrefixed: item.uniqueIdentifier)
            fingerprint.update(lengthPrefixed: item.attributeSet.title)
            fingerprint.update(lengthPrefixed: item.attributeSet.contentDescription)
            if let keywords = item.attributeSet.keywords {
                fingerprint.update(count: keywords.count)
                for keyword in keywords { fingerprint.update(lengthPrefixed: keyword) }
            } else {
                fingerprint.update(count: nil)
            }
            fingerprint.update(lengthPrefixed: item.attributeSet.contentURL?.absoluteString)
        }
        return fingerprint.finalize()
    }
}

private extension SHA256 {
    mutating func update(lengthPrefixed value: String?) {
        guard let value else {
            update(count: nil)
            return
        }
        let bytes = Data(value.utf8)
        update(count: bytes.count)
        update(data: bytes)
    }

    mutating func update(count: Int?) {
        var value = count.map(UInt64.init) ?? UInt64.max
        value = value.bigEndian
        withUnsafeBytes(of: value) { update(bufferPointer: $0) }
    }
}
