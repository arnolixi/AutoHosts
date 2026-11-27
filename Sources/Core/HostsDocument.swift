import Foundation

struct HostsDocument {
    static let begin = "# >>> AutoHosts v1 >>>"
    static let end = "# <<< AutoHosts v1 <<<"
    static let limit = 8 * 1024 * 1024
    let original: Data
    let base: [Line]
    let active: [UUID: String]
    let entries: [HostSyntax.Entry]
    var version: String { digest(original) }
    var baseText: String { base.map(\.raw).joined() }

    struct Line {
        let text: String
        let ending: String
        var raw: String { text + ending }
    }

    init(_ data: Data) throws {
        guard data.count <= Self.limit, !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw HostsError("hosts 需要是 8 MiB 以内的 UTF-8 文本文件。")
        }
        original = data
        var lines: [Line] = []
        var start = data.startIndex
        while start < data.endIndex {
            let stop = data[start...].firstIndex(of: 10) ?? data.endIndex
            let crlf = stop < data.endIndex && stop > start && data[stop - 1] == 13
            let bytes = data[start..<(crlf ? stop - 1 : stop)]
            lines.append(Line(text: String(decoding: bytes, as: UTF8.self),
                              ending: stop == data.endIndex ? "" : (crlf ? "\r\n" : "\n")))
            start = stop < data.endIndex ? stop + 1 : stop
        }
        let starts = lines.indices.filter { lines[$0].text == Self.begin }
        let ends = lines.indices.filter { lines[$0].text == Self.end }
        var active: [UUID: String] = [:]
        if !starts.isEmpty || !ends.isEmpty {
            guard starts.count == 1, ends.count == 1, let a = starts.first, let b = ends.first,
                  b > a + 1 else { throw HostsError("AutoHosts 管理区的边界不完整，请检查 hosts 原文。") }
            let contents = lines[(a + 2)..<b].map(\.raw).joined()
            guard lines[a + 1].text == "# sha256 " + digest(Data(contents.utf8)) else {
                throw HostsError("AutoHosts 管理区已被外部修改。请检查原文并恢复管理区，或移除该区后重新载入。")
            }
            for line in lines[(a + 2)..<b] where line.text.hasPrefix("# group ") {
                let parts = line.text.split(separator: " ")
                guard parts.count == 4, let id = UUID(uuidString: String(parts[2])),
                      active[id] == nil, parts[3].count == 64, parts[3].allSatisfy(\.isHexDigit) else {
                    throw HostsError("无法识别 AutoHosts 分组记录。")
                }
                active[id] = String(parts[3])
            }
            lines.removeSubrange(a...b)
        }
        base = lines
        self.active = active
        entries = lines.enumerated().compactMap { HostSyntax.entry($0.element.text, id: $0.offset) }
    }

    func render(_ request: ApplyRequest) throws -> Data {
        guard request.expected == version else { throw HostsError("hosts 已在外部更改。请重新载入并检查后再应用。") }
        if let replacement = request.replacementBase {
            guard request.migrating.isEmpty else { throw HostsError("请分开应用系统编辑和分组迁移。") }
            let edited = try HostsDocument(Data(replacement.utf8))
            guard edited.baseText.utf8.elementsEqual(replacement.utf8) else {
                throw HostsError("分组管理区由 AutoHosts 生成，请在对应分组中修改。")
            }
            try validateSystemEdit(edited)
            return try edited.renderGroups(request.groups, migrating: [])
        }
        return try renderGroups(request.groups, migrating: request.migrating)
    }

    private func validateSystemEdit(_ edited: HostsDocument) throws {
        // Legacy lines may use syntax outside the group editor's supported grammar.
        // Keep untouched lines verbatim and validate newly written mappings.
        var existing = base.reduce(into: [String: Int]()) { $0[$1.text, default: 0] += 1 }
        for (i, line) in edited.base.enumerated() {
            if let count = existing[line.text], count > 0 {
                existing[line.text] = count - 1
                continue
            }
            let text = line.text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !text.replacingOccurrences(of: "\t", with: "").unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
            }) else { throw HostsError("第 \(i + 1) 行含无效控制字符。") }
            if text.isEmpty || text.hasPrefix("#") { continue }
            guard let entry = HostSyntax.entry(text, id: i) else { throw HostsError("第 \(i + 1) 行需要有效的 IP 地址和域名。") }
            for rule in entry.rules where !HostSyntax.protected.contains(HostSyntax.key(rule.domain)) {
                do { _ = try rule.checked() }
                catch { throw HostsError("第 \(i + 1) 行 · " + error.localizedDescription) }
            }
        }
        func protectedMappings(_ document: HostsDocument) -> [String: Set<String>] {
            var result: [String: Set<String>] = [:]
            for entry in document.entries {
                for name in entry.domains {
                    let key = HostSyntax.key(name)
                    if HostSyntax.protected.contains(key) { result[key, default: []].insert(entry.ip) }
                }
            }
            return result
        }
        guard protectedMappings(self) == protectedMappings(edited) else {
            throw HostsError("请保留 localhost、broadcasthost 等原有系统基础映射及其地址。")
        }
    }

    private func renderGroups(_ groups: [Group], migrating ids: Set<Int>) throws -> Data {
        let migrated = entries.filter { ids.contains($0.id) }
        guard migrated.count == ids.count, migrated.allSatisfy(\.canMigrate) else {
            throw HostsError("只能接管完整的自定义映射行。系统基础条目受保护。")
        }
        // Keep the address families independent; unrelated pre-existing system conflicts are preserved.
        struct Key: Hashable { let host: String; let v6: Bool }
        var mappings: [Key: [String: String]] = [:]
        for entry in entries where !ids.contains(entry.id) {
            for domain in entry.domains {
                let key = Key(host: HostSyntax.key(domain), v6: entry.ip.contains(":"))
                mappings[key, default: [:]][entry.ip] = "系统 Hosts · 第 \(entry.id + 1) 行"
            }
        }
        var lines: [String] = [], revisions: [String] = [], included: [Key: Set<String>] = [:]
        var conflicts: [String] = []
        var groupIDs: Set<UUID> = []
        for group in groups {
            guard groupIDs.insert(group.id).inserted, HostSyntax.singleLine(group.name),
                  !group.name.trimmingCharacters(in: .whitespaces).isEmpty, group.name.utf8.count <= 256 else {
                throw HostsError("分组名称无效或分组重复。")
            }
            revisions.append("# group \(group.id.uuidString) \(try group.revision())")
            for raw in group.rules {
                let rule = try raw.checked()
                let key = Key(host: HostSyntax.key(rule.domain), v6: rule.ip.contains(":"))
                let existing = mappings[key] ?? [:]
                let others = existing.filter { $0.key != rule.ip }.sorted { $0.key < $1.key }
                if !others.isEmpty {
                    let sources = others.map { "\($0.value) → \($0.key)" } + ["\(group.name) → \(rule.ip)"]
                    conflicts.append("\(rule.domain)\n" + sources.joined(separator: "；"))
                }
                included[key, default: []].insert(rule.ip)
                if existing[rule.ip] == nil {
                    mappings[key, default: [:]][rule.ip] = group.name
                    if !rule.note.isEmpty { lines.append("# note " + rule.note) }
                    lines.append("\(rule.ip)\t\(rule.domain)")
                }
            }
        }
        if !conflicts.isEmpty { throw HostsError("域名冲突，请修改规则或停用分组。\n\n" + conflicts.joined(separator: "\n\n")) }
        for entry in migrated {
            for host in entry.domains {
                let key = Key(host: HostSyntax.key(host), v6: entry.ip.contains(":"))
                guard included[key]?.contains(entry.ip) == true else { throw HostsError("接管会改变 \(host) 的解析，操作已取消。") }
            }
        }
        let baseline = base.enumerated().compactMap { ids.contains($0.offset) ? nil : $0.element.raw }.joined()
        if groups.isEmpty { return Data(baseline.utf8) }
        let body = (revisions + lines).joined(separator: "\n") + "\n"
        let block = Self.begin + "\n# sha256 " + digest(Data(body.utf8)) + "\n" + body + Self.end + "\n"
        let result = baseline.isEmpty || baseline.utf8.last == 10 ? baseline + block : block + baseline
        guard result.utf8.count <= Self.limit else { throw HostsError("应用后 hosts 超过 8 MiB。") }
        return Data(result.utf8)
    }
}
