import AppKit
import SwiftUI

struct NetworkSettingsView: View {
    @ObservedObject var controller: NetworkSwitchController
    @ObservedObject var model: AppModel
    @ViewState private var editor: NetworkRule?
    @ViewState private var removing: NetworkRule?
    @ViewState private var error = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("按网络自动切换 hosts").font(.headline)
                    Spacer()
                    Toggle("按网络自动切换 hosts", isOn: Binding(get: { controller.preferences.enabled }, set: { value in
                        change { try controller.enable(value) }
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(controller.network.ssids.first.map { "Wi-Fi · \($0)" } ?? "Wi-Fi 名称不可用")
                        Text("网关 · \(controller.network.gateway ?? "未检测到")").monospacedDigit().foregroundStyle(.secondary)
                    }.font(.callout).textSelection(.enabled)
                    Spacer()
                    if controller.authorization != .authorizedAlways { LocationButton(controller: controller) }
                }
                Divider()
                HStack {
                    Text("网络规则").fontWeight(.semibold)
                    Spacer()
                    Button { editor = NetworkRule() } label: { Label("添加规则", systemImage: "plus") }
                }
                if controller.preferences.rules.isEmpty {
                    Text("为办公 Wi-Fi 或有线网络的网关选择要启用的分组。").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(controller.preferences.rules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.label).lineLimit(1).help(rule.label)
                            Text(targetNames(rule)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Button("编辑") { editor = rule }.controlSize(.small)
                        Button { removing = rule } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).accessibilityLabel("删除\(rule.label)")
                    }
                }
                Divider()
                Text("Wi-Fi 名称优先，其次是网关。未匹配时保留当前分组，也可添加“其他已连接网络”规则。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top) {
                    Text(error.isEmpty ? controller.status : error).font(.callout)
                        .foregroundStyle(controller.failed || !error.isEmpty ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("重新匹配") { Task { await controller.matchNow() } }
                        .disabled(!controller.preferences.enabled || controller.preferences.rules.isEmpty)
                }
            }.padding(14)
        }
        .onAppear { controller.preview(true) }
        .onDisappear { controller.preview(false) }
        .sheet(item: $editor) { NetworkRuleEditor(controller: controller, model: model, rule: $0) }
        .confirmationDialog("删除这条网络规则？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { rule in
            Button("删除规则", role: .destructive) { change { try controller.remove(rule.id) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func targetNames(_ rule: NetworkRule) -> String {
        if rule.groups.isEmpty { return "停用所有分组" }
        var names = model.groups.filter { rule.groups.contains($0.id) }.map(\.name)
        if names.count < rule.groups.count { names.append("分组已删除，需编辑") }
        return names.joined(separator: "、")
    }
    private func change(_ action: () throws -> Void) {
        do { try action(); error = "" } catch { self.error = error.localizedDescription }
    }
}

private struct LocationButton: View {
    @ObservedObject var controller: NetworkSwitchController
    var body: some View {
        if controller.authorization == .notDetermined {
            Button("允许读取 Wi-Fi 名称") { controller.requestWiFiAccess() }.controlSize(.small)
        } else if controller.authorization != .authorizedAlways {
            Button("定位权限设置…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                    NSWorkspace.shared.open(url)
                }
            }.controlSize(.small)
        }
    }
}

private struct NetworkRuleEditor: View {
    @ObservedObject var controller: NetworkSwitchController
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draft: NetworkRule
    @ViewState private var disableAll: Bool
    @ViewState private var error = ""

    init(controller: NetworkSwitchController, model: AppModel, rule: NetworkRule) {
        self.controller = controller
        self.model = model
        _draft = ViewState(initialValue: rule)
        _disableAll = ViewState(initialValue: rule.groups.isEmpty && controller.preferences.rules.contains(where: { $0.id == rule.id }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("网络切换规则").font(.headline)
            Picker("识别条件", selection: $draft.condition) {
                ForEach(NetworkCondition.allCases) { kind in Text(kind.title).tag(kind) }
            }.onChange(of: draft.condition) { _, _ in draft.value = ""; error = "" }
            if draft.condition != .other {
                HStack {
                    TextField(draft.condition == .wifi ? "输入完整 Wi-Fi 名称" : "例如 192.168.20.1", text: $draft.value)
                        .textFieldStyle(.roundedBorder)
                    Button("使用当前") { if let value = currentValue { draft.value = value } }.disabled(currentValue == nil)
                }
                if draft.condition == .wifi && controller.authorization != .authorizedAlways {
                    HStack { Text("识别 Wi-Fi 名称需要定位权限。").font(.caption); LocationButton(controller: controller) }
                }
            }
            Divider()
            Text("匹配时启用的分组").fontWeight(.semibold)
            Toggle("停用所有分组", isOn: $disableAll)
            if !disableAll {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(model.groups) { group in
                            Toggle(group.name, isOn: Binding(get: { draft.groups.contains(group.id) }, set: { selected in
                                if selected { draft.groups.insert(group.id) } else { draft.groups.remove(group.id) }
                            }))
                        }
                        if model.groups.isEmpty { Text("请先在主窗口创建 hosts 分组。").foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(106, CGFloat(max(1, model.groups.count)) * 25))
            }
            Text("匹配后会一次切换到所选组合，未选中的分组会停用。").font(.caption).foregroundStyle(.secondary)
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存规则") {
                    var result = draft
                    result.groups = disableAll ? [] : selected
                    do { try controller.upsert(result); dismiss() } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled((!disableAll && selected.isEmpty) || (draft.condition != .other && draft.value.isEmpty))
            }
        }.padding(15).frame(minWidth: 350, idealWidth: 405)
    }
    private var selected: Set<UUID> { draft.groups.intersection(model.groups.map(\.id)) }
    private var currentValue: String? { draft.condition == .wifi ? controller.network.ssids.first : controller.network.gateway }
}
