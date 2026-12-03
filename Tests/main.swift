import Foundation
import Darwin

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}
func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(message) }
}
func rejected(_ contains: String? = nil, _ work: () throws -> Void) throws {
    do { try work() }
    catch {
        if let contains { try check(error.localizedDescription.contains(contains), "错误缺少 \(contains)：\(error)") }
        return
    }
    throw Failure("操作应当被拒绝")
}
func fixture(_ text: String, _ test: (FileTransaction) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tx = FileTransaction(hosts: dir.appendingPathComponent("hosts"), backups: dir.appendingPathComponent("backups"))
    try Data(text.utf8).write(to: tx.hosts)
    try test(tx)
}
func rule(_ host: String = "api.example.test", _ ip: String = "192.0.2.12") -> Rule { Rule(domain: host, ip: ip) }
func doc(_ text: String) throws -> HostsDocument { try HostsDocument(Data(text.utf8)) }
func applying(_ doc: HostsDocument, _ groups: [Group], _ lines: Set<Int> = []) throws -> Data {
    try doc.render(ApplyRequest(expected: doc.version, groups: groups, migrating: lines))
}
let a = Group(name: "公共服务", rules: [rule()])
let baseline = "# existing\r\n127.0.0.1 localhost\r\n\n"
let tests: [(String, () throws -> Void)] = [
    ("排序、副本及全部停用保留分组原文和系统映射", {
        try MainActor.assumeIsolated {
            try fixture(baseline) { tx in
                let url = tx.hosts.deletingLastPathComponent().appendingPathComponent("groups.json")
                let long = Group(name: String(repeating: "🐈", count: 64), rules: [rule("long.test")])
                let active = try tx.apply(ApplyRequest(expected: digest(tx.read()), groups: [a, long]))
                let library = Library(groups: [a, long], revisions: [try a.revision(): a, try long.revision(): long])
                try JSONEncoder().encode(library).write(to: url)
                var writes = 0, changes = 0
                let model = AppModel(storageURL: url, hosts: tx.hosts) { request in
                    writes += 1
                    return try tx.apply(request)
                }
                model.onConfigurationChange = { changes += 1 }
                try model.moveGroup(long.id, to: 0)
                try model.moveGroup(long.id, to: 0)
                try check(changes == 1, "排序应只通知一次")
                let raw = "# 🐈\r\n  192.0.2.42  edited.test  # 草稿\r\n"
                model.edit(raw, in: a.id)
                let copy = try model.duplicateGroup(a), second = try model.duplicateGroup(a)
                try check(copy.name == a.name + " 副本" && second.name == a.name + " 副本 2", "副本重名")
                try check(model.active[copy.id] == nil && model.selection == second.id && model.text(for: copy) == raw, "副本草稿或选区")
                let originalRule = try model.checkedDraft(a).rules[0]
                try check(copy.rules.count == 1 && copy.rules[0].domain == "edited.test" && copy.rules[0].id != originalRule.id, "副本规则未独立")
                model.edit("bad", in: long.id)
                let invalid = try model.duplicateGroup(long)
                let invalid2 = try model.duplicateGroup(long)
                try check([invalid, invalid2].allSatisfy { $0.name.utf8.count <= 256 } && invalid2.name.hasSuffix(" 副本 2"), "长名称截断")
                try check(model.syntaxIssues[invalid.id] != nil && model.text(for: invalid) == "bad", "无效草稿副本")
                let reopened = AppModel(storageURL: url, hosts: tx.hosts)
                try check(reopened.groups.map(\.id) == [long.id, invalid2.id, invalid.id, a.id, second.id, copy.id], "重开后顺序错误")
                try check(reopened.text(for: copy) == raw && writes == 0 && tx.read() == active, "排序或复制写入 hosts")
                model.disableAllGroups()
                let deadline = Date().addingTimeInterval(3)
                while model.busy && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
                model.disableAllGroups()
                try check(model.active.isEmpty && writes == 1 && model.lastAction == "已停用所有分组" && tx.read() == Data(baseline.utf8), "全部停用")
            }
        }
    }),
    ("损坏的本地重复分组被拒绝且不会覆盖原文件", {
        try MainActor.assumeIsolated {
            try fixture(baseline) { tx in
                let url = tx.hosts.deletingLastPathComponent().appendingPathComponent("groups.json")
                let bytes = try JSONEncoder().encode(EditorLibrary(library: Library(groups: [a, a])))
                try bytes.write(to: url)
                let model = AppModel(storageURL: url, hosts: tx.hosts)
                try check(model.problem?.contains("重复标识") == true, "重复标识应显示可恢复错误")
                try rejected { try model.saveGroup(Group(name: "new")) }
                try check(try Data(contentsOf: url) == bytes, "损坏的文件不应被新空库覆盖")
            }
        }
    }),
    ("草稿状态缓存在编辑、保存、重命名和外部重载后保持准确", {
        try MainActor.assumeIsolated {
            try fixture(baseline) { tx in
                let url = tx.hosts.deletingLastPathComponent().appendingPathComponent("groups.json")
                let library = EditorLibrary(library: Library(groups: [a], revisions: [try a.revision(): a]))
                try JSONEncoder().encode(library).write(to: url)
                _ = try tx.apply(ApplyRequest(expected: digest(tx.read()), groups: [a]))
                let model = AppModel(storageURL: url, hosts: tx.hosts)
                try check(!model.hasDraft && !model.hasDraft, "已生效分组不应显示草稿")
                model.edit("192.0.2.99 api.example.test\n", in: a.id)
                try check(model.hasDraft, "待保存编辑应立即标记")
                try check(model.savePendingText() && model.hasDraft, "保存后仍应待应用")
                model.edit("# comment\n192.0.2.12 api.example.test\n", in: a.id)
                try check(model.savePendingText() && !model.hasDraft, "恢复生效内容应清除标记")
                var renamed = a
                renamed.name = "renamed"
                try model.saveGroup(renamed)
                try check(model.hasDraft, "名称也是分组版本的一部分")
                try JSONEncoder().encode(library).write(to: url)
                model.reload()
                try check(!model.hasDraft, "外部重载必须使缓存失效")
                let missing = Library(groups: [], revisions: library.library.revisions)
                try JSONEncoder().encode(missing).write(to: url)
                model.reload()
                try check(model.groups == [a] && !model.hasDraft, "hosts 未变化时也应从生效版本恢复本地缺失的分组")
                let external = Data("# external\n".utf8)
                try external.write(to: tx.hosts)
                model.reload()
                try check(model.document?.original == external && model.active.isEmpty, "外部修改需替换缓存的 hosts 快照")
            }
        }
    }),
    ("旧分组以原文打开，格式编辑保留生效版本", {
        let legacy = Library(groups: [a], revisions: [try a.revision(): a])
        let editor = try JSONDecoder().decode(EditorLibrary.self, from: JSONEncoder().encode(legacy))
        try check(editor.text(for: a) == "192.0.2.12\tapi.example.test\n", "旧数据回显")
        let raw = "# 本地开发\r\n\r\n192.0.2.12    api.example.test\r\n"
        let rules = try GroupSource.rules(raw, previous: a.rules, applied: a.rules)
        try check(rules == a.rules, "格式修改不应改变规则 ID")
        var updated = editor
        updated.sources[a.id.uuidString] = raw
        let saved = try JSONEncoder().encode(updated)
        try check(try JSONDecoder().decode(EditorLibrary.self, from: saved).text(for: a) == raw, "原文往返")
        try check(try JSONDecoder().decode(Library.self, from: saved).revisions == legacy.revisions, "既有版本兼容")
    }),
    ("旧分组正文缓存跟随外部重载，草稿与生效快照独立", {
        try MainActor.assumeIsolated {
            try fixture(baseline) { tx in
                let url = tx.hosts.deletingLastPathComponent().appendingPathComponent("groups.json")
                let hash = try a.revision()
                var library = Library(groups: [a], revisions: [hash: a])
                try JSONEncoder().encode(library).write(to: url)
                let model = AppModel(storageURL: url, hosts: tx.hosts)
                let applied = model.appliedText(for: a, revision: hash)
                try check(model.text(for: a) == applied, "旧正文第一次生成")
                var updated = a
                updated.rules[0].note = "修改后的备注"
                library.groups = [updated]
                try JSONEncoder().encode(library).write(to: url)
                model.reload()
                try check(model.text(for: a).contains("修改后的备注") && model.appliedText(for: a, revision: hash) == applied,
                          "外部重载后正文与快照串用")
                model.edit("未保存", in: a.id)
                try check(model.text(for: updated) == "未保存" && model.appliedText(for: a, revision: hash) == applied,
                          "待保存原文必须优先于正文缓存")
            }
        }
    }),
    ("编辑相同映射按出现次序复用规则标识", {
        let one = rule("one.test"), two = rule("two.test"), duplicate = rule("one.test")
        let previous = [one, two, duplicate]
        let text = GroupSource.text(for: [one, duplicate, two, rule("new.test")])
        let edited = try GroupSource.rules(text, previous: previous, applied: nil)
        try check(edited.prefix(3).map(\.id) == [one.id, duplicate.id, two.id] && !previous.map(\.id).contains(edited[3].id),
                  "相同前缀、重复映射或新增映射的标识错误")
        try check(try GroupSource.rules(GroupSource.text(for: [one, two]), previous: previous, applied: nil) == [one, two], "截断后标识改变")
    }),
    ("原文选区按 UTF-16 定位，多别名和系统条目整行识别", {
        let d = try doc("# 🐈 开发\r\n127.0.0.1 localhost\r\n192.0.2.1 a.test b.test\n::1 v6.test")
        let text = d.base.map(\.raw).joined() as NSString
        let custom = d.selectedEntries(in: text.range(of: "b.test\n::1"))
        try check(custom.count == 2 && custom[0].domains == ["a.test", "b.test"], "多行选区")
        let mixed = d.selectedEntries(in: text.range(of: "localhost\r\n192.0.2.1"))
        try check(mixed.count == 2 && !mixed[0].canMigrate, "受保护行未识别")
        try check(d.selectedEntries(in: NSRange(location: 0, length: 0)).isEmpty, "空选区")
        let separator = NSRange(location: NSMaxRange(text.range(of: "localhost")), length: 2)
        try check(d.selectedEntries(in: separator).isEmpty, "单独选中换行不能迁移映射")
        try check(d.selectedEntries(in: NSRange(location: text.length, length: 1)).isEmpty, "末尾越界选区")
    }),
    ("分组切换、无效草稿重启恢复、修复和清空", {
        try MainActor.assumeIsolated {
            try fixture(baseline) { tx in
                let url = tx.hosts.deletingLastPathComponent().appendingPathComponent("groups.json")
                let model = AppModel(storageURL: url, hosts: tx.hosts)
                let b = Group(name: "另一个分组")
                try model.saveGroup(a)
                try model.saveGroup(b)
                let invalid = "# 未完成\n\n127.0."
                model.edit(invalid, in: a.id)
                let other = "::1 v6.test alias.test  # 本机\n"
                model.edit(other, in: b.id)
                try check(model.savePendingText(), "保存原文")
                let reopened = AppModel(storageURL: url, hosts: tx.hosts)
                try check(reopened.text(for: a) == invalid && reopened.text(for: b) == other, "草稿串组或丢失")
                try rejected("第 3 行") { _ = try reopened.checkedDraft(a) }
                try check(reopened.syntaxIssues.mapValues(\.line) == [a.id: 3], "重载后错误行号不准确")
                try check(try reopened.checkedDraft(b).rules.map(\.domain) == ["v6.test", "alias.test"], "另一分组被阻塞")
                reopened.edit("192.0.2.33 api.example.test\n", in: a.id)
                try check(reopened.savePendingText(), "修复草稿")
                try check(try reopened.checkedDraft(a).rules.first?.ip == "192.0.2.33", "仍使用旧 IP")
                reopened.edit("", in: a.id)
                try check(reopened.savePendingText(), "空草稿保存")
                try check(try reopened.checkedDraft(a).rules.isEmpty && reopened.text(for: a).isEmpty, "清空后残留规则")
                try check(try tx.read() == Data(baseline.utf8), "编辑草稿改写了系统文件")
            }
        }
    }),
    ("粘贴别名、IPv6、备注和准确行号", {
        let parsed = HostSyntax.paste("# 服务\r\n192.0.2.2 a.test b.test # office\r\n::1 v6.test\r\nbad")
        try check(parsed.rules.count == 3 && parsed.rules.first?.note == "office", "导入映射")
        try check(parsed.issues.count == 1 && parsed.issues[0].line == 4 && parsed.issues[0].message.contains("第 4 行"), "错误行号")
        let legacy = HostSyntax.paste("# comment\u{b}::1 vt.test\u{c}::1 ff.test\r\nbad")
        try check(legacy.rules.map(\.domain) == ["vt.test", "ff.test"] && legacy.issues.first?.line == 2, "兼容旧草稿中的换行分隔符")
        let partial = HostSyntax.paste("::1 ok.test -bad\r\ninvalid\n::1 valid.test")
        try check(partial.rules.map(\.domain) == ["valid.test"] && partial.issues.map(\.line) == [1, 2], "错误行的部分别名泄入结果")
    }),
    ("拒绝危险字符和受保护域名", {
        let label = String(repeating: "a", count: 63)
        let fullName = [label, label, label, String(repeating: "b", count: 61)].joined(separator: ".")
        try check(try rule("\u{a0}" + fullName + ".\u{a0}").checked().domain == fullName + ".", "合法长度、根域点或 Unicode 空白处理错误")
        for invalid in [fullName + "x.", label + "a.test", "a-.b", "a.-b", ".a", "a.."] {
            try rejected { _ = try rule(invalid).checked() }
        }
        for invalid in ["foo\nbar", "-foo", "foo..test", "https://host", "LOCALHOST.", "BROADCASTHOST"] {
            try rejected { _ = try rule(invalid).checked() }
        }
        try rejected { _ = try Rule(domain: "ok.test", ip: "1.2.3.4\u{0}garbage").checked() }
        try rejected { _ = try Rule(domain: "ok.test", ip: "::1", note: "a\n127.0.0.1 hi").checked() }
    }),
    ("启停后原样恢复换行和原文", {
        for original in ["", baseline, "\u{feff}# UTF-8\r\n", "# no newline", "# empty\n\n\n", "127.0.0.1 localhost"] {
            let base = try doc(original), written = try HostsDocument(applying(base, [a]))
            try check(base.baseText.utf8.elementsEqual(original.utf8), "原始文本字节")
            try check(written.active[a.id] == a.revision(), "快照版本")
            try check(try applying(written, []) == base.original, "字节级还原")
            try check(try applying(written, [a]) == written.original, "重复应用")
        }
    }),
    ("去重、IPv4 与 IPv6 并存", {
        let b = Group(name: "双栈", rules: [rule("API.EXAMPLE.TEST."), rule("api.example.test", "2001:0db8::1")])
        let text = String(decoding: try applying(doc(""), [a,b]), as: UTF8.self)
        try check(text.components(separatedBy: "192.0.2.12\t").count == 2, "同映射重复")
        try check(text.contains("2001:db8::1\tapi.example.test"), "双栈")
    }),
    ("备注独立成行，不会被系统解析成别名", {
        let group = Group(name: "注释", rules: [Rule(domain: "test.example", ip: "127.0.0.1", note: "开发 env")])
        let result = String(decoding: try applying(doc(""), [group]), as: UTF8.self)
        try check(result.contains("# note 开发 env\n127.0.0.1\ttest.example\n"), "备注混入了解析行")
    }),
    ("同族重复允许应用且保留全部不同地址", {
        let b = Group(name: "项目 A", rules: [rule("API.EXAMPLE.TEST.", "192.0.2.99")])
        for groups in [[a, b], [Group(name: "同组重复", rules: a.rules + b.rules + a.rules)]] {
            let out = try applying(doc(""), groups)
            let text = String(decoding: out, as: UTF8.self)
            try check(text.contains("192.0.2.99\tAPI.EXAMPLE.TEST.") && text.contains("192.0.2.12\tapi.example.test"), "不同地址被丢弃")
            try check(text.components(separatedBy: "192.0.2.12\t").count == 2, "相同映射未去重")
            try check(try HostsDocument(out).active.count == groups.count, "重复使分组启用失败")
        }
        try fixture("192.0.2.99 api.example.test\n") { tx in
            let before = try tx.read()
            let out = try tx.apply(ApplyRequest(expected: digest(before), groups: [a, b]))
            let text = String(decoding: out, as: UTF8.self)
            try check(text.contains("192.0.2.99 api.example.test\n") && text.contains("192.0.2.12\tapi.example.test"), "与系统条目重复不应阻止写入")
            try check(try tx.restore(expected: digest(out)) == before, "包含重复映射的写入仍需支持完整恢复")
        }
    }),
    ("接管整行别名，保护基础条目", {
        let d = try doc("# 原有信息\n127.0.0.1 localhost\n192.0.2.2 first second # 说明\n")
        let e = d.entries[1], group = Group(name: "接管", rules: e.rules)
        let out = try HostsDocument(applying(d, [group], [e.id]))
        try check(out.entries.count == 1 && out.base[0].text == "# 原有信息", "只迁移选中行")
        try check(out.active[group.id] != nil, "立即启用")
        try rejected { _ = try applying(d, [a], [e.id]) }
        try rejected { _ = try applying(d, [group], [1]) }
        try rejected { _ = try applying(d, [group], [100]) }
    }),
    ("发现损坏或被外部编辑的管理区", {
        try rejected { _ = try doc(HostsDocument.begin) }
        let text = String(decoding: try applying(doc(baseline), [a]), as: UTF8.self)
        try rejected { _ = try doc(text.replacingOccurrences(of: "192.0.2.12", with: "192.0.2.25")) }
    }),
    ("写入保留权限，连续修改可恢复最近一版", {
        try fixture(baseline) { tx in
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: tx.hosts.path)
            let first = try tx.apply(ApplyRequest(expected: digest(tx.read()), groups: [a]))
            let second = try tx.apply(ApplyRequest(expected: digest(first), groups: []))
            try check(second == Data(baseline.utf8), "删除管理区")
            try check(try tx.restore(expected: digest(second)) == first, "恢复上一次")
            let attrs = try FileManager.default.attributesOfItem(atPath: tx.hosts.path)
            try check((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o640, "权限")
        }
    }),
    ("过期的写入及恢复不覆盖外部修改", {
        try fixture(baseline) { tx in
            let expected = digest(try tx.read())
            _ = try tx.apply(ApplyRequest(expected: expected, groups: [a]))
            let external = Data("# external edit\n".utf8)
            try external.write(to: tx.hosts)
            try rejected { _ = try tx.apply(ApplyRequest(expected: expected, groups: [])) }
            try rejected { _ = try tx.restore(expected: digest(external)) }
            try check(try tx.read() == external, "外部修改丢失")
        }
    }),
    ("超时请求无法在稍后生效", {
        try fixture(baseline) { tx in
            let input = try tx.read()
            let late = ApplyRequest(expected: digest(input), groups: [a], validUntil: .distantPast)
            try rejected("超时") { _ = try tx.apply(late) }
            try check(try tx.read() == input, "已过期的请求写入了 hosts")
        }
    }),
    ("备份失败时原文件完好，拒绝符号链接", {
        try fixture(baseline) { tx in
            try Data().write(to: tx.backups)
            try rejected { _ = try tx.apply(ApplyRequest(expected: digest(tx.read()), groups: [a])) }
            try check(try tx.read() == Data(baseline.utf8), "写入失败破坏原文")
            let link = tx.hosts.deletingLastPathComponent().appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tx.hosts)
            try rejected { _ = try FileTransaction(hosts: link, backups: tx.backups).read() }
        }
    }),
    ("草稿和已应用版本可独立恢复", {
        var draft = a
        draft.rules = [rule("draft.test")]
        let library = Library(groups: [draft], revisions: [try a.revision(): a])
        let read = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        try check(read.revisions[a.revision()] == a && read.groups == [draft], "草稿覆盖已应用版本")
    })
]
var failed = false
for (name, test) in tests {
    do { try test(); print("✓", name) }
    catch { failed = true; print("✗", name, error) }
}
print("\(tests.count) 组测试")
exit(failed ? 1 : 0)
