import Foundation

private func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw HostsError(message) }
}

private func checkLineIndex() throws {
    var state: UInt64 = 42
    func pick(_ n: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1
        return Int((state >> 32) % UInt64(n))
    }
    let text = NSMutableString(string: "a\r\nb\n")
    var index = HostsLineIndex()
    index.update(text, edited: NSRange(location: 0, length: text.length), delta: text.length)
    for _ in 0..<1500 {
        let pos = pick(text.length + 1), len = pick(min(5, text.length - pos) + 1)
        let inserted = ["\r", "\n", "\r\n", "", "abc", "\n\n", "\u{2028}"][pick(7)]
        text.replaceCharacters(in: NSRange(location: pos, length: len), with: inserted)
        let size = inserted.utf16.count
        index.update(text, edited: NSRange(location: pos, length: size), delta: size - len)
        var expected = [0], offset = 0
        while offset < text.length {
            var end = 0, content = 0
            text.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: offset, length: 0))
            if end > content { expected.append(end) }
            offset = end
        }
        guard index.starts == expected else { throw HostsError("增量行号与原文不一致") }
    }
}

private func checkSearch() throws {
    let sources = [
        HostsSearchDocument(groupID: UUID(), name: "partial", text: "192.0.2.1 sub.target.test\n"),
        HostsSearchDocument(groupID: nil, name: "system", text: "# 🐈 e\u{301}\r\n192.0.2.2 sub.target.test TARGET.test. alias\n# target.test\u{2028}target.test")
    ]
    let all = try HostsSearchResults.find("target.test", in: sources, limit: 100)
    try require(all.total == 4 && all.rows.map(\.document) == [1, 1, 1, 0], "完整域名应优先于子域名")
    try require(all.rows.map(\.line) == [2, 3, 4, 1], "CRLF 与 Unicode 换行行号错误")
    try require(all.rows.first?.match == "TARGET.test", "同一行应选中完整别名，忽略末尾域名点")
    for hit in all.rows {
        try require((sources[hit.document].text as NSString).substring(with: hit.range) == hit.match, "UTF-16 跳转范围错误")
    }
    for limit in [-1, 0, 1, 2, 4, 10] {
        let page = try HostsSearchResults.find("target.test", in: sources, limit: limit)
        try require(page.total == 4 && page.rows.count == min(4, max(0, limit)), "分页上限或总数错误")
        try require(page.rows.map(\.range) == Array(all.rows.prefix(max(0, limit))).map(\.range), "分页顺序不稳定")
    }
    let empty = try HostsSearchResults.find("", in: sources, limit: 10)
    let absent = try HostsSearchResults.find("missing", in: sources, limit: 10)
    try require(empty.total == 0 && absent.total == 0, "空查询或无匹配查询错误")
    let large = HostsSearchDocument(groupID: nil, name: "large", text: String(repeating: "127.0.0.1 target.test\n", count: 10_000))
    let page = try HostsSearchResults.find("target.test", in: [large], limit: 5)
    try require(page.total == 10_000 && page.rows.count == 5, "大文档应完整计数并限制结果内存")
}

private func checkDuplicates() throws {
    func key(_ domain: String, _ family: Int = 4) -> HostsDuplicateKey {
        HostsDuplicateKey(kind: .domain, value: HostSyntax.key(domain), family: family)
    }
    let local = "# 🐈 duplicate.test\r\n192.0.2.1 DUPLICATE.test alias.test alias.test\r\n192.0.2.2 duplicate.test.\n::1 dual.test\n127.0.0.1 dual.test\n# 192.0.2.9 dual.test\n"
    try require(HostsDuplicateDocument(text: "# é\n127.0.0.1 a.test") != HostsDuplicateDocument(text: "# e\u{301}\n127.0.0.1 a.test"), "Unicode 等价但偏移不同的编辑必须重新检测")
    let source = HostsDuplicateDocument(text: local)
    let marked = try HostsDuplicateInput(documents: [source]).find()
    try require(Set(marked.groups.map(\.key)) == [key("duplicate.test"), key("alias.test")], "别名、大小写、末尾点、注释或双栈检查错误")
    try require(marked.groups.map { $0.locations.count } == [2, 2], "同一行的所有重复别名都必须保留")
    let peers = [HostsDuplicateDocument(name: "系统", text: "::1 alias.test\n::1 dual.test\n"),
                 HostsDuplicateDocument(groupID: UUID(), name: "其他分组", text: "192.0.2.8 DUAL.test.\n192.0.2.8 absent.test")]
    let shared = try HostsDuplicateInput(documents: [source] + peers).find()
    try require(Set(shared.groups.map(\.key)) == Set(marked.groups.map(\.key)).union([key("dual.test"), key("dual.test", 6)]), "系统与其他分组检查错误")
    for group in shared.groups {
        for location in group.locations {
            let document = shared.documents[location.document].text as NSString
            try require(document.substring(with: location.range) == location.match, "Unicode、CRLF 跳转范围错误")
        }
    }
    let comments = try HostsDuplicateInput(documents: [source], options: .init(comments: true)).find()
    try require(comments.groups.first(where: { $0.key == key("duplicate.test") })?.locations.map(\.line) == [1, 2, 3], "注释中的裸域名未参与检测或位置错误")
    try require(comments.groups.first(where: { $0.key == key("dual.test") })?.locations.map(\.line) == [5, 6], "注释中的完整映射未参与检测")
    let dual = try HostsDuplicateInput(documents: [.init(text: "# dual.test\n::1 dual.test\n127.0.0.1 dual.test")],
                                      options: .init(comments: true)).find()
    let positions = Array(dual.positions(atOrAfter: 3))
    try require(dual.count == 2 && dual.locationCount == 3 && positions.count == 4 &&
                positions[0].range == positions[1].range && positions[0].group != positions[1].group,
                "跨地址族的同一注释需要两个跳转目标，但只计为一个位置")
    try require(dual.positions(atOrAfter: NSMaxRange(positions[0].range)).count == 2, "高亮终点应跳过同一注释的两个目标")
    let addresses = HostsDuplicateDocument(text: "# 🐈 2001:0db8::1\n2001:db8::1 a.test b.test\n2001:0db8:0:0:0:0:0:1 c.test\n# 2001:db8::1")
    let ips = try HostsDuplicateInput(documents: [addresses], options: .init(domains: false, addresses: true)).find()
    try require(ips.count == 1 && ips.groups[0].key.value == "2001:db8::1" && ips.groups[0].locations.count == 2, "IP 规范化或同一行多个别名造成重复计数")
    let commentedIPs = try HostsDuplicateInput(documents: [addresses], options: .init(domains: false, addresses: true, comments: true)).find()
    try require(commentedIPs.groups[0].locations.count == 4 && commentedIPs.groups[0].locations.filter(\.comment).count == 2, "注释中的 IP 未完整列出")
    let none = try HostsDuplicateInput(documents: [addresses], options: .init(domains: false, addresses: false, comments: true)).find()
    try require(none.count == 0, "关闭所有检测仍返回结果")
    let punctuation = "# 🐈【DuP.test.】，123.test；abc::1\nabc::1 dup.test 123.test"
    let tokens = try HostsDuplicateInput(documents: [.init(text: punctuation)], options: .init(addresses: true, comments: true)).find()
    try require(tokens.count == 3 && tokens.locationCount == 6, "注释分隔符、数字域名或十六进制开头的 IPv6 错误")
    for hit in tokens.groups.flatMap(\.locations) {
        try require((punctuation as NSString).substring(with: hit.range) == hit.match, "带表情的注释范围错位")
    }
    let once = try HostsDuplicateInput(documents: [.init(text: "192.0.2.2 duplicate.test\n")]).find()
    try require(once.count == 0, "删除重复项后应清除提示")
    let incomplete = try HostsDuplicateInput(documents: [.init(text: "bad duplicate.test\n# 192.0.2.1 duplicate.test\n192.0.2.2 duplicate.test")]).find()
    try require(incomplete.count == 0, "无效行和注释不能参与默认检查")
    let many = try HostsDuplicateInput(documents: [.init(text: String(repeating: "192.0.2.1 repeat.test repeat.test\n", count: 150))]).find()
    try require(many.count == 1 && many.locationCount == 300 && many.groups[0].locations.last?.line == 150, "完整列表不应截断位置")
}

@main private struct EditorTests {
    static func main() async throws {
        try checkLineIndex()
        print("✓ 1500 次增量编辑的 CRLF、Unicode 换行与行号索引")
        try checkSearch()
        print("✓ 搜索精确匹配、别名、UTF-16、分页边界与大文档")
        try checkDuplicates()
        print("✓ 全部重复位置、同一行别名、跨分组、注释设置、IP 规范化与 300 处跳转范围")
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try HostsSearchResults.find("target", in: [HostsSearchDocument(groupID: nil, name: "", text: "target")], limit: 1)
        }
        do {
            _ = try await cancelled.value
            throw HostsError("取消的搜索仍返回了结果")
        } catch is CancellationError {}
        print("✓ 搜索任务取消")
        let cancelledDuplicates = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try HostsDuplicateInput(documents: [.init(text: "127.0.0.1 example.test")]).find()
        }
        do {
            _ = try await cancelledDuplicates.value
            throw HostsError("取消的重复检查仍返回了结果")
        } catch is CancellationError {}
        print("✓ 重复检查取消")
    }
}
