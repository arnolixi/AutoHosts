import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }
private func check(_ ok: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !ok() { throw Failure(description: message) }
}

@main private struct SystemHostsTests {
    @MainActor static func run() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tx = FileTransaction(hosts: dir.appendingPathComponent("hosts"), backups: dir.appendingPathComponent("backups"))
        let storage = dir.appendingPathComponent("groups.json")
        let initial = "# 系统配置\r\n127.0.0.1 localhost\r\n::1 localhost\r\n255.255.255.255 broadcasthost\r\n# 保留\n"
        try Data(initial.utf8).write(to: tx.hosts)
        var loseReply = false, writes = 0
        func open() -> AppModel {
            AppModel(storageURL: storage, hosts: tx.hosts) { request in
                writes += 1
                let bytes = try tx.apply(request)
                if loseReply { throw HostsError("模拟回复丢失") }
                return bytes
            }
        }
        let model = open()
        let office = Group(name: "办公室", rules: [Rule(domain: "office.test", ip: "192.0.2.21")])
        try model.saveGroup(office)
        try model.setSystemManagement(true)
        let edited = initial + "192.0.2.9\tlocal.test  alias.test # 内网\r\n2001:db8::9 local.test"
        model.editSystem(edited)
        model.edit("# 正在编辑\n192.0.2.21 office.test", in: office.id)
        for _ in 0..<100 where model.pendingSystemDraft != nil || !model.pendingText.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let autosaved = open()
        try check(autosaved.systemDraft?.text == edited && autosaved.text(for: office).hasPrefix("# 正在编辑") && writes == 0,
                  "停止输入后系统和分组草稿应自动保存到磁盘")
        try model.setSystemManagement(false)
        let reopened = open()
        try check(!reopened.store.system.enabled && reopened.systemDraft?.text == edited && writes == 0, "暂停或重启丢失草稿，或提前写入")
        try reopened.setSystemManagement(true)
        try await reopened.applyNetworkGroups([office.id])
        try check(try HostsDocument(tx.read()).baseText == initial && reopened.systemDraft?.text == edited, "切换网络意外应用系统草稿")
        reopened.edit("192.0.2.31 office.test", in: office.id)
        try await reopened.applySystemDraft()
        let live = try HostsDocument(tx.read())
        try check(live.baseText.utf8.elementsEqual(edited.utf8) && live.active[office.id] == (try office.revision()), "原文或当前生效的分组未保留")
        try check(reopened.hasDraft && reopened.systemDraft == nil && open().store.system.enabled, "系统或分组草稿状态错误")
        try check(!String(decoding: try reopened.syncSnapshot().encoded(), as: UTF8.self).contains("alias.test"), "WebDAV 包含系统 hosts 文本")
        print("✓ 接管、暂停、重开、应用、独立的网络分组和 WebDAV 同步范围")

        func blocked(_ text: String, _ reason: String) async throws {
            let before = try tx.read()
            reopened.editSystem(text)
            do { try await reopened.applySystemDraft(); throw Failure(description: "接受了错误输入") }
            catch let e as HostsError { try check(e.message.contains(reason), e.message) }
            try check(try tx.read() == before && reopened.systemDraft?.text == text, "失败改变了文件或丢失了草稿")
            try reopened.discardSystemDraft()
        }
        try await blocked(edited.replacingOccurrences(of: "127.0.0.1 localhost", with: "127.0.0.2 localhost"), "系统基础映射")
        try await blocked(edited + "\nwrong.invalid", "需要有效的 IP")
        let duplicate = edited + "\n192.0.2.13 office.test"
        reopened.editSystem(duplicate)
        try await reopened.applySystemDraft()
        try check(try HostsDocument(tx.read()).baseText == duplicate && reopened.active[office.id] == live.active[office.id],
                  "与已生效分组的域名重复应允许保存系统正文")
        reopened.editSystem(edited)
        try await reopened.applySystemDraft()
        try await blocked(edited + "\n" + HostsDocument.begin, "边界")
        reopened.editSystem(edited + "\n# 自己的修改")
        let outside = "# 外部更新\n" + String(decoding: try tx.read(), as: UTF8.self)
        try Data(outside.utf8).write(to: tx.hosts)
        reopened.reload()
        do { try await reopened.applySystemDraft(); throw Failure(description: "覆盖外部变更") }
        catch let e as HostsError { try check(e.message.contains("其他程序"), e.message) }
        try check(try tx.read() == Data(outside.utf8) && reopened.systemDraft?.text.hasSuffix("# 自己的修改") == true, "外部修改保护失败")
        try reopened.discardSystemDraft()
        print("✓ 基础域名、无效行、管理区与外部写入保护；重复域名可应用")

        let base = try HostsDocument(tx.read()).baseText
        reopened.editSystem(base + "\n# 窗口 A")
        try check(reopened.savePendingText(), "保存窗口 A 的草稿")
        let second = open()
        second.editSystem(base + "\n# 窗口 B")
        try check(second.savePendingText(), "保存窗口 B 的草稿")
        do { try reopened.discardSystemDraft(); throw Failure(description: "过期窗口丢弃了新的草稿") }
        catch is HostsError {}
        do { try await reopened.applySystemDraft(); throw Failure(description: "应用了尚未经用户检查的另一份草稿") }
        catch let e as HostsError { try check(e.message.contains("另一个窗口"), e.message) }
        try check(try tx.read() == Data(outside.utf8) && reopened.systemDraft?.text == second.systemDraft?.text, "并发草稿保护失败")
        try reopened.discardSystemDraft()
        print("✓ 过期窗口无法丢弃或提交另一窗口的草稿")

        let before = try tx.read()
        let retryText = try HostsDocument(before).baseText + "\n# 已提交"
        reopened.editSystem(retryText)
        loseReply = true
        do { try await reopened.applySystemDraft(); throw Failure(description: "模拟断线未报告") }
        catch let e as HostsError { try check(e.message.contains("模拟"), e.message) }
        loseReply = false
        let count = writes
        try await reopened.applySystemDraft()
        try check(writes == count && reopened.systemDraft == nil, "重试产生了多余写入")
        let result = try tx.restore(expected: digest(tx.read()))
        try check(result == before, "无法逐字节恢复最近一次写入")
        reopened.reload()
        let doc = try HostsDocument(result)
        let rows = Set(doc.entries.filter(\.canMigrate).map(\.id))
        reopened.migrate(rows, name: "系统映射", version: doc.version)
        while reopened.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        guard let migrated = reopened.selected else { throw Failure(description: "批量接管缺少新分组") }
        try check(migrated.name == "系统映射" && migrated.rules.count == 3 && reopened.active[migrated.id] != nil, "未批量启用所有自定义映射")
        try check(reopened.text(for: migrated).utf8.elementsEqual(doc.base.enumerated().filter { rows.contains($0.offset) }.map { $0.element.raw }.joined().utf8), "分组丢失原始格式和别名")
        try check(try HostsDocument(tx.read()).entries.allSatisfy { !$0.canMigrate }, "系统仍残留已迁入分组的映射")
        print("✓ 写入回复丢失后重试、备份恢复、批量转分组及原文保留")
        let disabled = Group(name: "保存测试")
        try reopened.saveGroup(disabled)
        reopened.edit("192.0.2.15 first.test", in: disabled.id)
        let previous = try tx.read()
        do { try await reopened.saveGroupToSystem(disabled.id); throw Failure(description: "静默启用了停用分组") }
        catch is HostsError {}
        try check(try tx.read() == previous, "未确认时更改了 hosts")
        let officeRevision = reopened.active[office.id]
        reopened.edit("192.0.2.15 second.test", in: office.id)
        try await reopened.saveGroupToSystem(disabled.id, enableIfNeeded: true)
        reopened.edit("192.0.2.16 first.test", in: disabled.id)
        try await reopened.saveGroupToSystem(disabled.id)
        try check(reopened.active[office.id] == officeRevision && String(decoding: try tx.read(), as: UTF8.self).contains("192.0.2.16\tfirst.test"),
                  "保存当前分组时错误地应用了其他草稿或漏掉当前编辑")
        print("✓ 保存当前分组到系统、停用确认和其他分组草稿隔离")
    }
    static func main() async {
        do { try await run() } catch { fputs("系统接管测试失败：\(error)\n", stderr); exit(1) }
    }
}
