import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// den-spec's pairing vectors (the `spec/` submodule). Den Web's pair.ts runs the same ones, so passing both means
/// the TV and a browser pair with each other.
@Suite("Pairing v1 (den-spec)")
struct PairingTests {
    private struct ScalarMult: Decodable {
        let s: String
        let point: String
        let result: String
        enum CodingKeys: String, CodingKey { case s, point = "X", result }
    }

    private struct Vectors: Decodable {
        struct Cpace: Decodable {
            let prs, ci, sid, g, ya, yb: String
            let dataA, shareA, dataB, shareB, k, isk: String
            let scalarMultVfy: ScalarMult
            let invalidPoints: [String]
            enum CodingKeys: String, CodingKey {
                case prs, ci, sid, g, ya, yb, scalarMultVfy, invalidPoints
                case dataA = "ADa", shareA = "Ya", dataB = "ADb", shareB = "Yb", k = "K", isk = "ISK"
            }
        }
        struct CodeCase: Decodable {
            struct Parsed: Decodable { let nameplate: String; let secret: String }
            let input: String
            let parsed: Parsed?
        }
        struct Pairing: Decodable {
            struct Wrong: Decodable { let b: String }
            struct Sealed: Decodable { let key: String; let nonce: String; let d: String }
            struct Link: Decodable { let linkKey: String; let inbox: String; let enc: String }
            let secret, sid, joinerLabel, hostLabel, ya, yb, a, b, c: String
            let wrongSecret: Wrong
            let handover: Sealed
            let handoverWithHostDeviceId: Sealed
            let link: Link
        }
        let cpace: Cpace
        let codes: [CodeCase]
        let pairing: Pairing
    }

    private let vectors: Vectors
    private var p: Vectors.Pairing { vectors.pairing }

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: root.appending(path: "spec/vectors/pairing-v1.json")))
    }

    private func hex(_ text: String) throws -> Data { try #require(LibraryWire.fromHex(text)) }
    private func b64(_ text: String) throws -> Data { try #require(LibraryWire.fromBase64url(text)) }

    private var handover: Pairing.Handover {
        get throws {
            Pairing.Handover(host: p.hostLabel, linkKey: try hex(p.link.linkKey), libraryKey: Data(0..<32))
        }
    }

    @Test("runs the CPace draft's ristretto255 vectors")
    func test_draftVectors() throws {
        let c = vectors.cpace
        let g = Pairing.generator(prs: try hex(c.prs), ci: try hex(c.ci), sid: try hex(c.sid))
        #expect(LibraryWire.hex(g) == c.g)
        let shareA = Pairing.scalarMult(try hex(c.ya), g)
        let shareB = Pairing.scalarMult(try hex(c.yb), g)
        #expect([LibraryWire.hex(shareA), LibraryWire.hex(shareB)] == [c.shareA, c.shareB])
        #expect(LibraryWire.hex(Pairing.scalarMult(try hex(c.ya), shareB)) == c.k)
        #expect(LibraryWire.hex(Pairing.scalarMult(try hex(c.yb), shareA)) == c.k)
        let isk = Pairing.intermediateKey(sid: try hex(c.sid), k: try hex(c.k), shareA: shareA, dataA: try hex(c.dataA),
                                          shareB: shareB, dataB: try hex(c.dataB))
        #expect(LibraryWire.hex(isk) == c.isk)
        let vfy = c.scalarMultVfy
        #expect(LibraryWire.hex(Pairing.scalarMult(try hex(vfy.s), try hex(vfy.point))) == vfy.result)
        for bad in c.invalidPoints {
            #expect(Pairing.scalarMult(try hex(vfy.s), try hex(bad)) == Data(count: 32), "\(bad)")
        }
    }

    @Test("reads a typed code, refusing anything that isn't 12 alphabet characters")
    func test_codes() {
        for code in vectors.codes {
            let parsed = Pairing.parseCode(code.input)
            #expect(parsed?.nameplate == code.parsed?.nameplate && parsed?.secret == code.parsed?.secret, "\(code.input)")
        }
        #expect(Pairing.parseCode("abcd efgh-jklm")?.display == "ABCD-EFGH-JKLM")
        let secret = Pairing.newSecret()
        #expect(secret.count == 8 && secret.allSatisfy(Pairing.alphabet.contains))
    }

    @Test("plays both sides of the pinned pairing")
    func test_pairing() throws {
        let sid = try hex(p.sid)
        let joiner = Pairing.Joiner(secret: p.secret, sid: sid, label: p.joinerLabel, scalar: try hex(p.ya))
        #expect(LibraryWire.base64url(joiner.message) == p.a)
        let host = try #require(Pairing.Host(secret: p.secret, sid: sid, label: p.hostLabel, a: joiner.message,
                                             scalar: try hex(p.yb)))
        #expect(LibraryWire.base64url(host.message) == p.b)
        #expect(host.joiner == p.joinerLabel)
        let joined = try #require(joiner.finish(host.message))
        #expect(LibraryWire.base64url(joined.message) == p.c)
        #expect(joined.host == p.hostLabel)
        #expect(LibraryWire.hex(joined.handoverKey.withUnsafeBytes { Data($0) }) == p.handover.key)
        #expect(host.confirm(joined.message))

        // The pinned `d` opens, and what this side seals opens on the other.
        #expect(joined.open(try b64(p.handover.d)) == (try handover))
        let sealed = try host.seal(try handover)
        #expect(joined.open(sealed) == (try handover))
        #expect(Pairing.linkCredential(try hex(p.link.linkKey)) == p.link.inbox)
        #expect(Pairing.wakeInboxID("0123456789abcdef0123456789abcdef0123456789abcdef")
            == "04d970191021f3f41c1b167c40a3673f0dfce37da758a7d291d2582f5ab06310")
        #expect(Pairing.wakeInboxID(p.link.inbox)
            == "9f172550e8f60822b619c9bcf457b074d99aa68c607698fd2c85f16c003ff72f")
        #expect(Pairing.wakeInboxID(p.link.inbox)?.count == 64)
        #expect(Pairing.wakeInboxID(p.link.inbox) != p.link.inbox)
        #expect(Pairing.wakeInboxID(p.link.inbox.uppercased()) == nil)
        #expect(Pairing.wakeInboxID(p.link.inbox + "00") == nil)
        let enc = Pairing.linkEncryptionKey(try hex(p.link.linkKey)).withUnsafeBytes { Data($0) }
        #expect(LibraryWire.hex(enc) == p.link.enc)
    }

    @Test("the optional host device id round-trips while the old pinned handover still opens")
    func test_handoverDeviceIdentity() throws {
        let sid = try hex(p.sid)
        let joiner = Pairing.Joiner(secret: p.secret, sid: sid, label: p.joinerLabel, scalar: try hex(p.ya))
        let host = try #require(Pairing.Host(secret: p.secret, sid: sid, label: p.hostLabel, a: joiner.message,
                                             scalar: try hex(p.yb)))
        let joined = try #require(joiner.finish(host.message))
        #expect(joined.open(try b64(p.handover.d))?.hostDeviceId == nil)
        #expect(joined.open(try b64(p.handoverWithHostDeviceId.d))?.hostDeviceId == "a1b2c3d4e5f60718")
        let identified = Pairing.Handover(host: p.hostLabel, hostDeviceId: "a1b2c3d4e5f60718",
                                          linkKey: try hex(p.link.linkKey), libraryKey: Data(0..<32))
        #expect(joined.open(try host.seal(identified)) == identified)
    }

    @Test("stamp ids are exact lowercase ASCII and malformed present handover ids reject the handover")
    func test_handoverRejectsMalformedDeviceIdentity() throws {
        #expect(Pairing.isStampDeviceID("a1b2c3d4e5f60718"))
        for malformed in ["A1b2c3d4e5f60718", "a1b2c3d4e5f6071", "ａ1b2c3d4e5f60718", "0123456789abcdeg"] {
            #expect(!Pairing.isStampDeviceID(malformed), "\(malformed)")
        }

        let sid = try hex(p.sid)
        let joiner = Pairing.Joiner(secret: p.secret, sid: sid, label: p.joinerLabel, scalar: try hex(p.ya))
        let host = try #require(Pairing.Host(secret: p.secret, sid: sid, label: p.hostLabel, a: joiner.message,
                                             scalar: try hex(p.yb)))
        let joined = try #require(joiner.finish(host.message))
        let raw = #"{"v":1,"host":"Living room","hostDeviceId":"A1b2c3d4e5f60718","#
            + #""linkKey":"ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8","#
            + #""libraryKey":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"}"#
        let sealed = try AES.GCM.seal(Data(raw.utf8), using: joined.handoverKey,
                                      nonce: AES.GCM.Nonce(data: Data(0x20...0x2b)),
                                      authenticating: Data("den/pair/v1/handover".utf8))
        #expect(joined.open(try #require(sealed.combined)) == nil)
    }

    @Test("stops at the host's message when the host has another secret")
    func test_wrongSecret() throws {
        let joiner = Pairing.Joiner(secret: p.secret, sid: try hex(p.sid), label: p.joinerLabel, scalar: try hex(p.ya))
        #expect(joiner.finish(try b64(p.wrongSecret.b)) == nil)
    }

    @Test("refuses malformed messages, the identity share, a tampered tag and a tampered handover")
    func test_malformed() throws {
        let sid = try hex(p.sid)
        let a = try b64(p.a)
        let respond = { (message: Data) in
            Pairing.Host(secret: p.secret, sid: sid, label: p.hostLabel, a: message, scalar: try hex(p.yb))
        }
        #expect(try respond(a + Data([0])) == nil)
        #expect(try respond(a.dropLast()) == nil)
        let wrongRole = Pairing.lvCat(a.subdata(in: 1..<33), Pairing.lvCat(Data("host".utf8), Data("Mac".utf8)))
        #expect(try respond(wrongRole) == nil)
        let identity = Pairing.lvCat(Data(count: 32), Pairing.lvCat(Data("joiner".utf8), Data("Mac".utf8)))
        #expect(try respond(identity) == nil)

        let joiner = Pairing.Joiner(secret: p.secret, sid: sid, label: p.joinerLabel, scalar: try hex(p.ya))
        var b = try b64(p.b)
        b[b.count - 1] ^= 1
        #expect(joiner.finish(b) == nil)
        let host = try #require(try respond(a))
        let joined = try #require(joiner.finish(host.message))
        #expect(!host.confirm(joined.message.dropLast() + Data([0])))
        #expect(joined.open(try b64(p.handover.d).dropLast()) == nil)
    }

    @Test("cleans a label as den-edge does")
    func test_labels() {
        #expect(Pairing.cleanLabel("  Mac\u{7} · Chrome ") == "Mac · Chrome")
        #expect(Pairing.cleanLabel(String(repeating: "é", count: 99)).unicodeScalars.count == Pairing.maxLabel)
    }
}
