import Foundation

struct SystemHostsDraft: Codable {
    let baseVersion: String
    let text: String
}

struct SystemHostsManagement: Codable {
    var enabled = false
    var draft: SystemHostsDraft?
}

/// Store the editable document alongside the original, backwards-compatible groups and revisions.
struct EditorLibrary: Codable {
    var library: Library
    var sources: [String: String]
    var system: SystemHostsManagement
    private enum Keys: String, CodingKey { case sources, system }

    init(library: Library = Library(), sources: [String: String] = [:], system: SystemHostsManagement = SystemHostsManagement()) {
        self.library = library
        self.sources = sources
        self.system = system
    }

    init(from decoder: Decoder) throws {
        library = try Library(from: decoder)
        guard Set(library.groups.map(\.id)).count == library.groups.count else {
            throw HostsError("本地分组包含重复标识，请恢复有效的分组文件。")
        }
        let container = try decoder.container(keyedBy: Keys.self)
        system = try container.decodeIfPresent(SystemHostsManagement.self, forKey: .system) ?? SystemHostsManagement()
        sources = try container.decodeIfPresent([String: String].self, forKey: .sources) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        try library.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(sources, forKey: .sources)
        if system.enabled || system.draft != nil { try container.encode(system, forKey: .system) }
    }

    func text(for group: Group) -> String {
        sources[group.id.uuidString] ?? group.rules.map {
            "\($0.ip)\t\($0.domain)" + ($0.note.isEmpty ? "" : "  # \($0.note)") + "\n"
        }.joined()
    }
}

enum GroupSource {
    private struct Fields: Hashable {
        let ip: String
        let domain: String
        let note: String
        init(_ rule: Rule) { ip = rule.ip; domain = rule.domain; note = rule.note }
    }

    static func rules(_ text: String, previous: [Rule], applied: [Rule]?) throws -> [Rule] {
        let parsed = HostSyntax.paste(text)
        if let issue = parsed.issues.first { throw HostsError(issue) }
        let fields = parsed.rules.map(Fields.init)
        // Whitespace, comment-only lines and editing back to the applied content do not create a new hosts revision.
        if let applied, fields == applied.map(Fields.init) { return applied }
        var matches = Dictionary(grouping: previous.reversed(), by: Fields.init)
        return zip(parsed.rules, fields).map { rule, key in matches[key]?.popLast() ?? rule }
    }

    static func selectedEntries(in document: HostsDocument, range: NSRange) -> [HostSyntax.Entry] {
        guard range.length > 0, range.location != NSNotFound else { return [] }
        var offset = 0
        var lines = Set<Int>()
        for (index, line) in document.base.enumerated() {
            if offset >= NSMaxRange(range) { break }
            let length = line.text.utf16.count
            if NSIntersectionRange(range, NSRange(location: offset, length: length)).length > 0 { lines.insert(index) }
            offset += length + line.ending.utf16.count
        }
        return document.entries.filter { lines.contains($0.id) }
    }
}
