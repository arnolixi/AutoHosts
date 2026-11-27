import CryptoKit
import Foundation

let fm = FileManager.default
let app = URL(fileURLWithPath: "build/AutoHosts.app")
guard let info = Bundle(url: app)?.infoDictionary,
      let version = info["CFBundleShortVersionString"] as? String,
      version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
      let build = Int(info["CFBundleVersion"] as? String ?? ""),
      let minimum = info["LSMinimumSystemVersion"] as? String,
      let writer = info["AutoHostsMachService"] as? String,
      let seed = Data(base64Encoded: ProcessInfo.processInfo.environment["AUTOHOSTS_UPDATE_KEY"] ?? "") else {
    fatalError("Invalid release metadata or missing signing key")
}
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
guard key.publicKey.rawRepresentation.base64EncodedString() == info["AutoHostsUpdateKey"] as? String else {
    fatalError("Update signing key does not match application")
}
let out = URL(fileURLWithPath: "build/release", isDirectory: true)
try fm.createDirectory(at: out, withIntermediateDirectories: true)
let archive = "AutoHosts-" + version + "-macOS-universal.zip"
let zip = URL(fileURLWithPath: "build/AutoHosts.zip")
let bytes = try Data(contentsOf: zip, options: .mappedIfSafe)
let payload: [String: Any] = ["version": version, "build": build, "minimumOS": minimum, "archive": archive,
    "bytes": bytes.count, "sha256": SHA256.hash(data: bytes).map { String(format: "%02x",$0) }.joined(), "writer": writer]
let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
let signature = try key.signature(for: data)
let envelope = ["payload": data.base64EncodedString(), "signature": signature.base64EncodedString()]
try JSONEncoder().encode(envelope).write(to: out.appendingPathComponent("update.json"), options: .atomic)
try fm.moveItem(at: zip, to: out.appendingPathComponent(archive))
