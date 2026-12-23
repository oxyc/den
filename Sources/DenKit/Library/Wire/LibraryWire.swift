import CryptoKit
import Foundation
import Synchronization

/// The library wire format, v2 (den-spec, wire/library-v2.md): the keys a library key derives, the encrypted rows
/// den-edge's record log stores, and hybrid-logical-clock stamps. `LibraryWireTests` checks it against den-spec's
/// vectors, which Den Web's `wire.ts` checks itself against too — so the two read and write the same rows.
public enum LibraryWire {
    public enum WireError: Error, Equatable { case malformed, decryptFailed, keyMismatch, tooLarge(String) }

    /// What a library key derives (§1). The key itself never leaves the devices.
    public struct Keys: Sendable {
        /// The `{id}` in `/lib/{id}/…`.
        public let id: String
        /// The `x-den-library-token` header.
        public let token: String
        /// A proof that the caller holds this library which cannot read or write its log.
        public let member: String
        let enc: SymmetricKey
        let mac: SymmetricKey

        public init(libraryKey: SymmetricKey) {
            func derive(_ info: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: libraryKey, salt: Data("den/library/v2".utf8),
                                       info: Data(info.utf8), outputByteCount: 32)
            }
            id = ConfigCrypto.libraryId(for: libraryKey)
            enc = derive("enc")
            mac = derive("mac")
            token = hex(derive("token").withUnsafeBytes { Data($0) })
            member = hex(derive("member").withUnsafeBytes { Data($0) })
        }

        /// The keys of a base64 library key as the Keychain holds it; nil when it isn't 32 bytes. The derivation (five
        /// HKDFs) runs once per key value: every den-edge request names the library, and asked per request it was
        /// derived again each time.
        public static func derived(fromBase64 key: String) -> Keys? {
            if let last = lastDerived.withLock({ $0 }), last.key == key { return last.keys }
            guard let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
            let keys = Keys(libraryKey: SymmetricKey(data: raw))
            lastDerived.withLock { $0 = (key, keys) }
            return keys
        }

        private static let lastDerived = Mutex<(key: String, keys: Keys)?>(nil)
    }

    /// The HMAC a row's key `k` is the hex of: the record's name under the library's MAC key.
    static func rowMac(_ name: String, keys: Keys) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: keys.mac))
    }

    /// Seal a row's JSON as den-edge stores it: `k` names the record, `v` is `nonce ‖ ciphertext ‖ tag`, base64url,
    /// with the HMAC as additional data so a value moved to another key doesn't open.
    public static func seal(_ plaintext: Data, name: String, keys: Keys,
                            nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> (k: String, v: String) {
        let mac = rowMac(name, keys: keys)
        let box = try AES.GCM.seal(plaintext, using: keys.enc, nonce: nonce, authenticating: mac)
        guard let combined = box.combined else { throw WireError.malformed }
        return (hex(mac), base64url(combined))
    }

    /// Open a stored row's value back to its JSON. Throws on tampering, another library's key, or another row's `k`.
    public static func open(k: String, v: String, keys: Keys) throws -> Data {
        guard let mac = fromHex(k), let combined = fromBase64url(v), combined.count >= 28 else {
            throw WireError.malformed
        }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: keys.enc, authenticating: mac)
        } catch {
            throw WireError.decryptFailed
        }
    }

    /// A v4 document is sealed as den-core encodes it (`0x00` + DEFLATE of its JCS, library-v4 §4) and refused over
    /// the cap: 224 KiB for a §8 write (`write`), 256 KiB for a merge or settle. Every other row is its JSON.
    public static func seal(_ row: WireRow, keys: Keys, write: Bool = false,
                            nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> (k: String, v: String) {
        guard case .document(let document) = row else {
            return try seal(JSONEncoder().encode(row), name: row.name, keys: keys, nonce: nonce)
        }
        if let plaintext = document.plaintext {
            return try seal(plaintext, name: document.name, keys: keys, nonce: nonce)
        }
        guard let plaintext = try SyncCore.docEncode(document.json, write: write) else {
            throw WireError.tooLarge(document.name)
        }
        return try seal(plaintext, name: document.name, keys: keys, nonce: nonce)
    }

    /// What a stored row turned out to be (library-v4 §3–§4).
    public enum Opened: Equatable {
        /// A row this build reads: v2/v3 rows, settings, and v4 documents (a newer `format` included, which is read
        /// for the fields this build knows and never written).
        case row(WireRow)
        /// The household control document, validated by den-core before any profile or key is exposed.
        case profileDirectory(ProfileDirectory)
        /// A correctly authenticated `profiles` row that violates the directory contract. It stays retained, but
        /// deactivates any older selectable directory instead of silently falling back to Owner.
        case invalidProfileDirectory
        /// One Kid's title-approval document, attributed to its name by its key. Its contents are validated against
        /// the live directory when they are read (`KidTitleApprovals.read`), not here.
        case kidTitleApprovals(kid: String, document: JSONValue)
        /// A row of a kind this build does not know, kept as it is.
        case other(String)
        /// A plaintext of a newer framing: kept unread, and no device delivers while it remains.
        case newer(String)
        /// A row that cannot be attributed to its name: ignored for state, and no device delivers while it remains.
        case unreadable(String)

        fileprivate var isProfileDirectory: Bool {
            switch self {
            // Swift 6 requires the wildcard here; SwiftLint otherwise prefers the shorthand.
            // swiftlint:disable:next empty_enum_arguments
            case .profileDirectory(_), .invalidProfileDirectory: true
            default: false
            }
        }
    }

    /// Open a stored row of any kind, v4 documents through den-core's `doc_decode`. With `held`, a document is decoded
    /// into den-core's held documents and carried as its text; `restore` is called with the name of a document held
    /// there that its key does not name, so the caller can put back the version it holds.
    public static func openEntry(k: String, v: String, keys: Keys) -> Opened {
        openEntry(k: k, v: v, keys: keys, held: nil, restore: { _ in })
    }

    static func openEntry(k: String, v: String, keys: Keys, held: HeldDocuments?,
                          restore: (String) -> Void) -> Opened {
        let plaintext: Data
        do { plaintext = try open(k: k, v: v, keys: keys) } catch { return .unreadable("\(DenLog.errorClass(error))") }
        let profilesKey = hex(rowMac("profiles", keys: keys))
        if plaintext.first == UInt8(ascii: "{"), let opened = openJSON(plaintext, k: k, keys: keys) {
            return k == profilesKey && !opened.isProfileDirectory ? .invalidProfileDirectory : opened
        }
        let opened = openDocument(plaintext, k: k, keys: keys, held: held, restore: restore)
        return k == profilesKey && !opened.isProfileDirectory ? .invalidProfileDirectory : opened
    }

    /// A `{` plaintext: a v2/v3 or settings row, or a kind this build doesn't know. Nil for a document in the `{`
    /// form, which is read as a compressed one is.
    private static func openJSON(_ plaintext: Data, k: String, keys: Keys) -> Opened? {
        let document: JSONValue
        do {
            document = try JSONValue.parse(plaintext)
        } catch {
            return .unreadable("invalid_json")
        }
        let kind = document.object?["kind"]?.string
        switch kind {
        case "profiles": return openProfileDirectory(document, k: k, keys: keys)
        case "kid-title-approvals": return openApprovals(document, k: k, keys: keys)
        case "title", "season", "delivery": return nil
        case "rec", "ep", "set", "wat", "snt":
            do {
                let row = try JSONDecoder().decode(WireRow.self, from: plaintext)
                return hex(rowMac(row.name, keys: keys)) == k ? .row(row) : .unreadable("identity")
            } catch {
                return .unreadable("\(DenLog.errorClass(error))")
            }
        default: return .other(kind ?? "none")
        }
    }

    private static func openDocument(_ plaintext: Data, k: String, keys: Keys, held: HeldDocuments?,
                                     restore: (String) -> Void) -> Opened {
        let decoded: SyncCore.Decoded
        do {
            decoded = try held?.decode(plaintext, expected: nil) ?? SyncCore.docDecode(plaintext)
        } catch { return .unreadable("\(DenLog.errorClass(error))") }
        switch decoded.status {
        case "document", "newer": return openedDocument(decoded, k: k, keys: keys, held: held, restore: restore)
        case "row": return openControlRow(decoded.row, k: k, keys: keys)
        default: return .unreadable(decoded.reason ?? decoded.status)
        }
    }

    /// A `document` or `newer` decode, attributed to its key. Held, it comes back without its body: den-core keeps it.
    private static func openedDocument(_ decoded: SyncCore.Decoded, k: String, keys: Keys, held: HeldDocuments?,
                                       restore: (String) -> Void) -> Opened {
        guard let name = decoded.name, held != nil || decoded.document?.object != nil else {
            return .newer(decoded.reason ?? "framing")
        }
        guard hex(rowMac(name, keys: keys)) == k else {
            if held != nil { restore(name) }
            return .unreadable("identity")
        }
        for part in decoded.dropped ?? [] {
            DenLog.shared.error(.library, "library v4: \(name) dropped a malformed \(part.part ?? "part"): "
                + (part.reason ?? "no reason"))
        }
        if let held {
            guard let text = held.text(name) else { return .unreadable("not_held") }
            return .row(.document(LibraryDocument(name: name, text: text, isNewer: decoded.status == "newer")))
        }
        guard case .object(let body)? = decoded.document else { return .newer(decoded.reason ?? "framing") }
        do { return .row(.document(try LibraryDocument(body: body))) } catch { return .unreadable("identity") }
    }

    /// A `row`-status plaintext: the household control documents, or a kind this build does not know.
    private static func openControlRow(_ row: JSONValue?, k: String, keys: Keys) -> Opened {
        let kind = row?.object?["kind"]?.string
        guard let row else { return kind == "profiles" ? .invalidProfileDirectory : .other(kind ?? "none") }
        switch kind {
        case "kid-title-approvals": return openApprovals(row, k: k, keys: keys)
        case "profiles": return openProfileDirectory(row, k: k, keys: keys)
        default: return .other(kind ?? "none")
        }
    }

    private static func openApprovals(_ document: JSONValue, k: String, keys: Keys) -> Opened {
        guard let kid = document.object?["kid"]?.string,
              hex(rowMac("kid-title-approvals:\(kid)", keys: keys)) == k else { return .unreadable("identity") }
        return .kidTitleApprovals(kid: kid, document: document)
    }

    private static func openProfileDirectory(_ document: JSONValue, k: String, keys: Keys) -> Opened {
        guard hex(rowMac("profiles", keys: keys)) == k else { return .unreadable("identity") }
        do { return .profileDirectory(try ProfileDirectory.read(document)) } catch {
            return .invalidProfileDirectory
        }
    }

    /// Open and decode a row, dropping one whose payload names a different record than its key (§2).
    public static func openRow(k: String, v: String, keys: Keys) throws -> WireRow {
        let row = try JSONDecoder().decode(WireRow.self, from: open(k: k, v: v, keys: keys))
        guard hex(rowMac(row.name, keys: keys)) == k else { throw WireError.keyMismatch }
        return row
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func fromHex(_ text: String) -> Data? {
        guard text.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64url(_ text: String) -> Data? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

/// A clock stamp (§3–4): Unix ms, a counter, and the issuing device's id — written as `[t, c, d]`. Orders by
/// time, then counter, then device id by bytes.
public struct WireStamp: Codable, Comparable, Hashable, Sendable {
    public var t: Int64
    public var c: Int
    public var d: String

    /// Older than any real edit: a watched bit learned without a time.
    public static let zero = WireStamp(t: 0, c: 0, d: "")

    public init(t: Int64, c: Int, d: String) {
        self.t = t
        self.c = c
        self.d = d
    }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        t = try container.decode(Int64.self)
        c = try container.decode(Int.self)
        d = try container.decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(t)
        try container.encode(c)
        try container.encode(d)
    }

    public static func < (lhs: WireStamp, rhs: WireStamp) -> Bool {
        if (lhs.t, lhs.c) != (rhs.t, rhs.c) { return (lhs.t, lhs.c) < (rhs.t, rhs.c) }
        return Array(lhs.d.utf8).lexicographicallyPrecedes(Array(rhs.d.utf8))
    }
}

/// Issues stamps later than every stamp this device has issued or seen (§4), so an edit made after reading a row
/// is stamped later than that row even when this device's clock is behind.
public struct HybridClock: Sendable {
    public let device: String
    public private(set) var last: WireStamp

    public init(device: String, last: WireStamp = .zero) {
        self.device = device
        self.last = last
    }

    public mutating func issue(atMilliseconds now: Int64) throws -> WireStamp {
        last = try SyncCore.call(["op": .string("issue"), "last": SyncCore.value(last),
                                 "now": .number(Double(now)), "device": .string(device)])
        return last
    }

    public mutating func issue(now: Date = Date()) throws -> WireStamp {
        try issue(atMilliseconds: Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    public mutating func see(_ stamp: WireStamp) {
        if stamp > last { last = stamp }
    }
}
