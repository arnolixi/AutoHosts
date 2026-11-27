import AppKit
import SwiftUI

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
                    if (complete ? exact.count : partial.count) < limit {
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

extension AppModel {
    var searchDocuments: [HostsSearchDocument] {
        var sources: [HostsSearchDocument] = []
        if let document {
            let text = store.system.enabled ? (systemDraft?.text ?? document.baseText) : document.baseText
            sources.append(HostsSearchDocument(groupID: nil, name: "系统 Hosts", text: text))
        }
        return sources + groups.map { HostsSearchDocument(groupID: $0.id, name: $0.name, text: text(for: $0)) }
    }
}

private struct SearchInput: Equatable, Sendable {
    let query: String
    let documents: [HostsSearchDocument]
    let limit: Int
}

struct HostsSearchPanel: View {
    let documents: [HostsSearchDocument]
    let open: (HostsSearchDocument, HostsSearchHit) -> Void
    let close: () -> Void
    @ViewState private var query = ""
    @ViewState private var selected = 0
    @ViewState private var limit = 100
    @ViewState private var pendingSubmit: String?
    @ViewState private var completed: SearchInput?
    @ViewState private var results = HostsSearchResults(rows: [], total: 0)

    var body: some View {
        let input = SearchInput(query: query.trimmingCharacters(in: .whitespacesAndNewlines), documents: documents, limit: limit)
        let ready = completed == input
        let rows = ready ? results.rows : []
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                DomainSearchField(query: $query, move: { delta in
                    selected = max(0, min(rows.count - 1, selected + delta))
                }, submit: {
                    if rows.indices.contains(selected) { activate(rows[selected], input: input) }
                    else if !ready && !input.query.isEmpty { pendingSubmit = input.query }
                }, close: close)
                if ready && !input.query.isEmpty {
                    Text("\(results.total) 行").font(.caption).foregroundStyle(.secondary)
                }
                Button("关闭", action: close).controlSize(.small)
            }
            if !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(rows.indices, id: \.self) { i in
                                let hit = rows[i]
                                Button { activate(hit, input: input) } label: {
                                    HStack(spacing: 6) {
                                        Text(input.documents[hit.document].name).fontWeight(.medium)
                                            .lineLimit(1).truncationMode(.middle)
                                        Text("第 \(hit.line) 行").foregroundStyle(.secondary).fixedSize()
                                        Text("\(Text(hit.before).foregroundColor(.secondary))\(Text(hit.match).bold())\(Text(hit.after).foregroundColor(.secondary))")
                                            .font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }.font(.callout).padding(.horizontal, 6).frame(height: 25)
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(i)
                                    .background(i == selected ? Color.accentColor.opacity(0.14) : .clear,
                                                in: RoundedRectangle(cornerRadius: 4))
                            }
                            if results.total > rows.count {
                                Button("显示更多结果") { limit += 100 }.buttonStyle(.link)
                            }
                        }
                    }.frame(height: CGFloat(min(rows.count, 5)) * 26)
                    .onChange(of: selected) { _, value in proxy.scrollTo(value) }
                }
            } else if !input.query.isEmpty {
                Text(ready ? "没有找到匹配的配置" : "搜索中…").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 9).padding(.vertical, 5)
        .onChange(of: query) { _, value in
            limit = 100
            selected = 0
            if pendingSubmit != value.trimmingCharacters(in: .whitespacesAndNewlines) { pendingSubmit = nil }
        }
        .task(id: input) {
            guard !input.query.isEmpty else { completed = nil; results = HostsSearchResults(rows: [], total: 0); return }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
                let worker = Task.detached(priority: .userInitiated) {
                    try HostsSearchResults.find(input.query, in: input.documents, limit: input.limit)
                }
                let output = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                results = output
                selected = min(selected, max(0, output.rows.count - 1))
                completed = input
                if pendingSubmit == input.query, let first = output.rows.first {
                    open(input.documents[first.document], first)
                }
                pendingSubmit = nil
            } catch { /* Replaced by a newer search or the panel closed. */ }
        }
    }

    private func activate(_ hit: HostsSearchHit, input: SearchInput) {
        guard completed == input else { return }
        open(input.documents[hit.document], hit)
    }
}

private final class GlobalDomainField: NSSearchField {
    @objc func focusSearch() { selectText(nil) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.focusSearch() } }
    }
}

private struct DomainSearchField: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let submit: () -> Void
    let close: () -> Void

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: DomainSearchField
        init(_ parent: DomainSearchField) { self.parent = parent }
        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSSearchField { parent.query = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.close()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = GlobalDomainField()
        field.placeholderString = "搜索系统 Hosts 和所有分组"
        field.setAccessibilityLabel("全局搜索")
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NotificationCenter.default.addObserver(field, selector: #selector(GlobalDomainField.focusSearch),
                                               name: .searchAllHosts, object: nil)
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
    }
}
