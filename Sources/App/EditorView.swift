import SwiftUI

struct EditorView: View {
    @ObservedObject var model: AppModel
    let item: EditorSheet
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var error = ""
    init(model: AppModel, item: EditorSheet) {
        self.model = model
        self.item = item
        switch item {
        case let .group(group): _name = State(initialValue: group?.name ?? "")
        case .migrate: _name = State(initialValue: "从系统接管")
        }
    }
    private var title: String {
        switch item {
        case let .group(g): return g == nil ? "新建分组" : "重命名分组"
        case .migrate: return "将系统映射转为分组"
        }
    }
    private var action: String {
        switch item {
        case .migrate: return "接管并启用"
        default: return "保存"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            switch item {
            case .group:
                field("分组名称", "例如：开发环境", value: $name)
            case let .migrate(entries, _):
                field("新分组名称", "分组名称", value: $name)
                Text("以下 \(entries.count) 行将迁入新分组并立即启用。别名将一并迁移，新分组沿用 WebDAV 同步设置。")
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(entries) { e in Text("\(e.ip)   \(e.domains.joined(separator: "  "))").monospaced() }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 170)
            }
            if !error.isEmpty { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { submit() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(invalid)
            }
        }.padding(16).frame(minWidth: 320, idealWidth: 370).disabled(model.busy)
    }
    private var invalid: Bool {
        switch item {
        case .group, .migrate: return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    private func field(_ title: String, _ hint: String, value: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.callout)
            TextField(hint, text: value).textFieldStyle(.roundedBorder)
        }
    }
    private func submit() {
        do {
            switch item {
            case let .group(old):
                var group = old ?? Group(name: name)
                group.name = name
                try model.saveGroup(group)
            case let .migrate(entries, version):
                model.migrate(Set(entries.map(\.id)), name: name.trimmingCharacters(in: .whitespaces), version: version)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
