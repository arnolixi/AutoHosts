import Foundation
import Security

struct DAVSettings: Codable, Equatable {
    let directory: URL
    let username: String
    var automatic: Bool
    var certificate: DAVCertificate?
    var file: URL { directory.appendingPathComponent("AutoHosts.json", isDirectory: false) }
    var account: String { digest(Data((file.absoluteString + "\0" + username).utf8)) }

    static func syncDirectory(for url: URL) -> URL {
        switch url.path.lowercased() {
        case "", "/", "/webdav": return url.appendingPathComponent("autohosts", isDirectory: true)
        default: return url
        }
    }

    init(address: String, username: String, automatic: Bool, existingDirectory: URL? = nil) throws {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let authority = value.hasSuffix("/") ? value.dropLast() : value[...]
        let isServerOnly = !authority.isEmpty && !authority.contains("/") && !authority.hasSuffix(":")
        let address = isServerOnly ? "https://" + value : value
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else { throw HostsError("请输入完整的 WebDAV 目录地址，用户名和密码请分别填写。") }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.contains(":"), HostSyntax.singleLine(user) else { throw HostsError("用户名不能含冒号或换行。") }
        if let existingDirectory, existingDirectory.appendingPathComponent("", isDirectory: true) == url.appendingPathComponent("", isDirectory: true) {
            self.directory = existingDirectory
        } else {
            self.directory = Self.syncDirectory(for: url)
        }
        self.username = user
        self.automatic = automatic
    }
}

enum DAVKeychain {
    private static func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.autohosts.webdav",
         kSecAttrAccount as String: account]
    }
    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw HostsError("钥匙串：\(SecCopyErrorMessageString(status, nil) as String? ?? String(status))")
        }
    }
    static func read(_ account: String) throws -> String {
        var query = item(account)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        try check(status)
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw HostsError("无法读取 WebDAV 密码，请重新填写。")
        }
        return password
    }
    static func save(_ password: String, account: String) throws {
        var query = item(account)
        let data = Data(password.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrLabel as String] = "AutoHosts WebDAV"
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(query as CFDictionary, nil))
        } else { try check(status) }
    }
    static func remove(_ account: String) throws {
        let status = SecItemDelete(item(account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}

struct DAVCertificate: Codable, Equatable, LocalizedError {
    let host: String
    let port: Int
    let sha256: String

    init(host: String, port: Int, sha256: String) {
        self.host = Self.normalized(host)
        self.port = port
        self.sha256 = sha256
    }

    private static func normalized(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    func belongs(to directory: URL) -> Bool {
        directory.scheme?.lowercased() == "https" && directory.host.map(Self.normalized) == host && (directory.port ?? 443) == port
    }

    var displayFingerprint: String {
        sha256.uppercased().enumerated().reduce(into: "") { result, digit in
            if digit.offset > 0 && digit.offset.isMultiple(of: 8) { result.append(" ") }
            result.append(digit.element)
        }
    }

    var server: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }
    var errorDescription: String? { "请核对服务器证书的 SHA-256 指纹。" }
}

private final class DAVConnectionPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let settings: DAVSettings
    private let lock = NSLock()
    private var rejected: DAVCertificate?

    init(settings: DAVSettings) { self.settings = settings }

    func takeRejectedCertificate() -> DAVCertificate? {
        lock.withLock {
            defer { rejected = nil }
            return rejected
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard !space.isProxy(), let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let presented = DAVCertificate(host: space.host, port: space.port, sha256: digest(SecCertificateCopyData(leaf) as Data))
        guard presented.belongs(to: settings.directory) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if let pinned = settings.certificate {
            if pinned == presented {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        } else if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        lock.withLock { rejected = presented }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct RemoteConfig {
    let document: SyncDocument
    let etag: String?
}

struct DAVClient {
    let settings: DAVSettings
    let password: String
    let session: URLSession
    private let policy: DAVConnectionPolicy

    init(settings: DAVSettings, password: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.settings = settings
        self.password = password
        policy = DAVConnectionPolicy(settings: settings)
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration, delegate: policy, delegateQueue: nil)
    }

    private func send(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        do { return try await session.bytes(for: request, delegate: policy) }
        catch {
            if let certificate = policy.takeRejectedCertificate() { throw certificate }
            throw error
        }
    }

    private func request(_ method: String, at url: URL? = nil) -> URLRequest {
        var req = URLRequest(url: url ?? settings.file)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !settings.username.isEmpty {
            let token = Data((settings.username + ":" + password).utf8).base64EncodedString()
            req.setValue("Basic " + token, forHTTPHeaderField: "Authorization")
        }
        return req
    }
    private func http(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let response = response as? HTTPURLResponse else { throw HostsError("WebDAV 返回了无效响应。") }
        return response
    }
    private func failure(_ status: Int) -> HostsError {
        switch status {
        case 301...399: return HostsError("服务器要求重定向，请填写最终的 WebDAV 目录地址。")
        case 401, 403: return HostsError("WebDAV 拒绝访问（HTTP \(status)），请检查账号、应用专用密码和目录权限。")
        case 404, 409: return HostsError("无法访问 WebDAV 同步路径（HTTP \(status)），请确认地址指向可写入的目录。")
        case 412: return HostsError("服务器配置刚刚被其他设备修改，请重新同步。")
        case 423: return HostsError("服务器文件已锁定，请稍后重试。")
        case 507: return HostsError("服务器存储空间不足。")
        default: return HostsError("WebDAV 请求失败（HTTP \(status)）。")
        }
    }

    func fetch() async throws -> RemoteConfig? {
        let (bytes, raw) = try await send(request("GET"))
        defer { bytes.task.cancel() }
        let response = try http(raw)
        if [404, 409].contains(response.statusCode) { return nil }
        guard response.statusCode == 200 else { throw failure(response.statusCode) }
        guard response.expectedContentLength <= SyncDocument.byteLimit else { throw HostsError("远端配置超过 16 MiB。") }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < SyncDocument.byteLimit else { throw HostsError("远端配置超过 16 MiB。") }
            data.append(byte)
        }
        guard let doc = try? JSONDecoder().decode(SyncDocument.self, from: data) else {
            throw HostsError("远端 AutoHosts.json 不是有效的配置文件。")
        }
        try doc.validate()
        return RemoteConfig(document: doc, etag: response.value(forHTTPHeaderField: "ETag"))
    }

    func put(_ document: SyncDocument, replacing remote: RemoteConfig?) async throws {
        guard let remote else {
            try await write(document, condition: ("If-None-Match", "*"))
            return
        }
        if let tag = remote.etag, tag.count >= 2, tag.first == "\"", tag.last == "\"" {
            try await write(document, condition: ("If-Match", tag))
            return
        }

        // Some DAV servers only expose weak or no ETags. Verify the original content under an exclusive lock.
        let token = try await lock()
        do {
            guard try await fetch()?.document == remote.document else { throw failure(412) }
            try await write(document, condition: ("If", "(\(token))"))
        } catch {
            try? await unlock(token)
            throw error
        }
        try await unlock(token)
    }

    private func status(for request: URLRequest) async throws -> Int {
        let (bytes, raw) = try await send(request)
        defer { bytes.task.cancel() }
        return try http(raw).statusCode
    }

    private func createDirectory(_ directory: URL) async throws {
        let parent = directory.deletingLastPathComponent()
        guard parent != directory else { throw failure(409) }
        var code = try await status(for: request("MKCOL", at: directory))
        if [404, 409].contains(code), parent != parent.deletingLastPathComponent() {
            try await createDirectory(parent)
            code = try await status(for: request("MKCOL", at: directory))
        }
        // Another client may have created the collection already (405). The ensuing
        // conditional PUT still has to succeed before we report a successful sync.
        guard [200, 201, 204, 405].contains(code) else { throw failure(code) }
    }

    private func write(_ document: SyncDocument, condition: (String, String)) async throws {
        var req = request("PUT")
        req.setValue(condition.1, forHTTPHeaderField: condition.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try document.encoded()
        var code = try await status(for: req)
        let directory = settings.file.deletingLastPathComponent()
        if condition.0 == "If-None-Match", [403, 404, 409].contains(code), directory != directory.deletingLastPathComponent() {
            try await createDirectory(directory)
            code = try await status(for: req)
        }
        guard [200, 201, 204].contains(code) else { throw failure(code) }
    }

    private func lock() async throws -> String {
        var req = request("LOCK")
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("Second-60", forHTTPHeaderField: "Timeout")
        req.setValue("*", forHTTPHeaderField: "If-Match")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#.utf8)
        let (bytes, raw) = try await send(req)
        defer { bytes.task.cancel() }
        let response = try http(raw)
        if [405, 501].contains(response.statusCode) {
            throw HostsError("服务器没有强 ETag，也不支持 WebDAV 写锁，无法安全覆盖已有文件。")
        }
        guard response.statusCode == 200 else { throw failure(response.statusCode) }
        guard let token = response.value(forHTTPHeaderField: "Lock-Token"), token.count > 2,
              token.first == "<", token.last == ">", token.dropFirst().dropLast().utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 60 && $0 != 62 }) else {
            throw HostsError("服务器未返回有效的 WebDAV 写锁凭据，请稍后重试。")
        }
        return token
    }

    private func unlock(_ token: String) async throws {
        var req = request("UNLOCK")
        req.setValue(token, forHTTPHeaderField: "Lock-Token")
        let (bytes, raw) = try await send(req)
        defer { bytes.task.cancel() }
        let response = try http(raw)
        guard response.statusCode == 204 else { throw failure(response.statusCode) }
    }
}
