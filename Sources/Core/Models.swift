import Foundation
import CryptoKit
import Darwin

struct HostsError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

struct Rule: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var domain: String
    var ip: String
    var note = ""

    func checked() throws -> Rule {
        let host = try HostSyntax.checkedHostname(domain)
        guard let address = HostSyntax.address(HostSyntax.trimmed(ip)) else {
            throw HostsError("IP 地址无效：\(ip)")
        }
        try HostSyntax.checkUnprotected(host)
        try HostSyntax.checkNote(note)
        return Rule(id: id, domain: host, ip: address, note: note)
    }
}

struct Group: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var rules: [Rule] = []

    func revision() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try digest(encoder.encode(self))
    }
}

enum HostSyntax {
    static let protected: Set<String> = ["localhost", "localhost.localdomain", "broadcasthost", "ip6-localhost", "ip6-loopback"]
    static func key(_ host: String) -> String {
        (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased()
    }
    fileprivate static func trimmed(_ text: String) -> String {
        let bytes = text.utf8
        if let first = bytes.first, let last = bytes.last, (33...126).contains(first), (33...126).contains(last) { return text }
        return text.trimmingCharacters(in: .whitespaces)
    }
    // Hosts labels are ASCII. Check the original bytes without allocating a string per label.
    static func validHostname(_ host: String) -> Bool {
        let bytes = host.utf8
        let name = bytes.dropLast(bytes.last == 46 ? 1 : 0)
        guard !name.isEmpty, name.count <= 253 else { return false }
        var length = 0, previous: UInt8 = 0
        for byte in name {
            switch byte {
            case 46:
                guard (1...63).contains(length), previous != 45 else { return false }
                length = 0
            case 45 where length == 0: return false
            case 65...90, 97...122, 48...57, 45, 95:
                length += 1
            default: return false
            }
            previous = byte
        }
        return (1...63).contains(length) && previous != 45
    }
    fileprivate static func checkedHostname(_ value: String) throws -> String {
        let host = trimmed(value)
        guard validHostname(host) else { throw HostsError("域名格式无效：\(value)。请输入主机名或域名，国际化域名请使用 Punycode。") }
        return host
    }
    fileprivate static func checkUnprotected(_ host: String) throws {
        if protected.contains(key(host)) { throw HostsError("系统基础域名 \(host) 受保护。") }
    }
    fileprivate static func checkNote(_ note: String) throws {
        guard note.utf8.count <= 4096, singleLine(note) else { throw HostsError("备注需要为单行，最多 4096 字节。") }
    }
    static func singleLine(_ s: String) -> Bool {
        !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }
    static func address(_ value: String) -> String? {
        guard !value.utf8.contains(0) else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if inet_pton(AF_INET, value, &v4) == 1 {
            inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count))
        } else if inet_pton(AF_INET6, value, &v6) == 1 {
            inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count))
        } else { return nil }
        return String(cString: buffer)
    }

    struct Entry: Identifiable {
        var id: Int
        var ip: String
        var domains: [String]
        var note: String
        var canMigrate: Bool {
            domains.allSatisfy { (try? Rule(domain: $0, ip: ip, note: note).checked()) != nil }
        }
        var rules: [Rule] { domains.map { Rule(domain: $0, ip: ip, note: note) } }

        // entry(_:id:) has already validated and normalized the IP for all aliases.
        fileprivate mutating func validateGroupMapping() throws {
            for i in domains.indices {
                let host = try HostSyntax.checkedHostname(domains[i])
                try HostSyntax.checkUnprotected(host)
                if i == 0 { try HostSyntax.checkNote(note) }
                if host.utf8.count != domains[i].utf8.count { domains[i] = host }
            }
        }
    }

    static func entry(_ line: String, id: Int) -> Entry? {
        let pieces = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let body = pieces.first else { return nil }
        let fields = body.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 2, let ip = address(String(fields[0])) else { return nil }
        let note = pieces.count == 2 ? trimmed(String(pieces[1])) : ""
        return Entry(id: id, ip: ip, domains: fields.dropFirst().map(String.init), note: note)
    }

    struct Issue: LocalizedError {
        let line: Int
        let range: NSRange
        let reason: String
        var message: String { "第 \(line) 行 · \(reason)" }
        var errorDescription: String? { message }
    }

    static func readEntries(in text: String, visit: (Entry) -> Void, onIssue: (Issue) throws -> Void) rethrows {
        let source = text as NSString
        var start = 0, number = 1
        while start < source.length {
            let separator = source.rangeOfCharacter(from: .newlines, options: [], range: NSRange(location: start, length: source.length - start))
            let contentEnd = separator.location == NSNotFound ? source.length : separator.location
            let range = NSRange(location: start, length: contentEnd - start)
            let line = trimmed(source.substring(with: range))
            let lineNumber = number
            start = contentEnd
            if start < source.length {
                let terminator = source.character(at: start)
                start += 1
                if terminator == 13 && start < source.length && source.character(at: start) == 10 { start += 1 }
                // VT and FF separate entries in legacy drafts, but TextKit keeps the same logical line.
                if terminator != 11 && terminator != 12 { number += 1 }
            }
            if line.isEmpty || line.hasPrefix("#") { continue }
            do {
                guard var entry = entry(line, id: lineNumber - 1) else { throw HostsError("需要有效的 IP 地址和至少一个域名。") }
                try entry.validateGroupMapping()
                visit(entry)
            } catch { try onIssue(Issue(line: lineNumber, range: range, reason: error.localizedDescription)) }
        }
    }

    static func paste(_ text: String) -> (rules: [Rule], issues: [Issue]) {
        var rules: [Rule] = [], issues: [Issue] = []
        readEntries(in: text, visit: { rules.append(contentsOf: $0.rules) }, onIssue: { issues.append($0) })
        return (rules, issues)
    }
}

struct ApplyRequest: Codable {
    let expected: String
    let groups: [Group]
    var migrating: Set<Int> = []
    var replacementBase: String?
    var validUntil: Date?
}

struct Library: Codable {
    var groups: [Group] = []
    // Immutable revisions allow menu actions and backup restores to use exactly what was applied.
    var revisions: [String: Group] = [:]
}
