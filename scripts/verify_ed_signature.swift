// Usage: swift verify_ed_signature.swift <file> <base64-public-key> <base64-signature>
// Exit 0 when the Ed25519 signature is valid for the file under that public key.
import Foundation
import CryptoKit

let a = CommandLine.arguments
guard a.count == 4,
      let data = FileManager.default.contents(atPath: a[1]),
      let key = Data(base64Encoded: a[2]),
      let sig = Data(base64Encoded: a[3]),
      let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: key)
else { FileHandle.standardError.write(Data("bad arguments\n".utf8)); exit(2) }
exit(pub.isValidSignature(sig, for: data) ? 0 : 1)
