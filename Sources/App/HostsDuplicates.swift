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
    struct Position: Equatable, Sendable {
        let range: NSRange
        let group: Int
    }
    let documents: [HostsDuplicateDocument]
    let groups: [HostsDuplicateGroup]
    private var positions: [Position] = []
    let locationCount: Int
    var count: Int { groups.count }

    init(documents: [HostsDuplicateDocument] = [], groups: [HostsDuplicateGroup] = []) {
        self.documents = documents
        self.groups = groups
        // Only unqualified comment mentions can appear in both address families.
        var comments = [Int: Set<NSRange>](), count = 0
        for (index, group) in groups.enumerated() {
            for hit in group.locations {
                if !hit.comment || comments[hit.document, default: []].insert(hit.range).inserted { count += 1 }
                if hit.document == 0 { positions.append(Position(range: hit.range, group: index)) }
            }
        }
        locationCount = count
        positions.sort { $0.range.location < $1.range.location }
    }

    // TextKit and hover hit testing use the same index, built by the analysis task.
    func positions(atOrAfter offset: Int) -> ArraySlice<Position> {
        var low = 0, high = positions.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(positions[mid].range) <= offset { low = mid + 1 } else { high = mid }
        }
        return positions[low...]
    }
}

struct HostsDuplicateInput: Equatable, Sendable {
    let documents: [HostsDuplicateDocument]
    var options = HostsDuplicateOptions()

    func find() throws -> HostsDuplicateReport {
        try Task.checkCancellation()
        guard options.domains || options.addresses else { return HostsDuplicateReport(documents: documents) }
        var entries: [HostsDuplicateKey: [HostsDuplicateOccurrence]] = [:]
        var domains = Set<String>(), unqualified = Set<HostsDuplicateKey>()
        for (index, document) in documents.enumerated() {
            if index > 0 && entries.isEmpty { break }
            try scan(document.text, document: index) { key, occurrence in
                if options.comments && key.kind == .domain {
                    if index == 0 { domains.insert(key.value) }
                    else if !domains.contains(key.value) { return }
                    if key.family == 0 { unqualified.insert(key) }
                } else if index != 0 && entries[key] == nil {
                    return
                }
                entries[key, default: []].append(occurrence)
            }
        }
        // Scanning already emits every bucket in document and source order.
        // Only buckets merged with unqualified comments need to be reordered.
        for key in unqualified {
            try Task.checkCancellation()
            var merged = false
            for family in [4, 6] {
                let qualified = HostsDuplicateKey(kind: .domain, value: key.value, family: family)
                if entries[qualified] != nil, let mentions = entries[key] {
                    entries[qualified, default: []] += mentions
                    entries[qualified]?.sort {
                        $0.document == $1.document ? $0.range.location < $1.range.location : $0.document < $1.document
                    }
                    merged = true
                }
            }
            if merged { entries[key] = nil }
        }
        var groups: [HostsDuplicateGroup] = []
        for (key, occurrences) in entries {
            try Task.checkCancellation()
            guard occurrences.count > 1, occurrences.first?.document == 0 else { continue }
            groups.append(HostsDuplicateGroup(key: key, locations: occurrences))
        }
        groups.sort {
            let a = $0.locations[0].range.location, b = $1.locations[0].range.location
            if a != b { return a < b }
            if $0.key.value != $1.key.value { return $0.key.value < $1.key.value }
            return $0.key.family < $1.key.family
        }
        return HostsDuplicateReport(documents: documents, groups: groups)
    }

    private static let commentTokens = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_:.-")
    private static let commentSeparators = commentTokens.inverted
    private static let nonWhitespace = CharacterSet.whitespaces.inverted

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
            func emit(_ range: NSRange, match: String, kind: HostsDuplicateKey.Kind, value: String, family: Int = 0, comment: Bool) {
                visit(HostsDuplicateKey(kind: kind, value: value, family: family),
                      HostsDuplicateOccurrence(document: document, line: line, column: range.location - offset + 1,
                                               range: range, match: match, comment: comment))
            }
            func nextToken(_ cursor: inout Int, until end: Int, matching characters: CharacterSet,
                           separatedBy separators: CharacterSet) -> NSRange? {
                guard cursor < end else { return nil }
                let start = source.rangeOfCharacter(from: characters, range: NSRange(location: cursor, length: end - cursor))
                guard start.location != NSNotFound else { return nil }
                let space = source.rangeOfCharacter(from: separators, range: NSRange(location: start.location, length: end - start.location))
                cursor = space.location == NSNotFound ? end : space.location
                return NSRange(location: start.location, length: cursor - start.location)
            }
            var cursor = offset
            func nextField() -> NSRange? {
                nextToken(&cursor, until: activeEnd, matching: Self.nonWhitespace, separatedBy: .whitespaces)
            }
            if let addressRange = nextField(), let firstHost = nextField() {
                let rawIP = source.substring(with: addressRange)
                if let ip = HostSyntax.address(rawIP) {
                    if options.addresses { emit(addressRange, match: rawIP, kind: .address, value: ip, comment: false) }
                    if options.domains {
                        let family = ip.contains(":") ? 6 : 4
                        var host: NSRange? = firstHost
                        while let range = host {
                            try Task.checkCancellation()
                            let token = source.substring(with: range)
                            emit(range, match: token, kind: .domain, value: HostSyntax.key(token), family: family, comment: false)
                            host = nextField()
                        }
                    }
                }
            }
            if options.comments, hash.location != NSNotFound {
                cursor = hash.location + 1
                var first = true, family = 0
                while let range = nextToken(&cursor, until: contentEnd, matching: Self.commentTokens, separatedBy: Self.commentSeparators) {
                    try Task.checkCancellation()
                    let token = source.substring(with: range)
                    // IPv4 starts with a digit and IPv6 always contains a colon.
                    let mayBeIP = token.utf8.first.map { (48...57).contains($0) } == true || token.utf8.contains(58)
                    let ip = mayBeIP ? HostSyntax.address(token) : nil
                    if first { family = ip.map { $0.contains(":") ? 6 : 4 } ?? 0; first = false }
                    if let ip {
                        if options.addresses { emit(range, match: token, kind: .address, value: ip, comment: true) }
                    } else if options.domains, HostSyntax.validHostname(token) {
                        let key = HostSyntax.key(token)
                        if family != 0 || token.contains(".") || HostSyntax.protected.contains(key) {
                            emit(range, match: token, kind: .domain, value: key, family: family, comment: true)
                        }
                    }
                }
            }
            offset = end
            line += 1
        }
    }
}
