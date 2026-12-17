#!/usr/bin/env swift
// Ed25519 signatures cover a domain prefix and the original JSON bytes.
import CryptoKit
import Foundation
import Darwin

let domain = Data("NovelSpeaker Irodori model additions v1\n".utf8)
let maxPayload = 128 * 1024
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
func writeNew(_ data: Data, to path: String, mode: mode_t) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: data)
    try file.synchronize()
    try file.close()
}
let args = Array(CommandLine.arguments.dropFirst())
do {
    if args.count == 2, args[0] == "keygen" {
        let key = Curve25519.Signing.PrivateKey()
        try writeNew(key.rawRepresentation, to: args[1], mode: 0o600)
        print(key.publicKey.rawRepresentation.base64EncodedString())
    } else if args.count == 4, args[0] == "sign" {
        let keyURL = URL(fileURLWithPath: args[1])
        let attr = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        guard attr[.type] as? FileAttributeType == .typeRegular,
              let permissions = attr[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0 else {
            fail("The private key must be a regular file with owner-only permissions.")
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: keyURL))
        let payload = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        guard !payload.isEmpty, payload.count <= maxPayload,
              let catalog = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              catalog["version"] as? Int == 1, (catalog["sequence"] as? Int ?? 0) > 0,
              let models = catalog["models"] as? [[String: Any]], models.count <= 32 else {
            fail("Expected a model additions JSON (version 1, positive sequence, at most 32 models).")
        }
        let signature = try key.signature(for: domain + payload)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "payload": payload.base64EncodedString(), "signature": signature.base64EncodedString()
        ], options: [.prettyPrinted, .sortedKeys])
        try writeNew(envelope + Data("\n".utf8), to: args[3], mode: 0o644)
        print("Signed catalog with public key " + key.publicKey.rawRepresentation.base64EncodedString())
    } else {
        fail("Usage: swift sign_irodori_catalog.swift keygen PRIVATE_KEY\n       swift sign_irodori_catalog.swift sign PRIVATE_KEY INPUT.json OUTPUT.json")
    }
} catch {
    fail("Signing operation failed: \(error.localizedDescription)")
}
