import SwiftUI
import AppKit

// Use the property wrapper even with SDKs that also export a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Notification.Name {
    static let searchAllHosts = Self("AutoHosts.searchAll")
    static let findHosts = Self("AutoHosts.find")
    static let toggleHostsOriginal = Self("AutoHosts.original")
    static let toggleHostsSidebar = Self("AutoHosts.sidebar")
    static let newGroup = Self("AutoHosts.newGroup")
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

enum EditorSheet: Identifiable {
    case group(Group?), migrate([HostSyntax.Entry], String)
    var id: String {
        switch self {
        case .group: return "group"
        case .migrate: return "migrate"
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var searchShortcuts: SearchShortcutPreferences
    let settings: () -> Void
    @AppStorage("workspaceShowsSidebar") private var showsSidebar = true
    @ViewState private var sheet: EditorSheet?
    @ViewState private var discardingSystemDraft = false
    @ViewState private var showsOriginal = false
    @ViewState private var searching = false
    @ViewState private var jump: HostsJump?
    @ViewState private var lineCount = 1
    @ViewState private var systemSelection = NSRange(location: 0, length: 0)

    private var showsSource: Bool { showsOriginal && model.document != nil }
    private var title: String { showsSource ? "hosts 原文" : model.selected?.name ?? "系统 Hosts" }

    var body: some View {
        let hasDraft = model.hasDraft
        HSplitView {
            if showsSidebar {
                sidebar.frame(minWidth: 140, idealWidth: 164, maxWidth: 192)
            }
            detail(hasDraft: hasDraft).frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, minHeight: 300)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { showsSidebar.toggle() } label: { Label("显示或隐藏侧栏", systemImage: "sidebar.left") }
                    .help(showsSidebar ? "隐藏侧栏（⌃⌘S）" : "显示侧栏（⌃⌘S）")
            }
            ToolbarItem(placement: .principal) {
                Menu {
                    Button("系统 Hosts") { select(nil) }
                    if !model.groups.isEmpty { Divider() }
                    ForEach(model.groups) { group in Button(group.name) { select(group.id) } }
                } label: {
                    Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 160)
                }
                .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                .help("切换文档 · " + title).accessibilityLabel("切换文档，当前为" + title)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if showsSource {
                    Button("完成") { showsOriginal = false }.help("返回先前的文档")
                } else {
                    if model.selected == nil, model.document != nil, !model.store.system.enabled {
                        Button("接管系统 Hosts") { setManagement(true) }.disabled(model.busy)
                            .help("在本机编辑系统 hosts，点击应用后写入")
                    }
                    if model.selected == nil, model.store.system.enabled, model.systemDraft != nil {
                        Button("应用系统更改") {
                            Task {
                                do { try await model.applySystemDraft() }
                                catch { model.report(error) }
                            }
                        }.buttonStyle(.borderedProminent).controlSize(.small).disabled(model.busy || model.document == nil)
                    } else if hasDraft {
                        Button(model.selected == nil ? "应用分组更改" : "应用更改") { model.applyDrafts() }
                            .buttonStyle(.borderedProminent).controlSize(.small).disabled(model.busy)
                            .help("应用已启用分组的草稿")
                    }
                    if model.selected == nil, model.systemDraft == nil, systemSelection.length > 0, let doc = model.document {
                        let entries = GroupSource.selectedEntries(in: doc, range: systemSelection)
                        Button("接管所选…") { sheet = .migrate(entries, doc.version) }
                            .disabled(!canMigrate(entries))
                    }
                }
                Button { NotificationCenter.default.post(name: .searchAllHosts, object: nil) } label: {
                    Label("全局搜索", systemImage: "magnifyingglass")
                }.help("全局搜索（\(searchShortcuts.bindings.all.label)）")
                Menu {
                    Button("查找当前文档（\(searchShortcuts.bindings.document.label)）") { NotificationCenter.default.post(name: .findHosts, object: nil) }

                    if let document = model.document, !showsSource {
                        Button("查看 hosts 原文") { showsOriginal = true }
                        if model.selected == nil {
                            Button(model.store.system.enabled ? "暂停接管系统 Hosts" : "接管系统 Hosts") {
                                setManagement(!model.store.system.enabled)
                            }.disabled(model.busy)
                            if model.systemDraft != nil {
                                Button("放弃系统草稿…", role: .destructive) { discardingSystemDraft = true }
                                    .disabled(model.busy)
                            }
                            Divider()
                            Button("全部自定义映射转为分组…") {
                                let entries = document.entries.filter(\.canMigrate)
                                if entries.isEmpty { model.report(HostsError("当前没有可以转入分组的自定义映射。")) }
                                else { sheet = .migrate(entries, document.version) }
                            }.disabled(model.busy || model.systemDraft != nil || document.entries.isEmpty)
                            let entries = GroupSource.selectedEntries(in: document, range: systemSelection)
                            Button("所选条目转为分组…") { sheet = .migrate(entries, document.version) }
                                .disabled(!canMigrate(entries))
                        }
                        Divider()
                    }
                    Button("重新载入") { model.reloadFromWindow() }.disabled(model.busy)
                    Button("恢复上次写入…") { confirmRestore(model) }.disabled(model.busy || model.document == nil)
                    Divider()
                    Button("设置…", action: settings)
                } label: { Label("更多操作", systemImage: "ellipsis.circle") }.help("更多操作")
            }
        }
        .sheet(item: $sheet) { EditorView(model: model, item: $0) }
        .alert("放弃尚未应用的系统草稿？", isPresented: $discardingSystemDraft) {
            Button("取消", role: .cancel) {}
            Button("放弃草稿", role: .destructive) {
                do { try model.discardSystemDraft() } catch { model.report(error) }
            }
        } message: { Text("编辑框将载入磁盘上的系统 hosts。") }
        .onChange(of: model.store.system.enabled) { _, _ in systemSelection = NSRange(location: 0, length: 0) }
        .onChange(of: model.selection) { _, _ in
            showsOriginal = false
            systemSelection = NSRange(location: 0, length: 0)
        }
        .onChange(of: model.document?.original) { _, _ in
            systemSelection = NSRange(location: 0, length: 0)
            if model.document == nil { showsOriginal = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .searchAllHosts)) { _ in
            if sheet == nil { searching = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleHostsOriginal)) { _ in
            if model.document != nil { showsOriginal.toggle() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleHostsSidebar)) { _ in showsSidebar.toggle() }
        .onReceive(NotificationCenter.default.publisher(for: .newGroup)) { _ in sheet = .group(nil) }
    }

    private func setManagement(_ enabled: Bool) {
        do { try model.setSystemManagement(enabled) } catch { model.report(error) }
    }

    private func openHit(_ source: HostsSearchDocument, _ hit: HostsSearchHit) {
        let current: String?
        if let id = source.groupID {
            current = model.groups.first(where: { $0.id == id }).map { model.text(for: $0) }
        } else {
            current = model.document.map { model.store.system.enabled ? (model.systemDraft?.text ?? $0.baseText) : $0.baseText }
        }
        guard let current, current.utf8.elementsEqual(source.text.utf8) else { return }
        select(source.groupID)
        jump = HostsJump(groupID: source.groupID, range: hit.range, match: hit.match)
        searching = false
    }

    private func finishJump(_ id: UUID) {
        if jump?.id == id { jump = nil }
    }

    private func select(_ id: UUID?) {
        jump = nil
        showsOriginal = false
        model.selection = id
    }

    private func canMigrate(_ entries: [HostSyntax.Entry]) -> Bool {
        !model.busy && model.systemDraft == nil && !entries.isEmpty && entries.allSatisfy(\.canMigrate)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            sideRow("系统 Hosts", group: nil)
                .padding(.horizontal, 6).padding(.top, 6)
            HStack {
                Text("分组").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { sheet = .group(nil) } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }.buttonStyle(.borderless).help("新建分组（⌘N）").accessibilityLabel("新建分组")
            }.padding(.leading, 13).padding(.trailing, 7).padding(.top, 7)
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(model.groups) { group in
                        sideRow(group.name, group: group)
                            .contextMenu {
                                Button("重命名…") { sheet = .group(group) }
                                Button("删除分组…", role: .destructive) { confirmDeleteGroup(group) }
                                    .disabled(model.active[group.id] != nil)
                            }
                    }
                    if model.groups.isEmpty {
                        Button("新建分组…") { sheet = .group(nil) }
                            .buttonStyle(.link).frame(maxWidth: .infinity, alignment: .leading).padding(7)
                    }
                }.padding(.horizontal, 6)
            }
            Divider()
            HStack {
                Text("已启用 \(model.active.count) 个分组").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Button(action: settings) {
                    Image(systemName: "gearshape").frame(width: 24, height: 22)
                }.buttonStyle(.borderless).accessibilityLabel("设置").help("设置（⌘,）")
            }.padding(.leading, 12).padding(.trailing, 6).frame(height: 25)
        }.background(SidebarMaterial())
    }

    private func sideRow(_ name: String, group: Group?) -> some View {
        let selected = showsSource ? group == nil : model.selection == group?.id
        return HStack(spacing: 3) {
            Button { select(group?.id) } label: {
                HStack(spacing: 7) {
                    if group == nil {
                        Image(systemName: "doc.plaintext").frame(width: 16)
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                    }
                    Text(name).lineLimit(1).truncationMode(.middle)
                        .fontWeight(selected ? .semibold : .regular)
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, minHeight: 27, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(name)
            if let group {
                Toggle("启用 " + name, isOn: Binding(get: { model.active[group.id] != nil }, set: { _ in model.toggle(group) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(model.busy || model.document == nil)
            }
        }.padding(.horizontal, 7)
            .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private func detail(hasDraft: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if searching {
                HostsSearchPanel(documents: model.searchDocuments, open: openHit, close: { searching = false })
                Divider()
            }
            ZStack(alignment: .topLeading) {
                documentEditor
                    .accessibilityHidden(showsSource)
                    .allowsHitTesting(!showsSource)
                if showsSource, let doc = model.document {
                    HostsTextEditor(text: String(decoding: doc.original, as: UTF8.self), editable: false, focusOnOpen: true,
                                    onLineCount: { lineCount = $0 })
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let group = model.selected, !showsSource, let issue = model.syntaxIssues[group.id], model.pendingText[group.id] == nil {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .font(.callout).padding(.horizontal, 10).padding(.vertical, 4)
            }
            if let message = model.problem {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message).lineLimit(3).help(message)
                    Spacer()
                    Button("重新载入") { model.reloadFromWindow() }.controlSize(.small)
                }.font(.callout).padding(.horizontal, 10).padding(.vertical, 4)
            }
            Divider()
            HStack(spacing: 6) {
                if !showsSource && model.selected == nil && model.store.system.enabled {
                    Label("已接管", systemImage: "pencil")
                    Text("/etc/hosts").lineLimit(1)
                    if model.systemDraft != nil { Text("· 有系统更改待应用") }
                } else if showsSource || model.selected == nil {
                    Label("只读", systemImage: "lock")
                    Text(showsSource ? "/etc/hosts" : "系统原有条目").lineLimit(1)
                        .help("可接管系统 hosts 直接编辑，也可将自定义映射转为分组。")
                } else if let group = model.selected {
                    Text(model.active[group.id] == nil ? "未启用" : "已启用")
                    Text("·")
                    Text(model.pendingText[group.id] == nil ? "草稿已保存" : "草稿待保存")
                }
                Spacer(minLength: 4)
                if model.selected != nil || model.document != nil {
                    Text("共 \(lineCount) 行").monospacedDigit().fixedSize()
                }
                if model.busy { ProgressView().controlSize(.mini) }
                Text(model.busy ? "正在应用…" : (hasDraft ? "有更改待应用" : model.lastAction))
                    .lineLimit(1).truncationMode(.tail)
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).frame(height: 25)
        }.background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var documentEditor: some View {
        if let group = model.selected {
            let text = model.text(for: group)
            HostsTextEditor(text: text, editable: !model.busy, isCurrent: !showsSource,
                            jump: jump?.groupID == group.id ? jump : nil, onJump: finishJump, onLineCount: { lineCount = $0 },
                            onEdit: { model.edit($0, in: group.id) })
                .id(group.id)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("# 输入 IP 和域名，例如 127.0.0.1  dev.test")
                            .font(.system(size: 13, design: .monospaced)).foregroundStyle(.tertiary)
                            .padding(.leading, 37).padding(.vertical, 7)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        } else if let doc = model.document {
            let managed = model.store.system.enabled
            let text = managed ? (model.systemDraft?.text ?? doc.baseText) : doc.baseText
            HostsTextEditor(text: text, editable: managed && !model.busy, isCurrent: !showsSource,
                            focusOnOpen: managed, accessibilityName: "系统 hosts 文本",
                            jump: jump?.groupID == nil ? jump : nil, onJump: finishJump, onLineCount: { lineCount = $0 },
                            onEdit: model.editSystem, onSelection: { systemSelection = $0 })
                .id(managed)
        } else {
            ContentUnavailableView("无法读取 hosts", systemImage: "doc.text")
        }
    }
    private func confirmDeleteGroup(_ group: Group) {
        let alert = NSAlert()
        alert.messageText = "删除「\(group.name)」？"
        alert.informativeText = "该分组和其中的 \(group.rules.count) 条草稿规则将从本地移除。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "删除分组")
        if alert.runModal() == .alertSecondButtonReturn {
            do { try model.delete(group) } catch { model.report(error) }
        }
    }
}

@MainActor func confirmRestore(_ model: AppModel) {
    let alert = NSAlert()
    alert.messageText = "恢复上一次写入前的 hosts？"
    alert.informativeText = "系统映射和启用状态将回到上一次写入前，本地草稿会保留。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "恢复")
    if alert.runModal() == .alertSecondButtonReturn { model.restore() }
}
