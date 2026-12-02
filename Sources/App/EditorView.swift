import SwiftUI

struct EditorView: View {
    @ObservedObject var model: AppModel
    let item: EditorSheet
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var error = ""
    @FocusState private var nameFocused: Bool

    init(model: AppModel, item: EditorSheet) {
        self.model = model
        self.item = item
        switch item {
        case let .group(group): _name = State(initialValue: group?.name ?? "")
        case .migrate: _name = State(initialValue: "从系统接管")
        }
    }

    private var symbolName: String {
        switch item {
        case let .group(g): return g == nil ? "folder.badge.plus" : "pencil.line"
        case .migrate: return "arrow.right.doc.on.clipboard"
        }
    }

    private var title: String {
        switch item {
        case let .group(g): return g == nil ? "新建分组" : "重命名分组"
        case .migrate: return "将系统映射转为分组"
        }
    }

    private var subtitle: String {
        switch item {
        case let .group(g): return g == nil ? "创建独立分组，可随时在侧栏或菜单栏启用" : "修改分组名称，规则与启用状态保持不变"
        case let .migrate(entries, _): return "将以下 \(entries.count) 行移入新分组并立即启用，支持网络切换与同步"
        }
    }

    private var action: String {
        switch item {
        case .migrate: return "接管并启用"
        default: return "保存"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }

            switch item {
            case .group:
                field("分组名称", "例如：开发环境、办公室 A", value: $name)
            case let .migrate(entries, _):
                field("新分组名", "输入新分组名称", value: $name)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(entries) { e in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(e.ip)
                                    .foregroundStyle(Color(nsColor: HostsSyntaxTheme.ipAddress))
                                    .frame(minWidth: 108, alignment: .leading)
                                Text(e.domains.joined(separator: "  "))
                                    .foregroundStyle(.primary)
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )
            }

            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action) { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(invalid)
            }
        }
        .padding(18)
        .frame(width: isMigrate ? 420 : 370)
        .disabled(model.busy)
        .onAppear { nameFocused = true }
    }

    private var isMigrate: Bool {
        if case .migrate = item { return true }
        return false
    }

    private var invalid: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func field(_ title: String, _ hint: String, value: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            TextField(hint, text: value)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit { if !invalid { submit() } }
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
