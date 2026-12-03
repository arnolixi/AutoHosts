import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
private func require(_ yes: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !yes() { throw Failure(message) }
}

// URLProtocol is limited to the synthetic server. Each HTTP request is completed before the next test step.
private final class FixtureDAV: URLProtocol {
    static var files: [String: Data] = [:]
    static var directories: Set<String> = ["/", "/webdav"]
    static var created: [String] = []
    static var concurrentFile: Data?
    static var generation = 0
    static var missingTag = false
    static var supportsLocks = false
    static var locked = false
    static let lockToken = "<urn:uuid:0e287558-9637-4c9b-b503-8dcacd0eb351>"
    static var tag: String { "\"v\(generation)\"" }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var code = 200, body = Data()
        let url = request.url!
        let path = url.path
        let parent = url.deletingLastPathComponent().path
        let expected = "Basic " + Data("dav-fixture:fixture-password".utf8).base64EncodedString()
        if request.value(forHTTPHeaderField: "Authorization") != expected { code = 401 }
        else if request.httpMethod == "MKCOL" {
            if path == "/webdav/forbidden" { code = 403 }
            else if Self.directories.contains(path) || Self.files[path] != nil { code = 405 }
            else if !Self.directories.contains(parent) { code = 409 }
            else {
                Self.directories.insert(path)
                if let data = Self.concurrentFile {
                    Self.files[url.appendingPathComponent("AutoHosts.json").path] = data
                    Self.concurrentFile = nil
                    code = 405
                } else { Self.created.append(path); code = 201 }
            }
        }
        else if url.lastPathComponent != "AutoHosts.json" { code = 409 }
        else if request.httpMethod == "GET" {
            if let data = Self.files[path] { body = data } else { code = 404 }
        } else if !Self.directories.contains(parent) {
            code = 409
        } else if request.httpMethod == "LOCK" && Self.supportsLocks {
            if Self.locked { code = 423 } else { Self.locked = true }
        } else if request.httpMethod == "UNLOCK" && Self.supportsLocks {
            if Self.locked && request.value(forHTTPHeaderField: "Lock-Token") == Self.lockToken {
                Self.locked = false; code = 204
            } else { code = 409 }
        } else if request.httpMethod == "PUT" {
            let matches = Self.files[path] == nil ? request.value(forHTTPHeaderField: "If-None-Match") == "*" :
                request.value(forHTTPHeaderField: "If-Match") == Self.tag
            let hasLock = Self.locked && request.value(forHTTPHeaderField: "If") == "(\(Self.lockToken))"
            if Self.locked ? hasLock : matches {
                if let data = request.httpBody { Self.files[path] = data }
                else if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 8192), result = Data()
                    while true {
                        let n = stream.read(&bytes, maxLength: bytes.count)
                        if n <= 0 { break }
                        result.append(bytes, count: n)
                    }
                    Self.files[path] = result
                }
                Self.generation += 1; code = 201
            } else { code = 412 }
        } else { code = 405 }
        var headers = Self.missingTag ? [:] : ["ETag": Self.tag]
        if request.httpMethod == "LOCK" && code == 200 { headers["Lock-Token"] = Self.lockToken }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@main private struct DAVTests {
    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        if args.count == 5, args[1] == "--rotated-tls" {
            var settings = try DAVSettings(address: args[2], username: "dav-fixture", automatic: false)
            try require(settings.directory.host == "127.0.0.1" && settings.directory.scheme == "https", "仅使用 HTTPS 回环测试服务器")
            settings.certificate = DAVCertificate(host: "127.0.0.1", port: settings.directory.port!, sha256: args[3])
            let api = DAVClient(settings: settings, password: "fixture-password")
            defer { api.session.finishTasksAndInvalidate() }
            do { _ = try await api.fetch(); throw Failure("已更换的服务端证书被自动接受") }
            catch let cert as DAVCertificate {
                try require(cert.sha256 == args[4] && cert != settings.certificate, "没有返回新的服务器指纹")
            }
            print("✓ 同一服务端更换证书后，原有信任无法继续使用")
            return
        }
        let legacy = Data(#"{"directory":"https://example.test/","username":"","automatic":true}"#.utf8)
        try require(try JSONDecoder().decode(DAVSettings.self, from: legacy).certificate == nil, "旧版同步设置未兼容")
        let loopback = CommandLine.arguments.count == 3 && ["--loopback", "--loopback-no-etag"].contains(CommandLine.arguments[1])
        let endpoint = loopback ? CommandLine.arguments[2] : "https://fixture.invalid/webdav/"
        for (path, file) in [("", "/autohosts/AutoHosts.json"), ("/", "/autohosts/AutoHosts.json"),
                             ("/autohosts/", "/autohosts/AutoHosts.json"),
                             ("/webdav", "/webdav/autohosts/AutoHosts.json"),
                             ("/webdav/", "/webdav/autohosts/AutoHosts.json"),
                             ("/team/webdav", "/team/webdav/AutoHosts.json"),
                             ("/webdav/autohosts", "/webdav/autohosts/AutoHosts.json"),
                             ("/webdav/team", "/webdav/team/AutoHosts.json")] {
            let setting = try DAVSettings(address: "http://fixture.invalid:8020" + path, username: "", automatic: false)
            try require(setting.file.path == file && setting.file.port == 8020, "目录地址解析错误：" + path)
        }
        for host in ["dav.example.test:8443", "[::1]:8443"] {
            let https = try DAVSettings(address: "https://" + host + "/autohosts/", username: "", automatic: false)
            for address in [host, host + "/", "https://" + host, "https://" + host + "/"] {
                let setting = try DAVSettings(address: address, username: "", automatic: false)
                try require(setting == https && setting.account == https.account, "根地址未识别为同一连接：" + address)
            }
        }
        for address in ["http:/", "ftp://dav.example.test:8443", "user:secret@dav.example.test:8443"] {
            do { _ = try DAVSettings(address: address, username: "", automatic: false); throw Failure("接受了无效地址：" + address) }
            catch is HostsError {}
        }
        if loopback { try require(URL(string: endpoint)?.host == "127.0.0.1", "仅能写入回环测试服务器") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostsA = dir.appendingPathComponent("hostsA"), hostsB = dir.appendingPathComponent("hostsB")
        let system = Data("127.0.0.1 localhost\n192.0.2.1 private-system.test\n".utf8)
        try system.write(to: hostsA); try system.write(to: hostsB)
        let a = AppModel(storageURL: dir.appendingPathComponent("a.json"), hosts: hostsA)
        let b = AppModel(storageURL: dir.appendingPathComponent("b.json"), hosts: hostsB)
        let suite = "local.autohosts.test." + UUID().uuidString
        let da = UserDefaults(suiteName: suite + ".a")!, db = UserDefaults(suiteName: suite + ".b")!
        defer { da.removePersistentDomain(forName: suite + ".a"); db.removePersistentDomain(forName: suite + ".b") }
        func client(_ settings: DAVSettings, password: String = "fixture-password") -> DAVClient {
            if loopback { return DAVClient(settings: settings, password: password) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FixtureDAV.self]
            return DAVClient(settings: settings, password: password, configuration: config)
        }
        do {
            let editing = DAVSyncController(model: a, defaults: da) { client($0) }
            try editing.editConnection(DAVConnectionDraft(address: "http:/", username: "", automatic: true))
            editing.finishConnectionEditsIfValid()
            let reopened = DAVSyncController(model: a, defaults: da) { client($0) }
            try require(editing.failed && reopened.connectionForm.address == "http:/" && reopened.settings == nil,
                        "未完成的连接配置没有保留或提前生效")
            try reopened.editConnection(DAVConnectionDraft(address: endpoint, username: "", automatic: false))
            try reopened.finishConnectionEdits()
            let saved = DAVSyncController(model: a, defaults: da) { client($0) }
            try require(saved.connectionDraft == nil && saved.settings == reopened.settings && saved.settings != nil,
                        "有效连接配置未自动保存")
            try saved.disconnect()
            print("✓ WebDAV 连接草稿重启恢复和离开设置时保存")
        }
        let sa = DAVSyncController(model: a, defaults: da) { client($0) }
        let sb = DAVSyncController(model: b, defaults: db) { client($0) }
        for sync in [sa, sb] { try sync.configure(address: endpoint, username: "dav-fixture", password: "", automatic: false) }
        if loopback && endpoint.hasPrefix("https:") {
            let expected = ProcessInfo.processInfo.environment["AUTOHOSTS_TEST_CERT_SHA256"]
            for sync in [sa, sb] {
                await sync.synchronize()
                guard let cert = sync.pendingCertificate else { throw Failure("未提示核对自签名证书：\(sync.feedback)") }
                try require(sync.failed && cert.sha256 == expected && cert.belongs(to: URL(string: endpoint)!), "证书指纹不匹配")
                try require(!cert.belongs(to: URL(string: "https://localhost/")!) &&
                            !cert.belongs(to: URL(string: "https://127.0.0.1:1/")!) &&
                            !cert.belongs(to: URL(string: endpoint.replacingOccurrences(of: "https:", with: "http:"))!), "证书例外范围错误")
                try await sync.trustAndSync(cert)
                try require(!sync.failed && sync.pendingCertificate == nil && sync.settings?.certificate == cert, "信任后同步失败：\(sync.feedback)")
            }
            let restartSuite = suite + ".restart"
            let restart = UserDefaults(suiteName: restartSuite)!
            restart.setPersistentDomain(da.persistentDomain(forName: suite + ".a")!, forName: restartSuite)
            defer { restart.removePersistentDomain(forName: restartSuite) }
            let restoredModel = AppModel(storageURL: dir.appendingPathComponent("restored.json"), hosts: hostsA)
            let restored = DAVSyncController(model: restoredModel, defaults: restart) { client($0) }
            try require(restored.settings?.certificate == sa.settings?.certificate, "本机信任未保存")
            await restored.synchronize()
            try require(!restored.failed, "新会话未沿用信任")
            try restored.forgetCertificate()
            await restored.synchronize()
            guard let retry = restored.pendingCertificate else { throw Failure("移除信任后仍接受自签名证书") }
            try await restored.trustAndSync(retry)
            do { try await restored.trustAndSync(retry); throw Failure("已处理的确认被重复使用") } catch is HostsError {}
            let saved = sb.settings!.certificate!
            try sb.configure(address: endpoint, username: "dav-fixture", password: "", automatic: false)
            try require(sb.settings?.certificate == saved, "保存原地址丢失信任")
            print("✓ 自签名证书首次确认、指纹与端点校验、信任持久化和撤销")
        }
        let api = client(sa.settings!)
        defer { api.session.finishTasksAndInvalidate() }
        let g = Group(name: "公共"), x = Group(name: "项目 A"), y = Group(name: "项目 B")
        let raw = "# 注释\r\n\r\n192.0.2.17 one.test alias.test\r\n"
        try a.saveGroup(g); a.edit(raw, in: g.id)
        await sa.synchronize(); try require(!sa.failed, "首次上传：\(sa.feedback)")
        await sb.synchronize(); try require(!sb.failed && b.text(for: g) == raw, "另一台设备下载：\(sb.feedback)")
        let first = try await api.fetch()!
        let nestedURL = URL(string: endpoint)!.appendingPathComponent("办公 网络/mac", isDirectory: true)
        var nestedSettings = try DAVSettings(address: nestedURL.absoluteString, username: "dav-fixture", automatic: false)
        nestedSettings.certificate = sa.settings?.certificate
        let nested = client(nestedSettings)
        defer { nested.session.finishTasksAndInvalidate() }
        try await nested.put(first.document, replacing: nil)
        let nestedFile = try await nested.fetch()
        try require(nestedFile?.document == first.document, "多级目录中的文件无法读取")
        if !loopback {
            try require(FixtureDAV.created == ["/webdav/autohosts", "/webdav/办公 网络", "/webdav/办公 网络/mac"], "创建目录的范围或顺序有误")
            for path in ["forbidden", "occupied", "race"] {
                let url = URL(string: endpoint)!.appendingPathComponent(path)
                let setting = try DAVSettings(address: url.absoluteString, username: "dav-fixture", automatic: false)
                let test = client(setting)
                defer { test.session.finishTasksAndInvalidate() }
                let marker = Data("existing bytes".utf8)
                if path == "occupied" { FixtureDAV.files[url.path] = marker }
                if path == "race" { FixtureDAV.concurrentFile = marker }
                do { try await test.put(first.document, replacing: nil); throw Failure("意外覆盖或接受路径：" + path) }
                catch let error as HostsError {
                    if path == "forbidden" { try require(error.message.contains("403"), error.message) }
                    if path == "occupied" { try require(FixtureDAV.files[url.path] == marker && FixtureDAV.files[setting.file.path] == nil, "同名文件被修改") }
                    if path == "race" { try require(error.message.contains("其他设备") && FixtureDAV.files[setting.file.path] == marker, "目录创建竞争覆盖了已有配置") }
                }
            }
        }
        print("✓ 自动补全目录、逐级创建和自定义目录同步")
        if loopback {
            let withoutTag = CommandLine.arguments[1] == "--loopback-no-etag"
            try require((first.etag == nil) == withoutTag, "测试服务器 ETag 模式不符合预期")
        }
        let portable = String(decoding: try first.document.encoded(), as: UTF8.self)
        try require(!portable.contains("private-system.test") && !portable.contains("fixture-password") && !portable.contains("revisions"), "不应上传设备数据")
        print("✓ 首次创建、鉴权、另一设备下载、原文与同步范围")
        try a.saveGroup(x); try b.saveGroup(y)
        b.edit("# 草稿\nnot-an-ip", in: y.id)
        await sa.synchronize(); await sb.synchronize(); await sa.synchronize()
        try require(a.groups.count == 3 && b.groups.count == 3 && a.syntaxIssues[y.id] != nil, "独立分组合并或无效草稿丢失")
        try sa.configure(address: endpoint, username: "dav-fixture", password: "", automatic: true)
        try a.moveGroup(y.id, to: 0)
        let reordered = a.groups.map(\.id)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let uploaded = try await api.fetch()
        try require(uploaded?.document.groups.map(\.id) == reordered, "仅调整顺序没有自动上传")
        await sb.synchronize()
        try require(!sb.failed && b.groups.map(\.id) == reordered, "另一设备未收到排序")
        try sa.configure(address: endpoint, username: "dav-fixture", password: "", automatic: false)
        for side: ConflictSide in [.local, .remote] {
            try a.moveGroup(a.groups[0].id, to: 1)
            try b.moveGroup(b.groups[2].id, to: 0)
            let chosen = (side == .local ? b.groups : a.groups).map(\.id)
            await sa.synchronize()
            await sb.synchronize()
            try require(sb.conflict?.names == ["分组顺序"], "并发排序未提示冲突")
            await sb.synchronize(prefer: side)
            await sa.synchronize()
            try require(!sa.failed && !sb.failed && [a, b].allSatisfy { $0.groups.map(\.id) == chosen }, "排序选择未传播")
        }
        print("✓ 单端排序自动上传、另一设备下载、并发排序及两种冲突选择")
        a.edit("192.0.2.31 one.test", in: g.id); b.edit("192.0.2.32 one.test", in: g.id)
        await sa.synchronize(); await sb.synchronize()
        try require(sb.conflict?.names == ["公共"] && b.text(for: g).contains(".32"), "两端竞争静默覆盖")
        a.edit("192.0.2.33 one.test", in: g.id); await sa.synchronize()
        await sb.synchronize(prefer: .remote)
        try require(sb.conflict != nil && b.text(for: g).contains(".32"), "冲突选择没有重新核验版本")
        await sb.synchronize(prefer: .remote)
        try require(!sb.failed && b.text(for: g).contains(".33"), "冲突处理")
        print("✓ 独立修改合并、未完成草稿、冲突选择及过期选择保护")
        do { try await api.put(first.document, replacing: first); throw Failure("服务器允许过期 ETag 写入") }
        catch let error as HostsError { try require(error.message.contains("其他设备"), error.message) }
        do { try await api.put(first.document, replacing: nil); throw Failure("无条件重建了现有文件") }
        catch let error as HostsError { try require(error.message.contains("其他设备"), error.message) }
        let stale = try b.syncSnapshot()
        b.edit("127.0.0.1 latest.test", in: x.id)
        do { try b.importSync(stale, expected: stale); throw Failure("传输中的编辑被覆盖") }
        catch let e as HostsError { try require(e.message.contains("草稿已更改"), e.message) }
        await sb.synchronize(); await sa.synchronize()
        try require(try Data(contentsOf: hostsA) == system && Data(contentsOf: hostsB) == system, "同步写入了系统 hosts")
        print("✓ 条件创建、条件更新和传输期间本地编辑保护")
        let active = try b.checkedDraft(g)
        let file = try HostsDocument(system)
        let bytes = try file.render(ApplyRequest(expected: file.version, groups: [active]))
        try bytes.write(to: hostsB)
        try a.delete(g); await sa.synchronize(); await sb.synchronize()
        try require(sb.failed && sb.feedback.contains("先停用") && b.groups.contains(where: { $0.id == g.id }), "误删生效分组")
        try require(try Data(contentsOf: hostsB) == bytes, "远端操作改变本机启用状态")
        try system.write(to: hostsB); await sb.synchronize()
        try require(!sb.failed && !b.groups.contains(where: { $0.id == g.id }), "删除未传播")
        print("✓ 删除传播、保护生效分组与系统文件")
        try sb.configure(address: endpoint, username: "dav-fixture", password: "", automatic: true)
        b.edit("::1 autosave.test", in: x.id)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let automatic = try await api.fetch()!
        try require(automatic.document.groups.first(where: { $0.id == x.id })?.text == "::1 autosave.test", "自动同步未触发")
        try require(automatic.document.version == 1 && automatic.document.preferences == nil, "默认分组同步需要兼容旧版")
        sa.setIncludePreferences(true)
        da.set(false, forKey: "menuBar")
        let rule = NetworkRule(condition: .wifi, value: "Office", groups: [x.id])
        da.set(try JSONEncoder().encode(NetworkPreferences(enabled: true, rules: [rule])), forKey: NetworkPreferences.defaultsKey)
        await sa.synchronize()
        await sb.synchronize()
        try require(!sb.failed && db.object(forKey: "menuBar") == nil, "未开启设置同步的设备被改写")
        sb.setIncludePreferences(true)
        db.set(false, forKey: "workspaceShowsSidebar")
        await sb.synchronize()
        await sa.synchronize()
        let savedPreferences = try SyncedPreferences.read(db)
        let localNetwork = try JSONDecoder().decode(NetworkPreferences.self, from: db.data(forKey: NetworkPreferences.defaultsKey)!)
        try require(!sa.failed && !sb.failed && !localNetwork.enabled && localNetwork.rules == [rule]
                    && !savedPreferences.menuBar && !savedPreferences.sidebar && SyncedPreferences.read(da) == savedPreferences,
                    "设置合并、跨设备恢复或设备级网络开关错误")
        var aKeys = SearchBindings(), bKeys = SearchBindings()
        aKeys.all = SearchShortcut("j", [.command, .shift])
        bKeys.all = SearchShortcut("k", [.command, .shift])
        da.set(try JSONEncoder().encode(aKeys), forKey: SearchBindings.defaultsKey)
        db.set(try JSONEncoder().encode(bKeys), forKey: SearchBindings.defaultsKey)
        await sa.synchronize()
        await sb.synchronize()
        try require(sb.conflict?.names == ["搜索快捷键"], "设置冲突未提示")
        await sb.synchronize(prefer: .remote)
        try require(!sb.failed && SyncedPreferences.read(db).shortcuts == aKeys, "设置冲突处理失败")
        db.set(true, forKey: "workspaceShowsSidebar")
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let settingsUpload = try await api.fetch()!
        try require(settingsUpload.document.version == 2 && settingsUpload.document.preferences?.sidebar == true, "仅修改设置未触发自动同步")
        sa.setIncludePreferences(false)
        await sa.synchronize()
        let preserved = try await api.fetch()!
        try require(preserved.document.preferences == settingsUpload.document.preferences, "关闭设置同步后丢失远端设置")
        print("✓ 设置同步兼容旧文件、保留本机网络开关、独立合并、冲突选择和单独改设置自动上传")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("a.json"))
        await sa.synchronize()
        try require(!sa.failed && a.groups.count == 2, "本机文件丢失被误认为删除所有远端分组")
        let bad = client(sa.settings!, password: "wrong")
        defer { bad.session.finishTasksAndInvalidate() }
        do { _ = try await bad.fetch(); throw Failure("认证错误未报告") }
        catch let e as HostsError { try require(e.message.contains("拒绝访问"), e.message) }
        if !loopback {
            FixtureDAV.missingTag = true
            let noTag = try await api.fetch()!
            do { try await api.put(noTag.document, replacing: noTag); throw Failure("缺少 ETag 仍然覆盖") }
            catch let e as HostsError { try require(e.message.contains("ETag"), e.message) }
            FixtureDAV.supportsLocks = true
            try await api.put(noTag.document, replacing: noTag)
            try require(!FixtureDAV.locked, "成功写入后没有释放锁")
            do { try await api.put(first.document, replacing: RemoteConfig(document: first.document, etag: nil)); throw Failure("锁内未核验旧版本") }
            catch let e as HostsError { try require(e.message.contains("其他设备") && !FixtureDAV.locked, e.message) }
            FixtureDAV.files[api.settings.file.path] = Data("not a sync document".utf8); await sa.synchronize()
            try require(sa.failed && FixtureDAV.files[api.settings.file.path] == Data("not a sync document".utf8), "损坏远端被覆盖")

            let oldSuite = suite + ".legacy"
            let defaults = UserDefaults(suiteName: oldSuite)!
            defer { defaults.removePersistentDomain(forName: oldSuite) }
            for path in ["", "/webdav"] {
                let address = "https://fixture.invalid" + path
                let oldData = try JSONSerialization.data(withJSONObject: ["directory": address + "/", "username": "", "automatic": false])
                let old = try JSONDecoder().decode(DAVSettings.self, from: oldData)
                defaults.set(oldData, forKey: "webdav.settings.v1")
                let oldCheck = try JSONSerialization.data(withJSONObject: ["account": old.account, "hashes": [:], "date": 0])
                defaults.set(oldCheck, forKey: "webdav.checkpoint.v1")
                let configured = DAVSyncController(model: a, defaults: defaults) { client($0) }
                try configured.configure(address: address, username: "", password: "", automatic: true)
                try require(configured.settings?.file == old.file && configured.lastSync != nil, "已有连接更改了同步位置")
                defaults.removeObject(forKey: "webdav.checkpoint.v1")
                let retry = DAVSyncController(model: a, defaults: defaults) { client($0) }
                await retry.synchronize()
                try require(retry.settings?.file.path == path + "/autohosts/AutoHosts.json" && retry.lastSync == nil && retry.failed,
                            "未成功的旧连接应重试新目录，鉴权失败不能记作同步成功")
            }
            print("✓ 保留旧连接的同步位置，未成功的旧连接采用新目录")
        }
        print("✓ 自动同步和异常响应")
    }
    static func main() async {
        setbuf(stdout, nil)
        do { try await run() } catch { fputs("WebDAV 测试失败：\(error)\n", stderr); exit(1) }
    }
}
