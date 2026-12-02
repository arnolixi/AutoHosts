import AppKit
import SwiftUI

struct NetworkSettingsView: View {
    @ObservedObject var controller: NetworkSwitchController
    @ObservedObject var model: AppModel
    @ViewState private var editor: NetworkRule?
    @ViewState private var removing: NetworkRule?
    @ViewState private var error = ""

    var body: some View {
        Form {
            Section {
                Toggle("按网络自动切换 hosts", isOn: Binding(get: { controller.preferences.enabled }, set: { value in
                    change { try controller.enable(value) }
                }))
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(controller.network.ssids.first.map { "Wi-Fi：\($0)" } ?? "Wi-Fi 名称不可用", systemImage: "wifi")
                            .font(.callout)
                        Label("网关：\(controller.network.gateway ?? "未检测到")", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                    Spacer()
                    if controller.authorization != .authorizedAlways {
                        LocationButton(controller: controller)
                    }
                }
            } header: {
                Text("自动切换与当前网络")
            }

            Section {
                if controller.preferences.rules.isEmpty {
                    Text("尚未配置规则。可为办公 Wi-Fi 或有线网关指定要自动启用的分组组合。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                }
                ForEach(controller.preferences.rules) { rule in
                    HStack(spacing: 10) {
                        Image(systemName: iconName(for: rule.condition))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.label)
                                .fontWeight(.medium)
                                .lineLimit(1)
                                .help(rule.label)
                            Text(targetNames(rule))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button("编辑") { editor = rule }
                            .controlSize(.small)
                        Button { removing = rule } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("删除规则")
                        .accessibilityLabel("删除\(rule.label)")
                    }
                    .padding(.vertical, 1)
                }
            } header: {
                HStack {
                    Text("网络规则")
                    Spacer()
                    Button { editor = NetworkRule() } label: {
                        Label("添加规则", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
            } footer: {
                Text("优先级：Wi-Fi 名称 > IPv4 网关 > 其他已连接网络；未匹配时保留当前分组。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(alignment: .center, spacing: 8) {
                    Text(error.isEmpty ? controller.status : error)
                        .font(.callout)
                        .foregroundStyle(controller.failed || !error.isEmpty ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("重新匹配") { Task { await controller.matchNow() } }
                        .controlSize(.small)
                        .disabled(!controller.preferences.enabled || controller.preferences.rules.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { controller.preview(true) }
        .onDisappear { controller.preview(false) }
        .sheet(item: $editor) { NetworkRuleEditor(controller: controller, model: model, rule: $0) }
        .confirmationDialog("删除这条网络规则？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { rule in
            Button("删除规则", role: .destructive) { change { try controller.remove(rule.id) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func iconName(for condition: NetworkCondition) -> String {
        switch condition {
        case .wifi: return "wifi"
        case .other: return "globe"
        default: return "point.3.connected.trianglepath.dotted"
        }
    }

    private func targetNames(_ rule: NetworkRule) -> String {
        if rule.groups.isEmpty { return "停用所有分组" }
        var names = model.groups.filter { rule.groups.contains($0.id) }.map(\.name)
        if names.count < rule.groups.count { names.append("分组已删除，需编辑") }
        return "启用：" + names.joined(separator: "、")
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
    @FocusState private var valueFocused: Bool

    init(controller: NetworkSwitchController, model: AppModel, rule: NetworkRule) {
        self.controller = controller
        self.model = model
        _draft = ViewState(initialValue: rule)
        _disableAll = ViewState(initialValue: rule.groups.isEmpty && controller.preferences.rules.contains(where: { $0.id == rule.id }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("网络切换规则").font(.headline)
                    Text("满足网络条件时，自动切换至指定分组组合").font(.caption).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Picker("识别条件", selection: $draft.condition) {
                    ForEach(NetworkCondition.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .onChange(of: draft.condition) { _, _ in draft.value = ""; error = "" }

                if draft.condition != .other {
                    HStack(spacing: 8) {
                        TextField(draft.condition == .wifi ? "输入完整 Wi-Fi 名称（区分大小写）" : "例如 192.168.20.1", text: $draft.value)
                            .textFieldStyle(.roundedBorder)
                            .focused($valueFocused)
                        Button("使用当前") { if let value = currentValue { draft.value = value } }
                            .disabled(currentValue == nil)
                    }
                    if draft.condition == .wifi && controller.authorization != .authorizedAlways {
                        HStack {
                            Label("识别 Wi-Fi 名称需要定位权限。", systemImage: "location.slash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            LocationButton(controller: controller)
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("匹配时动作").font(.subheadline.weight(.semibold))
                    Spacer()
                    Toggle("停用所有分组", isOn: $disableAll)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                if !disableAll {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.groups) { group in
                                HStack {
                                    Toggle(group.name, isOn: Binding(get: { draft.groups.contains(group.id) }, set: { selected in
                                        if selected { draft.groups.insert(group.id) } else { draft.groups.remove(group.id) }
                                    }))
                                    Spacer()
                                    Text("\(group.rules.count) 条")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            if model.groups.isEmpty {
                                Text("请先在主窗口创建 hosts 分组。")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 8)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: min(140, CGFloat(max(2, model.groups.count)) * 28 + 16))
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                }
                Text("匹配后会一次性启用所选分组组合，未勾选的分组自动停用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存规则") {
                    var result = draft
                    result.groups = disableAll ? [] : selected
                    do { try controller.upsert(result); dismiss() } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled((!disableAll && selected.isEmpty) || (draft.condition != .other && draft.value.isEmpty))
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear {
            if draft.condition != .other { valueFocused = true }
        }
    }
    private var selected: Set<UUID> { draft.groups.intersection(model.groups.map(\.id)) }
    private var currentValue: String? { draft.condition == .wifi ? controller.network.ssids.first : controller.network.gateway }
}
