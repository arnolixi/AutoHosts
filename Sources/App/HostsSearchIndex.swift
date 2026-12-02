import Foundation

struct HostsSearchDocument: Equatable, Sendable {
    let groupID: UUID?
    let name: String
    let text: String
}

struct HostsSearchHit: Sendable {
    let document: Int
    let line: Int
    let range: NSRange
    let match: String
    let before: String
    let after: String
}

struct HostsJump {
    let id = UUID()
    let groupID: UUID?
    let range: NSRange
    let match: String
}

struct HostsSearchResults: Sendable {
    let rows: [HostsSearchHit]
    let total: Int

    static func find(_ query: String, in documents: [HostsSearchDocument], limit: Int) throws -> Self {
        guard !query.isEmpty else { return Self(rows: [], total: 0) }
        let limit = max(0, limit)
        var exact: [HostsSearchHit] = [], partial: [HostsSearchHit] = []
        var total = 0
        for (doc, document) in documents.enumerated() {
            let source = document.text as NSString
            var start = 0, line = 1
            while start < source.length {
                try Task.checkCancellation()
                var end = 0, contentEnd = 0
                source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start, length: 0))
                let body = NSRange(location: start, length: contentEnd - start)
                if let (range, complete) = try match(query, source, in: body) {
                    total += 1
                    if exact.count < limit && (complete || partial.count < limit) {
                        let a = max(start, range.location - 38), b = min(contentEnd, NSMaxRange(range) + 54)
                        let excerpt = source.rangeOfComposedCharacterSequences(for: NSRange(location: a, length: b - a))
                        let before = source.substring(with: NSRange(location: excerpt.location, length: range.location - excerpt.location))
                        let after = source.substring(with: NSRange(location: NSMaxRange(range), length: NSMaxRange(excerpt) - NSMaxRange(range)))
                        let hit = HostsSearchHit(document: doc, line: line, range: range, match: source.substring(with: range),
                                                before: (a > start ? "…" : "") + before,
                                                after: after + (b < contentEnd ? "…" : ""))
                        if complete { exact.append(hit) } else { partial.append(hit) }
                    }
                }
                start = end
                line += 1
            }
        }
        return Self(rows: exact + partial.prefix(limit - exact.count), total: total)
    }

    private static func domainCharacter(_ c: unichar) -> Bool {
        (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 46 || c == 45 || c == 95
    }

    // One result per source line. Prefer a whole hostname to a substring of an alias on the same line.
    private static func match(_ query: String, _ source: NSString, in line: NSRange) throws -> (NSRange, Bool)? {
        let end = NSMaxRange(line)
        var offset = line.location, first: NSRange?
        while offset < end {
            try Task.checkCancellation()
            let found = source.range(of: query, options: [.caseInsensitive, .literal],
                                     range: NSRange(location: offset, length: end - offset))
            guard found.location != NSNotFound, found.length > 0 else { break }
            if first == nil { first = found }
            offset = NSMaxRange(found)
            let left = found.location == line.location || !domainCharacter(source.character(at: found.location - 1))
            let right = offset == end || !domainCharacter(source.character(at: offset)) ||
                (source.character(at: offset) == 46 && (offset + 1 == end || !domainCharacter(source.character(at: offset + 1))))
            if left && right { return (found, true) }
        }
        return first.map { ($0, false) }
    }
}
