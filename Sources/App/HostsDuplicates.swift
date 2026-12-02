import Foundation

struct HostsDuplicateOptions: Equatable, Sendable {
    static let domainsKey = "duplicates.domains"
    static let addressesKey = "duplicates.addresses"
    static let commentsKey = "duplicates.comments"
    var domains = true
    var addresses = false
    var comments = false
}

struct HostsDuplicateDocument: Equatable, Sendable {
    var groupID: UUID? = nil
    var name = "当前文档"
    var text: String
    var snapshot = false
    var original = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.groupID == rhs.groupID && lhs.name == rhs.name && lhs.snapshot == rhs.snapshot &&
            lhs.original == rhs.original && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct HostsDuplicateKey: Hashable, Sendable {
    enum Kind: String, Sendable { case domain, address }
    let kind: Kind
    let value: String
    // Comment mentions without an address can match either address family.
    var family = 0
    var label: String { kind == .address ? "IP" : (family == 6 ? "域名 · IPv6" : "域名") }
}

struct HostsDuplicateOccurrence: Equatable, Sendable, Identifiable {
    let document: Int
    let line: Int
    let column: Int
    let range: NSRange
    let match: String
    let comment: Bool
    var id: String { "\(document):\(range.location):\(range.length)" }
}

struct HostsDuplicateGroup: Equatable, Sendable, Identifiable {
    let key: HostsDuplicateKey
    let locations: [HostsDuplicateOccurrence]
    var id: HostsDuplicateKey { key }
}

struct HostsDuplicateReport: Equatable, Sendable {
    let documents: [HostsDuplicateDocument]
    let groups: [HostsDuplicateGroup]
    let locationCount: Int
    var count: Int { groups.count }

    init(documents: [HostsDuplicateDocument] = [], groups: [HostsDuplicateGroup] = []) {
        self.documents = documents
        self.groups = groups
        locationCount = Set(groups.flatMap { $0.locations.map(\.id) }).count
    }
}

struct HostsDuplicateInput: Equatable, Sendable {
    let documents: [HostsDuplicateDocument]
    var options = HostsDuplicateOptions()

    func find() throws -> HostsDuplicateReport {
        try Task.checkCancellation()
        guard options.domains || options.addresses else { return HostsDuplicateReport(documents: documents) }
        var entries: [HostsDuplicateKey: [HostsDuplicateOccurrence]] = [:]
        var domains = Set<String>(), addresses = Set<String>()
        for (index, document) in documents.enumerated() {
            if index > 0 && entries.isEmpty { break }
            try scan(document.text, document: index) { key, occurrence in
                if index == 0 {
                    if key.kind == .domain { domains.insert(key.value) } else { addresses.insert(key.value) }
                } else if key.kind == .domain ? !domains.contains(key.value) : !addresses.contains(key.value) {
                    return
                }
                entries[key, default: []].append(occurrence)
            }
        }
        // Resolve unqualified comment mentions once, without quadratic scans of all domains.
        var families: [String: Set<Int>] = [:]
        for key in entries.keys where key.kind == .domain && key.family != 0 {
            families[key.value, default: []].insert(key.family)
        }
        for key in Array(entries.keys) where key.kind == .domain && key.family == 0 {
            try Task.checkCancellation()
            if let matches = families[key.value], let mentions = entries.removeValue(forKey: key) {
                for family in matches {
                    entries[HostsDuplicateKey(kind: .domain, value: key.value, family: family), default: []] += mentions
                }
            }
        }
        var groups: [HostsDuplicateGroup] = []
        for (key, occurrences) in entries {
            try Task.checkCancellation()
            guard occurrences.count > 1, occurrences.contains(where: { $0.document == 0 }) else { continue }
            let sorted = occurrences.sorted {
                $0.document == $1.document ? $0.range.location < $1.range.location : $0.document < $1.document
            }
            groups.append(HostsDuplicateGroup(key: key, locations: sorted))
        }
        groups.sort {
            let a = $0.locations[0].range.location, b = $1.locations[0].range.location
            if a != b { return a < b }
            if $0.key.value != $1.key.value { return $0.key.value < $1.key.value }
            return $0.key.family < $1.key.family
        }
        return HostsDuplicateReport(documents: documents, groups: groups)
    }

    private static let commentTokens = try! NSRegularExpression(pattern: "[A-Za-z0-9_:.\\-]+")

    private func scan(_ text: String, document: Int,
                      visit: (HostsDuplicateKey, HostsDuplicateOccurrence) -> Void) throws {
        let source = text as NSString
        var offset = 0, line = 1
        while offset < source.length {
            try Task.checkCancellation()
            var end = 0, contentEnd = 0
            source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            let body = NSRange(location: offset, length: contentEnd - offset)
            let hash = source.range(of: "#", options: .literal, range: body)
            let activeEnd = hash.location == NSNotFound ? contentEnd : hash.location
            func emit(_ range: NSRange, kind: HostsDuplicateKey.Kind, value: String, family: Int = 0, comment: Bool) {
                visit(HostsDuplicateKey(kind: kind, value: value, family: family),
                      HostsDuplicateOccurrence(document: document, line: line, column: range.location - offset + 1,
                                               range: range, match: source.substring(with: range), comment: comment))
            }
            var fields: [NSRange] = [], cursor = offset
            while cursor < activeEnd {
                let start = source.rangeOfCharacter(from: CharacterSet.whitespaces.inverted,
                    range: NSRange(location: cursor, length: activeEnd - cursor))
                guard start.location != NSNotFound else { break }
                let space = source.rangeOfCharacter(from: .whitespaces,
                    range: NSRange(location: start.location, length: activeEnd - start.location))
                cursor = space.location == NSNotFound ? activeEnd : space.location
                fields.append(NSRange(location: start.location, length: cursor - start.location))
            }
            if fields.count >= 2, let ip = HostSyntax.address(source.substring(with: fields[0])) {
                if options.addresses { emit(fields[0], kind: .address, value: ip, comment: false) }
                if options.domains {
                    for range in fields.dropFirst() {
                        try Task.checkCancellation()
                        emit(range, kind: .domain, value: HostSyntax.key(source.substring(with: range)),
                             family: ip.contains(":") ? 6 : 4, comment: false)
                    }
                }
            }
            if options.comments, hash.location != NSNotFound {
                let commentRange = NSRange(location: hash.location + 1, length: contentEnd - hash.location - 1)
                let words = Self.commentTokens.matches(in: text, range: commentRange)
                let firstIP = words.first.flatMap { HostSyntax.address(source.substring(with: $0.range)) }
                for word in words {
                    try Task.checkCancellation()
                    let token = source.substring(with: word.range)
                    if let ip = HostSyntax.address(token) {
                        if options.addresses { emit(word.range, kind: .address, value: ip, comment: true) }
                    } else if options.domains, token.contains(".") || firstIP != nil || HostSyntax.protected.contains(HostSyntax.key(token)) {
                        guard HostSyntax.protected.contains(HostSyntax.key(token)) ||
                              (try? Rule(domain: token, ip: "127.0.0.1").checked()) != nil else { continue }
                        emit(word.range, kind: .domain, value: HostSyntax.key(token),
                             family: firstIP.map { $0.contains(":") ? 6 : 4 } ?? 0, comment: true)
                    }
                }
            }
            offset = end
            line += 1
        }
    }
}
