import CryptoKit
@testable import DenKit
import Foundation
import Testing

@Suite("Parental PIN credential")
struct ParentalPINCredentialTests {
    @Test("the wire hash stays compatible with the existing salted SHA-256 format")
    func wireHashCompatibility() {
        let salt = Data(repeating: 0, count: 16)
        let digest = Data(SHA256.hash(data: salt + Data("0000".utf8))).base64EncodedString()
        let stored = "sha256:\(salt.base64EncodedString()):\(digest)"

        #expect(ParentalPINCredential.hashPIN("0000", salt: salt) == stored)
        #expect(ParentalPINCredential.isHash(stored))
        #expect(ParentalPINCredential.isStoredPIN(stored))
        #expect(ParentalPINCredential.matches("0000", stored: stored))
        #expect(ParentalPINCredential.matchesStoredPIN("0000", stored: stored))
        #expect(!ParentalPINCredential.matches("0001", stored: stored))
    }

    @Test("only four ASCII digits are accepted as a new or wire-level plain PIN")
    func plainPINCompatibility() {
        #expect(ParentalPINCredential.isValidPIN("1234"))
        #expect(ParentalPINCredential.isStoredPIN("1234"))
        #expect(ParentalPINCredential.matches("1234", stored: "1234"))
        #expect(ParentalPINCredential.matchesStoredPIN("1234", stored: "1234"))

        for invalid in ["", "123", "12345", "12 4", "abcd", "١٢٣٤", "hunter2"] {
            #expect(!ParentalPINCredential.isValidPIN(invalid), "\(invalid)")
            #expect(!ParentalPINCredential.isStoredPIN(invalid), "\(invalid)")
        }
    }

    @Test("malformed hashes are never recognized as wire credentials")
    func malformedHashes() {
        let validSalt = Data(repeating: 1, count: 16).base64EncodedString()
        let validDigest = Data(repeating: 2, count: 32).base64EncodedString()
        let invalid = [
            "sha256:bad:bad",
            "SHA256:\(validSalt):\(validDigest)",
            "sha256::\(validDigest)",
            "sha256:\(validSalt):",
            "sha256:\(Data(repeating: 1, count: 15).base64EncodedString()):\(validDigest)",
            "sha256:\(validSalt):\(Data(repeating: 2, count: 31).base64EncodedString())",
            "sha256:\(validSalt):\(validDigest):extra",
        ]

        for value in invalid {
            #expect(!ParentalPINCredential.isHash(value), "\(value)")
            #expect(!ParentalPINCredential.isStoredPIN(value), "\(value)")
            #expect(!ParentalPINCredential.matchesStoredPIN(value, stored: value), "\(value)")
        }
    }

    @Test("direct matching preserves pre-format local PIN compatibility")
    func legacyLocalCompatibility() {
        #expect(ParentalPINCredential.matches("hunter2", stored: "hunter2"))
        #expect(!ParentalPINCredential.matches("hunter3", stored: "hunter2"))
        #expect(!ParentalPINCredential.matchesStoredPIN("hunter2", stored: "hunter2"))
        #expect(!ParentalPINCredential.isStoredPIN("hunter2"), "wire callers must reject it before matching")
    }
}
