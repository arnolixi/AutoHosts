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
        let host = domain.trimmingCharacters(in: .whitespaces)
        let key = HostSyntax.key(host)
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !key.isEmpty, name.utf8.count <= 253, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }) else { throw HostsError("域名格式无效：\(domain)。请输入主机名或域名，国际化域名请使用 Punycode。") }
        guard let address = HostSyntax.address(ip.trimmingCharacters(in: .whitespaces)) else {
            throw HostsError("IP 地址无效：\(ip)")
        }
        guard !HostSyntax.protected.contains(key) else { throw HostsError("系统基础域名 \(host) 受保护。") }
        guard HostSyntax.singleLine(note), note.utf8.count <= 4096 else { throw HostsError("备注需要为单行，最多 4096 字节。") }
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
    }

    static func entry(_ line: String, id: Int) -> Entry? {
        let pieces = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let body = pieces.first else { return nil }
        let fields = body.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 2, let ip = address(String(fields[0])) else { return nil }
        let note = pieces.count == 2 ? String(pieces[1]).trimmingCharacters(in: .whitespaces) : ""
        return Entry(id: id, ip: ip, domains: fields.dropFirst().map(String.init), note: note)
    }

    static func paste(_ text: String) -> (rules: [Rule], issues: [String]) {
        var rules: [Rule] = [], issues: [String] = []
        for (index, raw) in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            do {
                guard let entry = entry(line, id: index) else { throw HostsError("需要有效的 IP 地址和至少一个域名。") }
                rules += try entry.rules.map { try $0.checked() }
            } catch { issues.append("第 \(index + 1) 行 · \(error.localizedDescription)") }
        }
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
