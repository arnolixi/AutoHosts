import Foundation

struct HostsDocument {
    static let begin = "# >>> AutoHosts v1 >>>"
    static let end = "# <<< AutoHosts v1 <<<"
    static let limit = 8 * 1024 * 1024
    let original: Data
    let base: [Line]
    let active: [UUID: String]
    let entries: [HostSyntax.Entry]
    private let entryRanges: [NSRange]
    // This snapshot is immutable; UI refreshes must not hash or rebuild the file.
    let version: String
    let baseText: String

    struct Line {
        let text: String
        let ending: String
        var raw: String { text + ending }
    }

    init(_ data: Data) throws {
        guard data.count <= Self.limit, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw HostsError("hosts 需要是 8 MiB 以内的 UTF-8 文本文件。")
        }
        original = data
        version = digest(data)
        // Foundation strips a leading UTF-8 BOM. Keep it in the editable, byte-exact baseline.
        var baseText = data.starts(with: [0xef, 0xbb, 0xbf]) ? String(decoding: data, as: UTF8.self) : text
        var lines: [Line] = []
        data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var start = 0
            while start < bytes.count {
                let stop = bytes[start...].firstIndex(of: 10) ?? bytes.count
                let crlf = stop < bytes.count && stop > start && bytes[stop - 1] == 13
                let content = bytes[start..<(crlf ? stop - 1 : stop)]
                lines.append(Line(text: String(decoding: content, as: UTF8.self),
                                  ending: stop == bytes.count ? "" : (crlf ? "\r\n" : "\n")))
                start = stop + 1
            }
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
            baseText = lines.map(\.raw).joined()
        }
        base = lines
        self.baseText = baseText
        self.active = active
        var entries: [HostSyntax.Entry] = [], ranges: [NSRange] = []
        var offset = 0
        for (id, line) in lines.enumerated() {
            let length = line.text.utf16.count
            if let entry = HostSyntax.entry(line.text, id: id) {
                entries.append(entry)
                ranges.append(NSRange(location: offset, length: length))
            }
            offset += length + line.ending.utf8.count
        }
        self.entries = entries
        entryRanges = ranges
    }

    func selectedEntries(in selection: NSRange) -> [HostSyntax.Entry] {
        guard selection.length > 0, selection.location >= 0, selection.location != NSNotFound else { return [] }
        var low = 0, high = entryRanges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(entryRanges[mid]) <= selection.location { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < entryRanges.count && entryRanges[end].location - selection.location < selection.length { end += 1 }
        return Array(entries[low..<end])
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
        if groups.isEmpty && ids.isEmpty { return Data(baseText.utf8) }
        let migrated = ids.isEmpty ? [] : entries.filter { ids.contains($0.id) }
        guard migrated.count == ids.count, migrated.allSatisfy(\.canMigrate) else {
            throw HostsError("只能接管完整的自定义映射行。系统基础条目受保护。")
        }
        // Repeated hostnames are advisory in the editor. Preserve distinct addresses,
        // while continuing to collapse identical mappings in the managed block.
        struct Mapping: Hashable { let host: String; let ip: String }
        var required = Set<Mapping>()
        for entry in migrated {
            for domain in entry.domains { required.insert(Mapping(host: HostSyntax.key(domain), ip: entry.ip)) }
        }
        var mappings = Set<Mapping>()
        for entry in entries where !ids.contains(entry.id) {
            for domain in entry.domains {
                mappings.insert(Mapping(host: HostSyntax.key(domain), ip: entry.ip))
            }
        }
        var lines = "", revisions = ""
        var groupIDs: Set<UUID> = []
        for group in groups {
            guard groupIDs.insert(group.id).inserted, HostSyntax.singleLine(group.name),
                  !group.name.trimmingCharacters(in: .whitespaces).isEmpty, group.name.utf8.count <= 256 else {
                throw HostsError("分组名称无效或分组重复。")
            }
            revisions += "# group \(group.id.uuidString) \(try group.revision())\n"
            for raw in group.rules {
                let rule = try raw.checked()
                let mapping = Mapping(host: HostSyntax.key(rule.domain), ip: rule.ip)
                if !required.isEmpty { required.remove(mapping) }
                if mappings.insert(mapping).inserted {
                    if !rule.note.isEmpty { lines += "# note " + rule.note + "\n" }
                    lines += "\(rule.ip)\t\(rule.domain)\n"
                }
            }
        }
        if let missing = required.first {
            throw HostsError("接管会改变 \(missing.host) 的解析，操作已取消。")
        }
        let baseline = ids.isEmpty ? baseText : base.enumerated().lazy.compactMap { ids.contains($0.offset) ? nil : $0.element.raw }.joined()
        let body = revisions + lines
        let block = Self.begin + "\n# sha256 " + digest(Data(body.utf8)) + "\n" + body + Self.end + "\n"
        let result = baseline.isEmpty || baseline.utf8.last == 10 ? baseline + block : block + baseline
        guard result.utf8.count <= Self.limit else { throw HostsError("应用后 hosts 超过 8 MiB。") }
        return Data(result.utf8)
    }
}
