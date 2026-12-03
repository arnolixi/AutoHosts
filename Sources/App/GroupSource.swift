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
        sources[group.id.uuidString] ?? GroupSource.text(for: group.rules)
    }
}

enum GroupSource {
    static func text(for rules: [Rule]) -> String {
        var text = ""
        for rule in rules {
            text += "\(rule.ip)\t\(rule.domain)"
            if !rule.note.isEmpty { text += "  # " + rule.note }
            text += "\n"
        }
        return text
    }

    private struct Fields: Hashable {
        let ip: String
        let domain: String
        let note: String
        init(ip: String, domain: String, note: String) { self.ip = ip; self.domain = domain; self.note = note }
        init(_ rule: Rule) { self.init(ip: rule.ip, domain: rule.domain, note: rule.note) }
    }

    static func rules(_ text: String, previous: [Rule], applied: [Rule]?) throws -> [Rule] {
        var fields: [Fields] = []
        try HostSyntax.readEntries(in: text) { entry in
            for domain in entry.domains { fields.append(Fields(ip: entry.ip, domain: domain, note: entry.note)) }
        } onIssue: { throw $0 }
        // Whitespace, comment-only lines and editing back to the applied content do not create a new hosts revision.
        if let applied, fields.count == applied.count, fields.elementsEqual(applied, by: { $0 == Fields($1) }) {
            return applied
        }
        var prefix = 0
        while prefix < min(fields.count, previous.count), fields[prefix] == Fields(previous[prefix]) { prefix += 1 }
        if prefix == fields.count { return prefix == previous.count ? previous : Array(previous.prefix(prefix)) }
        var matches = Dictionary(grouping: previous.dropFirst(prefix).reversed(), by: Fields.init)
        var result = Array(previous.prefix(prefix))
        result.reserveCapacity(fields.count)
        for field in fields.dropFirst(prefix) {
            result.append(matches[field]?.popLast() ?? Rule(domain: field.domain, ip: field.ip, note: field.note))
        }
        return result
    }
}
