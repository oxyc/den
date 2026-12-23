import Clibsodium
import CryptoKit
import Foundation

/// Pairing v1 (den-spec `wire/pairing-v1.md`): CPace over ristretto255 on the code the TV shows, relayed by
/// den-edge's `/pair` routes, which never see the secret half of the code. The TV hosts; a phone, a laptop or
/// another TV joins. `PairingTests` runs den-spec's vectors — the CPace draft's own among them — which Den Web
/// runs too.
///
/// ristretto255 is libsodium's, since CryptoKit has neither ristretto nor hash-to-curve; SHA-512, HMAC, HKDF and
/// AES-GCM are CryptoKit's.
public enum Pairing {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    static let maxLabel = 40
    private static let dsi = Data("CPaceRistretto255".utf8)
    private static let channel = Data("den/pair/v1".utf8)
    private static let handoverData = Data("den/pair/v1/handover".utf8)
    private static let identity = Data(count: 32)
    /// libsodium wants one `sodium_init` before use; a static `let` runs it once, thread-safely.
    private static let sodiumReady: Bool = sodium_init() >= 0

    // MARK: The code

    /// A code as the host shows it: den-edge's nameplate, then the secret den-edge never sees.
    public struct Code: Equatable, Sendable {
        public let nameplate: String
        public let secret: String

        /// `ABCD-EFGH-JKLM`.
        public var display: String { "\(nameplate)-\(secret.prefix(4))-\(secret.suffix(4))" }
    }

    /// A typed or scanned code: uppercased, spaces and dashes dropped, and refused unless it is 12 alphabet
    /// characters — never corrected into a guess.
    public static func parseCode(_ input: String) -> Code? {
        let code = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard code.count == 12, code.allSatisfy(alphabet.contains) else { return nil }
        return Code(nameplate: String(code.prefix(4)), secret: String(code.dropFirst(4)))
    }

    /// The host's half of a code: 8 characters from the OS's random source, 40 bits.
    public static func newSecret() -> String {
        String(randomBytes(8).map { alphabet[Int($0 & 31)] })
    }

    /// What a device calls itself, as the other's list of linked devices shows it — den-edge's rule: trimmed, no
    /// control characters, at most 40 Unicode scalars.
    public static func cleanLabel(_ raw: String) -> String {
        let scalars = raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
            .filter { $0.properties.generalCategory != .control }
            .prefix(maxLabel)
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    // MARK: CPACE-RISTR255-SHA512 (draft-irtf-cfrg-cpace-21 §8.3)

    /// The draft's `prepend_len`: a LEB128 length, then the bytes.
    static func prependLen(_ data: Data) -> Data {
        var length = Data()
        var n = data.count
        repeat {
            length.append(UInt8(n < 128 ? n : (n & 0x7f) | 0x80))
            n >>= 7
        } while n > 0
        return length + data
    }

    static func lvCat(_ args: Data...) -> Data {
        args.reduce(into: Data()) { $0 += prependLen($1) }
    }

    /// The fields of an `lv_cat`, or nil when its lengths don't add up.
    static func lvSplit(_ data: Data) -> [Data]? {
        let bytes = [UInt8](data)
        var fields: [Data] = []
        var at = 0
        while at < bytes.count {
            var length = 0
            var shift = 0
            while true {
                guard at < bytes.count, shift <= 21 else { return nil }
                let byte = bytes[at]
                at += 1
                length += Int(byte & 0x7f) << shift
                if byte & 0x80 == 0 { break }
                shift += 7
            }
            guard at + length <= bytes.count else { return nil }
            fields.append(Data(bytes[at..<at + length]))
            at += length
        }
        return fields
    }

    static func generatorString(prs: Data, ci: Data, sid: Data) -> Data {
        let zpad = max(0, 128 - 1 - prependLen(prs).count - prependLen(dsi).count)
        return lvCat(dsi, prs, Data(count: zpad), ci, sid)
    }

    /// The session's generator, encoded: libsodium's element derivation of the generator string's SHA-512.
    static func generator(prs: Data, ci: Data, sid: Data) -> Data {
        _ = sodiumReady
        var point = [UInt8](repeating: 0, count: 32)
        let hash = [UInt8](SHA512.hash(data: generatorString(prs: prs, ci: ci, sid: sid)))
        _ = crypto_core_ristretto255_from_hash(&point, hash)
        return Data(point)
    }

    /// 32 random bytes with the top 4 bits cleared: a scalar below the group order, used for one session.
    public static func sampleScalar() -> Data {
        var scalar = randomBytes(32)
        scalar[31] &= 0x0f
        return scalar
    }

    /// `scalar · point`, or the identity when `point` isn't a ristretto255 encoding or the product is the
    /// identity. libsodium refuses both, which makes this the draft's `scalar_mult_vfy`.
    static func scalarMult(_ scalar: Data, _ point: Data) -> Data {
        guard scalar.count == 32, point.count == 32 else { return identity }
        _ = sodiumReady
        var product = [UInt8](repeating: 0, count: 32)
        return crypto_scalarmult_ristretto255(&product, [UInt8](scalar), [UInt8](point)) == 0 ? Data(product) : identity
    }

    // swiftlint:disable:next function_parameter_count
    static func intermediateKey(sid: Data, k: Data, shareA: Data, dataA: Data, shareB: Data, dataB: Data) -> Data {
        Data(SHA512.hash(data: lvCat(dsi + Data("_ISK".utf8), sid, k) + lvCat(shareA, dataA) + lvCat(shareB, dataB)))
    }

    static func randomBytes(_ count: Int) -> Data {
        _ = sodiumReady
        var bytes = [UInt8](repeating: 0, count: count)
        randombytes_buf(&bytes, count)
        return Data(bytes)
    }

    // MARK: Den's layer — associated data, confirmation, handover

    private static func partyData(_ role: String, _ label: String) -> Data {
        lvCat(Data(role.utf8), Data(label.utf8))
    }

    /// The label in a party's associated data, when the role is right and the label is one a device could send.
    private static func partyLabel(_ data: Data, role: String) -> String? {
        guard let fields = lvSplit(data), fields.count == 2, String(data: fields[0], encoding: .utf8) == role,
              let label = String(data: fields[1], encoding: .utf8), !label.isEmpty, cleanLabel(label) == label
        else { return nil }
        return label
    }

    struct SessionKeys: Sendable {
        let mac: SymmetricKey
        let handover: SymmetricKey
    }

    // The keys both sides confirm and seal with; nil when `k` is the identity, where CPace aborts.
    // swiftlint:disable:next function_parameter_count
    private static func sessionKeys(sid: Data, k: Data, shareA: Data, dataA: Data, shareB: Data, dataB: Data) -> SessionKeys? {
        guard k != identity else { return nil }
        let isk = intermediateKey(sid: sid, k: k, shareA: shareA, dataA: dataA, shareB: shareB, dataB: dataB)
        return SessionKeys(
            mac: SymmetricKey(data: Data(SHA512.hash(data: Data("CPaceMac".utf8) + sid + isk))),
            handover: HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: isk), salt: sid, info: handoverData,
                                             outputByteCount: 32)
        )
    }

    private static func tag(_ key: SymmetricKey, share: Data, data: Data) -> Data {
        Data(HMAC<SHA512>.authenticationCode(for: lvCat(share, data), using: key))
    }

    /// Checked in constant time.
    private static func tagIsValid(_ given: Data, _ key: SymmetricKey, share: Data, data: Data) -> Bool {
        HMAC<SHA512>.isValidAuthenticationCode(given, authenticating: lvCat(share, data), using: key)
    }

    /// The joining side. Its first message is `a`; `finish` checks the host's `b` and answers with `c`.
    public struct Joiner: Sendable {
        let sid: Data
        let scalar: Data
        let share: Data
        let data: Data
        /// Message `a`.
        public let message: Data

        public init(secret: String, sid: Data, label: String, scalar: Data = Pairing.sampleScalar()) {
            self.sid = sid
            self.scalar = scalar
            share = scalarMult(scalar, generator(prs: Data(secret.utf8), ci: channel, sid: sid))
            data = partyData("joiner", label)
            message = lvCat(share, data)
        }

        /// Checks the host's `b`. Nil ends the pairing.
        public func finish(_ b: Data) -> Joined? {
            guard let fields = lvSplit(b), fields.count == 3, fields[0].count == 32, fields[2].count == 64,
                  let host = partyLabel(fields[1], role: "host"),
                  let keys = sessionKeys(sid: sid, k: scalarMult(scalar, fields[0]), shareA: share, dataA: data,
                                         shareB: fields[0], dataB: fields[1]),
                  tagIsValid(fields[2], keys.mac, share: fields[0], data: fields[1])
            else { return nil }
            return Joined(message: tag(keys.mac, share: share, data: data), handoverKey: keys.handover, host: host)
        }
    }

    /// A joiner that has confirmed the host: `message` is `c`, and `open` reads the host's `d`.
    public struct Joined: Sendable {
        public let message: Data
        let handoverKey: SymmetricKey
        /// The host's authenticated label.
        public let host: String

        public func open(_ d: Data) -> Handover? { Pairing.openHandover(d, key: handoverKey) }
    }

    /// The hosting side, made from the joiner's `a`: `message` is `b`, `confirm` checks `c`, and only then —
    /// after its user allows `joiner` — does `seal` make `d`.
    public struct Host: Sendable {
        let keys: SessionKeys
        let share: Data
        let data: Data
        /// The joiner's label: what "Allow …?" names, authenticated once `confirm` passes.
        public let joiner: String
        /// Message `b`.
        public let message: Data

        /// Nil when `a` is malformed or its share is refused; the pairing ends.
        public init?(secret: String, sid: Data, label: String, a: Data, scalar: Data = Pairing.sampleScalar()) {
            guard let fields = lvSplit(a), fields.count == 2, fields[0].count == 32,
                  let joiner = partyLabel(fields[1], role: "joiner")
            else { return nil }
            let ownShare = scalarMult(scalar, generator(prs: Data(secret.utf8), ci: channel, sid: sid))
            let ownData = partyData("host", label)
            guard let keys = sessionKeys(sid: sid, k: scalarMult(scalar, fields[0]), shareA: fields[0], dataA: fields[1],
                                         shareB: ownShare, dataB: ownData)
            else { return nil }
            self.keys = keys
            share = fields[0]
            data = fields[1]
            self.joiner = joiner
            message = lvCat(ownShare, ownData, tag(keys.mac, share: ownShare, data: ownData))
        }

        public func confirm(_ c: Data) -> Bool { tagIsValid(c, keys.mac, share: share, data: data) }

        public func seal(_ handover: Handover, nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> Data {
            try Pairing.sealHandover(handover, key: keys.handover, nonce: nonce)
        }
    }

    /// What the host hands the joiner over the confirmed channel.
    public struct Handover: Equatable, Sendable {
        /// The host's label.
        public let host: String
        /// The host's stable library stamp device id. nil for hosts predating this field.
        public let hostDeviceId: String?
        /// The link's own root key (`linkCredential` derives its den-edge credential from it).
        public let linkKey: Data
        public let libraryKey: Data

        public init(host: String, hostDeviceId: String? = nil, linkKey: Data, libraryKey: Data) {
            self.host = host
            self.hostDeviceId = Self.validDeviceID(hostDeviceId)
            self.linkKey = linkKey
            self.libraryKey = libraryKey
        }

        private static func validDeviceID(_ value: String?) -> String? {
            guard let value, Pairing.isStampDeviceID(value) else { return nil }
            return value
        }
    }

    private struct HandoverBody: Codable {
        let v: Int
        let host: String
        let hostDeviceId: String?
        let linkKey: String
        let libraryKey: String
    }

    enum PairingError: Error { case unsealable }

    static func sealHandover(_ handover: Handover, key: SymmetricKey, nonce: AES.GCM.Nonce) throws -> Data {
        let body = HandoverBody(v: 1, host: handover.host, hostDeviceId: handover.hostDeviceId,
                                linkKey: LibraryWire.base64url(handover.linkKey),
                                libraryKey: LibraryWire.base64url(handover.libraryKey))
        let sealed = try AES.GCM.seal(JSONEncoder().encode(body), using: key, nonce: nonce, authenticating: handoverData)
        guard let combined = sealed.combined else { throw PairingError.unsealable }
        return combined
    }

    /// The host's handover, or nil when it doesn't open or lacks a key.
    static func openHandover(_ d: Data, key: SymmetricKey) -> Handover? {
        guard let box = try? AES.GCM.SealedBox(combined: d),
              let plain = try? AES.GCM.open(box, using: key, authenticating: handoverData),
              let body = try? JSONDecoder().decode(HandoverBody.self, from: plain),
              body.hostDeviceId.map(Self.isStampDeviceID) ?? true,
              let linkKey = LibraryWire.fromBase64url(body.linkKey), linkKey.count == 32,
              let libraryKey = LibraryWire.fromBase64url(body.libraryKey), libraryKey.count == 32
        else { return nil }
        return Handover(host: body.host, hostDeviceId: body.hostDeviceId, linkKey: linkKey, libraryKey: libraryKey)
    }

    // MARK: Link keys

    private static func linkDerived(_ linkKey: Data, _ info: String, _ count: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: linkKey), salt: Data("den/link/v1".utf8),
                               info: Data(info.utf8), outputByteCount: count)
    }

    /// The link's credential at den-edge — the `x-den-link` header, where a v1 link sent its `inboxKey`.
    public static func linkCredential(_ linkKey: Data) -> String {
        LibraryWire.hex(linkDerived(linkKey, "inbox", 24).withUnsafeBytes { Data($0) })
    }

    /// A public, one-way name for an inbox that may wake a household receiver. Edge derives the same value from an
    /// accepted request's `x-den-link` credential; the Hearth controller gets only this value, never the credential
    /// (which could drain the inbox) or the play key (which could open it).
    public static func wakeInboxID(_ credential: String) -> String? {
        guard credential.utf8.count == 48, credential.utf8.allSatisfy({ byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }) else { return nil }
        let digest = SHA256.hash(data: Data("den/wake/inbox/v1:\(credential)".utf8))
        return LibraryWire.hex(Data(digest))
    }

    /// The key the link's inbox messages are sealed under (den-spec inbox-v1).
    public static func linkEncryptionKey(_ linkKey: Data) -> SymmetricKey { linkDerived(linkKey, "enc", 32) }

    /// A new household play key (inbox-v1 §5), as `<d>.play` carries it. It derives a queue as a link key does.
    public static func newPlayKey() -> String {
        LibraryWire.base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    }

    /// A published `<d>.play` read back: 32 bytes, else nil.
    public static func playKey(_ text: String) -> Data? {
        LibraryWire.fromBase64url(text).flatMap { $0.count == 32 ? $0 : nil }
    }

    /// This TV's lane of the assistant's TV queue (den-spec assistant-v1 §16 *TV lanes*), from its play key: 16 bytes,
    /// lowercase hex. It changes with the play key, so with the library key.
    public static func assistantLane(_ playKey: Data) -> String {
        LibraryWire.hex(linkDerived(playKey, "assistant-tv", 16).withUnsafeBytes { Data($0) })
    }

    /// library-v2's stamp device id: exactly eight random bytes rendered as 16 lowercase ASCII hex characters.
    public static func isStampDeviceID(_ value: String) -> Bool {
        value.utf8.count == 16 && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }
}
