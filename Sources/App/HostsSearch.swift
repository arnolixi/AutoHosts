import AppKit
import SwiftUI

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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                DomainSearchField(query: $query, move: { delta in
                    selected = max(0, min(rows.count - 1, selected + delta))
                }, submit: {
                    if rows.indices.contains(selected) { activate(rows[selected], input: input) }
                    else if !ready && !input.query.isEmpty { pendingSubmit = input.query }
                }, close: close)
                if !input.query.isEmpty {
                    if ready {
                        Text("\(results.total) 处匹配")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .fixedSize()
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    Text("↑↓ 选择 · ↩ 跳转")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                    EmptyView()
                }
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("关闭搜索（Esc）")
                .accessibilityLabel("关闭搜索")
            }
            if !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows.indices, id: \.self) { i in
                                let hit = rows[i]
                                let doc = input.documents[hit.document]
                                SearchHitRow(
                                    documentName: doc.name,
                                    isSystem: doc.groupID == nil,
                                    line: hit.line,
                                    before: hit.before,
                                    match: hit.match,
                                    after: hit.after,
                                    isSelected: i == selected
                                ) {
                                    activate(hit, input: input)
                                }
                                .id(i)
                            }
                            if results.total > rows.count {
                                Button("显示更多结果（剩余 \(results.total - rows.count) 处）") { limit += 100 }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                    .padding(.vertical, 4)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(rows.count, 5)) * 28 + (results.total > rows.count && rows.count <= 5 ? 24 : 0))
                    .onChange(of: selected) { _, value in proxy.scrollTo(value) }
                }
            } else if !input.query.isEmpty && ready {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    Text("没有找到与「\(input.query)」匹配的配置").foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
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

private struct SearchHitRow: View {
    let documentName: String
    let isSystem: Bool
    let line: Int
    let before: String
    let match: String
    let after: String
    let isSelected: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: isSystem ? "doc.badge.gearshape" : "doc.text")
                        .font(.system(size: 10))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    Text(documentName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(isSelected ? 0.08 : 0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .frame(maxWidth: 150, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)

                Text("第 \(line) 行")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Text("\(Text(before).foregroundColor(.secondary))\(Text(match).bold().foregroundColor(Color(nsColor: HostsSyntaxTheme.ipAddress)))\(Text(after).foregroundColor(.secondary))")
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            isSelected ? Color.accentColor.opacity(0.15) : (isHovered ? Color.primary.opacity(0.04) : .clear),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .onHover { isHovered = $0 }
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
