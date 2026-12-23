#!/usr/bin/env swift
// FP-3 — sign (or key-gen for) a dataset descriptor, so a Feature Provider can prove its identity.
//
//   scripts/sign-dataset.swift keygen
//       → prints a fresh Ed25519 keypair. The PUBLIC key is what you pin in Den; keep the private one
//         wherever you publish from (never in this repo).
//
//   scripts/sign-dataset.swift sign <dataset.meta.json> <private-key-base64>
//       → prints `ed25519:…`. Put it in the descriptor's `signature` field (den-atlas reads it from the
//         meta and serves it on /dataset.json).
//
// The payload MUST match `DatasetSignature.signingPayload` and the box's `deploy/atlas-dataset-sync.sh`
// byte for byte — `den.dataset.v2`, a field-tagged, newline-joined canonical form, because JSON key order
// isn't stable across encoders. Keep them in step; `DatasetSignatureTests.test_payloadShape` pins the shape
// on the app side.
//
// Platform crypto only (CryptoKit), matching the app-side constraint: no third-party crypto, no private API.

import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// Mirrors `DatasetSignature.signingPayload`: the two versions, then one `key=value` line for every
/// top-level `…Sha256` string field, sorted by key in byte order. Every checksum the meta declares is
/// signed, so an artifact added later is covered without a change here.
func signingPayload(meta: [String: Any]) -> Data {
    func required(_ key: String) -> String {
        if let value = meta[key] as? String { return value }
        if let value = meta[key] as? Int { return String(value) }
        fail("dataset.meta.json is missing required field '\(key)'")
    }
    let checksums = meta.compactMapValues { $0 as? String }.filter { $0.key.hasSuffix("Sha256") }
    let keys = checksums.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    let lines = ["den.dataset.v2",
                 "datasetVersion=\(required("datasetVersion"))",
                 "taxonomyVersion=\(required("taxonomyVersion"))"]
        + keys.map { "\($0)=\(checksums[$0] ?? "")" }
    return Data(lines.joined(separator: "\n").utf8)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "keygen":
    let key = Curve25519.Signing.PrivateKey()
    print("private (keep secret): \(key.rawRepresentation.base64EncodedString())")
    print("public  (pin in Den):  ed25519:\(key.publicKey.rawRepresentation.base64EncodedString())")

case "sign":
    guard arguments.count == 3 else { fail("usage: sign-dataset.swift sign <dataset.meta.json> <private-key-base64>") }
    guard let metaData = FileManager.default.contents(atPath: arguments[1]),
          let meta = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] else {
        fail("cannot read \(arguments[1]) as JSON")
    }
    guard let rawKey = Data(base64Encoded: arguments[2]),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawKey) else {
        fail("private key must be base64 of the 32 raw bytes")
    }
    guard let signature = try? key.signature(for: signingPayload(meta: meta)) else {
        fail("signing failed")
    }
    print("ed25519:\(signature.base64EncodedString())")

default:
    fail("usage: sign-dataset.swift [keygen | sign <dataset.meta.json> <private-key-base64>]")
}
