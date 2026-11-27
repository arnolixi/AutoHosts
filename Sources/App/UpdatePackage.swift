import AppKit
import CryptoKit
import Security

struct UpdateRelease: Decodable {
    let version: String
    let build: Int
    let minimumOS: String
    let archive: String
    let bytes: Int
    let sha256: String
    let writer: String

    static func verify(_ manifest: Data, info: [String: Any]) throws -> Self {
        struct Envelope: Decodable { let payload: Data; let signature: Data }
        guard manifest.count <= 32_768, let signed = try? JSONDecoder().decode(Envelope.self, from: manifest),
              let key = Data(base64Encoded: info["AutoHostsUpdateKey"] as? String ?? ""),
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              verifier.isValidSignature(signed.signature, for: signed.payload) else { throw HostsError("更新清单签名无效。") }
        let release = try JSONDecoder().decode(Self.self, from: signed.payload)
        guard release.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              release.build > 0, (1...67_108_864).contains(release.bytes),
              release.archive == "AutoHosts-" + release.version + "-macOS-universal.zip",
              release.sha256.count == 64, release.sha256.allSatisfy(\.isHexDigit),
              release.writer.hasPrefix(Service.helperID + ".r") else { throw HostsError("更新清单的包信息无效。") }
        return release
    }

    func isNewer(than info: [String: Any]) throws -> Bool {
        guard let current = Int(info["CFBundleVersion"] as? String ?? ""),
              let versionNow = info["CFBundleShortVersionString"] as? String else { throw HostsError("当前应用版本无效。") }
        return build > current && version.compare(versionNow, options: .numeric) != .orderedAscending
    }

    func checkOS() throws {
        let parts = minimumOS.components(separatedBy: ".").compactMap(Int.init)
        guard (2...3).contains(parts.count), ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts.count == 3 ? parts[2] : 0))
        else { throw HostsError("此版本需要 macOS " + minimumOS + " 或更高版本。") }
    }
}

enum UpdatePackage {
    static func stage(_ uid: UUID, for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".AutoHosts-update-" + uid.uuidString, isDirectory: true)
    }

    static func validateApp(at app: URL, release: UpdateRelease, trusted: [String: Any]) throws {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == Service.appID, info["CFBundleExecutable"] as? String == "AutoHosts",
              info["CFBundleShortVersionString"] as? String == release.version,
              Int(info["CFBundleVersion"] as? String ?? "") == release.build,
              info["AutoHostsMachService"] as? String == release.writer,
              let pin = trusted["AutoHostsReleaseCertificate"] as? String, pin.count == 40, pin.allSatisfy(\.isHexDigit) else {
            throw HostsError("更新包与签名清单不匹配。")
        }
        for (location, identifier) in [(app, Service.appID), (app.appendingPathComponent("Contents/MacOS/AutoHostsWriter"), Service.helperID)] {
            var code: SecStaticCode?, requirement: SecRequirement?
            let expression = "identifier \"" + identifier + "\" and certificate leaf = H\"" + pin + "\""
            guard SecStaticCodeCreateWithPath(location as CFURL, [], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), requirement) == errSecSuccess else {
                throw HostsError("更新包代码签名校验失败：" + identifier)
            }
        }
    }

    static func prepare(zip: URL, manifest: Data, id: UUID, app: URL, info: [String: Any]) throws {
        let release = try UpdateRelease.verify(manifest, info: info)
        try release.checkOS()
        guard try release.isNewer(than: info) else { throw HostsError("当前版本已是最新。") }
        let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == release.bytes, try digest(Data(contentsOf: zip, options: .mappedIfSafe)) == release.sha256
        else { throw HostsError("下载文件的大小或 SHA-256 与签名清单不一致。") }
        let folder = stage(id, for: app)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let unpack = Process()
            unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unpack.arguments = ["-x", "-k", zip.path, folder.path]
            try unpack.run(); unpack.waitUntilExit()
            guard unpack.terminationStatus == 0 else { throw HostsError("无法展开更新包。") }
            try validateApp(at: folder.appendingPathComponent("AutoHosts.app"), release: release, trusted: info)
            try manifest.write(to: folder.appendingPathComponent("update.json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func swap(_ first: URL, _ second: URL) throws {
        guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // This process runs under the user's account. The pipe is authorized only on a normal app exit.
    @MainActor static func finish(id: UUID, parent: pid_t) async throws {
        guard FileHandle.standardInput.readData(ofLength: 1) == Data([1]) else { return }
        let target = Bundle.main.bundleURL, info = Bundle.main.infoDictionary ?? [:]
        let folder = stage(id, for: target), fresh = folder.appendingPathComponent("AutoHosts.app")
        let receipt = folder.appendingPathComponent("launched")
        var exchanged = false, cleanup = true
        defer { if cleanup { try? FileManager.default.removeItem(at: folder) } }
        do {
            for _ in 0..<300 where kill(parent, 0) == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
            guard kill(parent, 0) != 0, errno == ESRCH else { throw HostsError("旧版本仍在运行。") }
            let release = try UpdateRelease.verify(Data(contentsOf: folder.appendingPathComponent("update.json")), info: info)
            guard try release.isNewer(than: info) else { throw HostsError("此更新不适用于当前版本。") }
            try release.checkOS()
            try validateApp(at: fresh, release: release, trusted: info)
            if release.writer != Service.machName { try WriterClient.retire() }
            try swap(target, fresh)
            exchanged = true
            let launch = NSWorkspace.OpenConfiguration()
            launch.createsNewApplicationInstance = true
            launch.arguments = ["--updated", id.uuidString]
            let running = try await NSWorkspace.shared.openApplication(at: target, configuration: launch)
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath: receipt.path) { return }
                if running.isTerminated { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if !running.isTerminated {
                // Never replace a running application. Leave the previous bundle for recovery.
                cleanup = false
                throw HostsError("新版本仍在启动，上一版本保存在 " + fresh.path)
            }
            throw HostsError("新版本未能完成启动。")
        } catch {
            if exchanged && cleanup {
                do { try swap(target, fresh) } catch { cleanup = false; throw error }
            }
            UserDefaults.standard.set(error.localizedDescription, forKey: "updates.lastError")
            UserDefaults.standard.synchronize()
            if cleanup { _ = try? await NSWorkspace.shared.openApplication(at: target, configuration: .init()) }
            throw error
        }
    }
}
