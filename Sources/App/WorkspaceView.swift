import SwiftUI
import AppKit

// Use the property wrapper even with SDKs that also export a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Notification.Name {
    static let saveHostsToSystem = Self("AutoHosts.saveToSystem")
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
    @ViewState private var draggedGroup: UUID?
    @ViewState private var dropTarget: UUID?
    @ViewState private var discardingSystemDraft = false
    @ViewState private var groupToEnable: Group?
    @ViewState private var groupToDelete: Group?
    @ViewState private var confirmingRestore = false
    @ViewState private var showsOriginal = false
    @ViewState private var readOnlyHint: UUID?
    @ViewState private var searching = false
    @ViewState private var jump: HostsJump?
    @ViewState private var lineCount = 1
    @ViewState private var duplicates = HostsDuplicateReport()
    @ViewState private var duplicatesExpanded = true
    @ViewState private var duplicatesPopover = false
    @ViewState private var duplicatePreview: HostsDuplicateDocument?
    @ViewState private var duplicatePreviewPeers: [HostsDuplicateDocument] = []
    @AppStorage(HostsDuplicateOptions.domainsKey) private var duplicateDomains = true
    @AppStorage(HostsDuplicateOptions.addressesKey) private var duplicateAddresses = false
    @AppStorage(HostsDuplicateOptions.commentsKey) private var duplicateComments = false

    private var duplicateOptions: HostsDuplicateOptions {
        HostsDuplicateOptions(domains: duplicateDomains, addresses: duplicateAddresses, comments: duplicateComments)
    }
    @ViewState private var systemSelection = NSRange(location: 0, length: 0)

    private var showsSource: Bool { (showsOriginal || duplicatePreview != nil) && model.document != nil }
    private var title: String { duplicatePreview.map { $0.name + " · 生效版本" } ?? (showsSource ? "hosts 原文" : model.selected?.name ?? "系统 Hosts") }

    var body: some View {
        observedWorkspace
            .onReceive(NotificationCenter.default.publisher(for: .searchAllHosts)) { _ in
                if sheet == nil { searching = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: .saveHostsToSystem)) { _ in
                guard sheet == nil, !model.busy, !showsSource, model.document != nil, model.savePendingText() else { return }
                if let group = model.selected {
                    if model.active[group.id] == nil { groupToEnable = group }
                    else { writeGroup(group.id) }
                } else if model.store.system.enabled {
                    Task {
                        do { try await model.applySystemDraft() }
                        catch { model.report(error) }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleHostsOriginal)) { _ in
                if duplicatePreview != nil { duplicatePreview = nil }
                else if model.document != nil { showsOriginal.toggle() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleHostsSidebar)) { _ in showsSidebar.toggle() }
            .onReceive(NotificationCenter.default.publisher(for: .newGroup)) { _ in sheet = .group(nil) }
    }

    private var observedWorkspace: some View {
        workspaceWithDialogs
            .onChange(of: model.store.system.enabled) { _, _ in
                readOnlyHint = nil
                systemSelection = NSRange(location: 0, length: 0)
            }
            .onChange(of: model.selection) { _, _ in
                readOnlyHint = nil
                duplicates = HostsDuplicateReport()
                showsOriginal = false
                duplicatePreview = nil
                systemSelection = NSRange(location: 0, length: 0)
            }
            .onChange(of: showsOriginal) { _, _ in readOnlyHint = nil; duplicates = HostsDuplicateReport() }
            .onChange(of: duplicatePreview) { _, _ in readOnlyHint = nil; duplicates = HostsDuplicateReport() }
            .onChange(of: model.document?.original) { _, _ in
                systemSelection = NSRange(location: 0, length: 0)
                if model.document == nil { showsOriginal = false }
            }
    }

    private var workspaceWithDialogs: some View {
        workspaceContent
            .sheet(item: $sheet) { EditorView(model: model, item: $0) }
            .alert("删除「\(groupToDelete?.name ?? "")」？", isPresented: Binding<Bool>(
                get: { groupToDelete != nil }, set: { if !$0 { groupToDelete = nil } }
            ), presenting: groupToDelete) { group in
                Button("取消", role: .cancel) {}
                Button("删除分组", role: .destructive) {
                    do { try model.delete(group) } catch { model.report(error) }
                }
            } message: { group in Text("该分组和其中的 \(group.rules.count) 条草稿规则将从本地移除。") }
            .alert("恢复上一次写入前的 hosts？", isPresented: $confirmingRestore) {
                Button("取消", role: .cancel) {}
                Button("恢复", role: .destructive) { model.restore() }
            } message: { Text("系统映射和启用状态将回到上一次写入前，本地草稿会保留。") }
            .confirmationDialog("启用此分组并保存到系统 Hosts？", isPresented: Binding<Bool>(
                get: { groupToEnable != nil }, set: { if !$0 { groupToEnable = nil } }
            ), presenting: groupToEnable) { group in
                Button("启用并保存「\(group.name)」") { writeGroup(group.id, enable: true) }
                Button("取消", role: .cancel) {}
            }
            .alert("放弃尚未应用的系统草稿？", isPresented: $discardingSystemDraft) {
                Button("取消", role: .cancel) {}
                Button("放弃草稿", role: .destructive) {
                    do { try model.discardSystemDraft() } catch { model.report(error) }
                }
            } message: { Text("编辑框将载入磁盘上的系统 hosts。") }
    }

    private var workspaceContent: some View {
        let hasDraft = model.hasDraft
        return HSplitView {
            if showsSidebar {
                sidebar.frame(minWidth: 176, idealWidth: 212, maxWidth: 260)
            }
            detail(hasDraft: hasDraft).frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, minHeight: 300)
        .toolbar { workspaceToolbar(hasDraft: hasDraft) }
    }

    @ToolbarContentBuilder private func workspaceToolbar(hasDraft: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { showsSidebar.toggle() } label: {
                Label("显示或隐藏侧栏", systemImage: "sidebar.left")
            }
            .help(showsSidebar ? "隐藏侧栏（⌃⌘S）" : "显示侧栏（⌃⌘S）")
        }

        principalToolbarItem

        primaryActionToolbarItems(hasDraft: hasDraft)

        if model.document != nil, duplicatePreview == nil {
            ToolbarItem(placement: .primaryAction) {
                Picker("视图模式", selection: $showsOriginal) {
                    Text("编辑").tag(false)
                    Text("原文").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 92)
                .help(showsOriginal ? "返回文档编辑视图（⌥⌘U）" : "对照当前生效的 /etc/hosts 完整原文（⌥⌘U）")
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                if searching { searching = false }
                else { NotificationCenter.default.post(name: .searchAllHosts, object: nil) }
            } label: {
                Label("全局搜索", systemImage: "magnifyingglass")
                    .foregroundStyle(searching ? Color.accentColor : Color.primary)
            }
            .help("全局搜索（\(searchShortcuts.bindings.all.label)）")

            Menu {
                Section("重复项检测范围") {
                    HostsDuplicateSettings()
                }
            } label: {
                Label("查重规则", systemImage: duplicates.count > 0 ? "exclamationmark.triangle.fill" : "doc.on.doc")
                    .foregroundStyle(duplicates.count > 0 ? Color.orange : Color.primary)
            }
            .menuIndicator(.hidden)
            .help(duplicates.count > 0 ? "当前有 \(duplicates.count) 项重复 · 点击调整查重范围" : "重复项检测范围设置")

            documentActionsMenu

            Button(action: settings) {
                Label("设置", systemImage: "gearshape")
            }
            .help("设置（⌘,）")
        }
    }

    private var documentActionsMenu: some View {
        Menu {
            Button("查找当前文档（\(searchShortcuts.bindings.document.label)）") {
                NotificationCenter.default.post(name: .findHosts, object: nil)
            }

            if !showsSource {
                if let group = model.selected {
                    Divider()
                    Button("保存到系统 Hosts（⌘S）") {
                        if model.active[group.id] == nil { groupToEnable = group }
                        else { writeGroup(group.id) }
                    }
                    .disabled(model.busy || model.document == nil)
                    Button("重命名分组…") { sheet = .group(group) }
                        .disabled(model.busy)
                    Button("创建分组副本") {
                        do { try model.duplicateGroup(group) } catch { model.report(error) }
                    }
                    .disabled(model.busy)
                } else if let document = model.document {
                    Divider()
                    Button(model.store.system.enabled ? "暂停接管系统 Hosts" : "接管系统 Hosts") {
                        setManagement(!model.store.system.enabled)
                    }
                    .disabled(model.busy)
                    if model.systemDraft != nil {
                        Button("放弃系统草稿…", role: .destructive) { discardingSystemDraft = true }
                            .disabled(model.busy)
                    }
                    Divider()
                    Button("全部自定义映射转为分组…") {
                        let entries = document.entries.filter(\.canMigrate)
                        if entries.isEmpty { model.report(HostsError("当前没有可以转入分组的自定义映射。")) }
                        else { sheet = .migrate(entries, document.version) }
                    }
                    .disabled(model.busy || model.systemDraft != nil || document.entries.isEmpty)
                    let entries = document.selectedEntries(in: systemSelection)
                    Button("所选条目转为分组…") { sheet = .migrate(entries, document.version) }
                        .disabled(!canMigrate(entries))
                }
            }

            Divider()
            Button("重新载入") { model.reloadFromWindow() }
                .disabled(model.busy)
            Button("恢复上次写入…") { confirmingRestore = true }
                .disabled(model.busy || model.document == nil)
        } label: {
            Label("文档操作", systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help("当前文档操作")
    }

    @ToolbarContentBuilder private func primaryActionToolbarItems(hasDraft: Bool) -> some ToolbarContent {
        if duplicatePreview != nil {
            ToolbarItem(placement: .primaryAction) {
                Button("返回草稿") { duplicatePreview = nil }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("退出生效版本只读预览（⌥⌘U）")
            }
        } else if !showsSource {
            if model.selected == nil, model.document != nil, !model.store.system.enabled {
                ToolbarItem(placement: .primaryAction) {
                    Button { setManagement(true) } label: {
                        Label("接管编辑", systemImage: "pencil")
                    }
                    .disabled(model.busy)
                    .help("在本机直接编辑系统 hosts，点击应用后写入")
                }
            }
            if model.selected == nil, model.store.system.enabled, model.systemDraft != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("应用系统更改") {
                        Task {
                            do { try await model.applySystemDraft() }
                            catch { model.report(error) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.busy || model.document == nil)
                }
            } else if hasDraft {
                ToolbarItem(placement: .primaryAction) {
                    Button(model.selected == nil ? "应用分组更改" : "应用更改") { model.applyDrafts() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(model.busy)
                        .help("将已启用分组的草稿写入系统 hosts")
                }
            }
            if model.selected == nil, model.systemDraft == nil, systemSelection.length > 0, let doc = model.document {
                let entries = doc.selectedEntries(in: systemSelection)
                if canMigrate(entries) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("所选转分组…") { sheet = .migrate(entries, doc.version) }
                    }
                }
            }
        }
    }

    @ToolbarContentBuilder private var principalToolbarItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .principal) {
                headerDocumentBar
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) {
                headerDocumentBar
            }
        }
    }

    private var headerDocumentBar: some View {
        HStack(spacing: 8) {
            DocumentSwitcherPill(
                title: title,
                showsSource: showsSource,
                selectedGroup: model.selected,
                isGroupEnabled: model.selected.map { model.active[$0.id] != nil } ?? false,
                isSystemManaged: model.store.system.enabled,
                groups: model.groups,
                activeIDs: Set(model.active.keys),
                onSelect: select
            )
            if !showsSidebar, !showsSource, let group = model.selected {
                CompactSwitch(
                    label: group.name,
                    isOn: model.active[group.id] != nil,
                    isRowSelected: true,
                    isDisabled: model.busy || model.document == nil
                ) {
                    model.toggle(group)
                }
            }
        }
    }

    private func setManagement(_ enabled: Bool) {
        do { try model.setSystemManagement(enabled) } catch { model.report(error) }
    }

    private func writeGroup(_ id: UUID, enable: Bool = false) {
        Task {
            do { try await model.saveGroupToSystem(id, enableIfNeeded: enable) }
            catch { model.report(error) }
        }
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

    private func openDuplicate(_ source: HostsDuplicateDocument, _ hit: HostsDuplicateOccurrence) {
        duplicatesPopover = false
        searching = false
        let current: String?
        if source.original {
            current = model.document.map { String(decoding: $0.original, as: UTF8.self) }
        } else if let id = source.groupID {
            current = model.groups.first(where: { $0.id == id }).map { model.text(for: $0) }
        } else {
            current = model.document.map { model.store.system.enabled ? (model.systemDraft?.text ?? $0.baseText) : $0.baseText }
        }
        if !source.snapshot {
            guard let current, current.utf8.elementsEqual(source.text.utf8) else { return }
            if source.original { duplicatePreview = nil; showsOriginal = true }
            else { select(source.groupID) }
        } else {
            // Applied revisions can differ from an unsaved draft. Show the exact
            // diagnostic source read-only instead of selecting the wrong line.
            duplicatePreviewPeers = duplicates.documents.filter { $0 != source }
            duplicatePreview = source
            showsOriginal = false
        }
        jump = HostsJump(groupID: source.groupID, range: hit.range, match: hit.match)
    }

    private func finishJump(_ id: UUID) {
        if jump?.id == id { jump = nil }
    }

    private func select(_ id: UUID?) {
        jump = nil
        showsOriginal = false
        duplicatePreview = nil
        model.selection = id
    }

    private func canMigrate(_ entries: [HostSyntax.Entry]) -> Bool {
        !model.busy && model.systemDraft == nil && !entries.isEmpty && entries.allSatisfy(\.canMigrate)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("本机")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary.opacity(0.85))
                .padding(.leading, 16)
                .padding(.top, 12)
                .padding(.bottom, 5)
            SidebarRowView(
                name: "系统 Hosts",
                icon: "server.rack",
                iconColor: (showsSource || model.selection == nil) ? .accentColor : .secondary,
                selected: showsSource ? true : model.selection == nil,
                isDimmed: false,
                hasPendingDraft: model.store.system.enabled && model.systemDraft != nil,
                badgeText: model.store.system.enabled ? "已接管" : nil,
                selectAction: { select(nil) }
            ) { EmptyView() }
            .padding(.horizontal, 8)

            HStack(spacing: 6) {
                Text("配置分组")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.85))
                if !model.groups.isEmpty {
                    Text("\(model.groups.count)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Spacer()
                SidebarIconButton(systemImage: "plus", label: "新建分组", help: "新建分组（⌘N）") {
                    sheet = .group(nil)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.top, 15)
            .padding(.bottom, 5)

            ScrollView {
                LazyVStack(spacing: 2.5) {
                    ForEach(model.groups) { group in
                        let selected = !showsSource && model.selection == group.id
                        let isEnabled = model.active[group.id] != nil
                        let issue = model.syntaxIssues[group.id]
                        SidebarRowView(
                            name: group.name,
                            icon: issue != nil ? "exclamationmark.triangle.fill" : (selected ? "doc.text.fill" : "doc.text"),
                            iconColor: issue != nil ? .orange : (selected ? .accentColor : (isEnabled ? .secondary : .secondary.opacity(0.55))),
                            selected: selected,
                            isDimmed: !isEnabled && !selected,
                            hasPendingDraft: issue == nil && model.hasUnappliedDraft(group),
                            badgeText: nil,
                            helpText: issue.map { "\(group.name)\n\($0.message)" } ?? group.name,
                            renameAction: { if !model.busy { sheet = .group(group) } },
                            selectAction: { select(group.id) }
                        ) {
                            CompactSwitch(
                                label: group.name,
                                isOn: isEnabled,
                                isRowSelected: selected,
                                isDisabled: model.busy || model.document == nil
                            ) {
                                model.toggle(group)
                            }
                        }
                        .onDrag {
                            draggedGroup = group.id
                            let provider = NSItemProvider()
                            provider.registerDataRepresentation(forTypeIdentifier: GroupDrop.type, visibility: .ownProcess) { complete in
                                complete(Data(group.id.uuidString.utf8), nil)
                                return nil
                            }
                            return provider
                        }
                        .overlay(alignment: insertionAlignment(for: group.id)) {
                            if dropTarget == group.id && draggedGroup != group.id {
                                Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                            }
                        }
                        .onDrop(of: [GroupDrop.type], delegate: GroupDrop(model: model, target: group.id,
                                                                          dragged: $draggedGroup, highlighted: $dropTarget))
                        .contextMenu {
                            Button(isEnabled ? "停用分组" : "启用分组") { model.toggle(group) }
                                .disabled(model.busy || model.document == nil)
                            Divider()
                            Button("重命名…") { sheet = .group(group) }
                                .disabled(model.busy)
                            Button("创建副本") {
                                do { try model.duplicateGroup(group) } catch { model.report(error) }
                            }.disabled(model.busy)
                            Divider()
                            Button("停用所有分组", action: model.disableAllGroups)
                                .disabled(model.busy || model.active.isEmpty)
                            Button("删除分组…", role: .destructive) { groupToDelete = group }
                                .disabled(model.busy || model.document == nil || isEnabled)
                        }
                    }
                    if model.groups.isEmpty {
                        Button { sheet = .group(nil) } label: {
                            VStack(spacing: 5) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.secondary)
                                Text("新建首个分组")
                                    .font(.callout.weight(.medium))
                                Text("按环境或办公网络管理映射")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .padding(.horizontal, 8)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(model.active.isEmpty ? Color.secondary.opacity(0.38) : Color.green)
                    .frame(width: 6, height: 6)
                Text(model.groups.isEmpty ? "暂无分组" : "已启用 \(model.active.count) / \(model.groups.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !model.active.isEmpty {
                    SidebarDisableAllButton(isDisabled: model.busy || model.document == nil, action: model.disableAllGroups)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 30)
        }.background(SidebarMaterial())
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
                    let source = duplicatePreview ?? HostsDuplicateDocument(name: "hosts 原文", text: String(decoding: doc.original, as: UTF8.self), original: true)
                    VStack(spacing: 0) {
                        if duplicatePreview != nil {
                            HStack {
                                Text("\(source.name) · 生效版本（只读）").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("打开当前草稿") { select(source.groupID) }.controlSize(.small)
                            }.padding(8)
                            Divider()
                        }
                        HostsTextEditor(text: source.text, editable: false, focusOnOpen: true,
                                        jump: jump, onJump: finishJump, onLineCount: { lineCount = $0 },
                                        onReadOnlyAttempt: showReadOnlyHint,
                                        duplicateDocument: source, duplicatePeers: duplicatePreview != nil ? duplicatePreviewPeers : [],
                                        duplicateOptions: duplicateOptions,
                                        onDuplicates: { duplicates = $0 }, onDuplicateOpen: openDuplicate)
                            .id(source.groupID?.uuidString ?? (source.original ? "original" : "system-preview"))
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if readOnlyHint != nil {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                        Text(duplicatePreview != nil ? "此生效版本仅供对照，点击右上角“返回草稿”继续编辑。"
                             : (showsSource ? "完整 hosts 原文仅供只读对照，切回顶栏“编辑”即可修改。" : "接管后即可编辑系统 Hosts。"))
                        if !showsSource {
                            Button("接管系统 Hosts") { setManagement(true) }.controlSize(.small)
                                .disabled(model.busy)
                                .accessibilityIdentifier("read-only-takeover")
                        }
                    }
                    .font(.callout)
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .task(id: readOnlyHint) {
                guard readOnlyHint != nil else { return }
                do { try await Task.sleep(for: .seconds(2.8)) } catch { return }
                withAnimation(.easeOut(duration: 0.2)) { readOnlyHint = nil }
            }
            if !duplicates.groups.isEmpty {
                Divider()
                HostsDuplicatePanel(report: duplicates, expanded: $duplicatesExpanded, open: openDuplicate)
            }
            if let group = model.selected, !showsSource, let issue = model.syntaxIssues[group.id], model.pendingText[group.id] == nil {
                Divider()
                Button {
                    let text = model.text(for: group) as NSString
                    guard model.pendingText[group.id] == nil, NSMaxRange(issue.range) <= text.length else { return }
                    jump = HostsJump(groupID: group.id, range: issue.range, match: text.substring(with: issue.range))
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(issue.message).lineLimit(2).help(issue.message)
                        Spacer(minLength: 0)
                        Text("定位")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("locate-syntax-error")
                .font(.callout)
                .background(Color.orange.opacity(0.08))
            }
            if let message = model.problem {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).lineLimit(3).help(message)
                    Spacer()
                    Button("重新载入") { model.reloadFromWindow() }.controlSize(.small)
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
            }
            Divider()
            statusBar(hasDraft: hasDraft)
        }.background(Color(nsColor: .windowBackgroundColor))
    }

    private func insertionAlignment(for target: UUID) -> Alignment {
        guard dropTarget == target, let draggedGroup,
              let from = model.groups.firstIndex(where: { $0.id == draggedGroup }),
              let to = model.groups.firstIndex(where: { $0.id == target }) else { return .top }
        return from < to ? .bottom : .top
    }

    private func showReadOnlyHint() {
        withAnimation(.easeIn(duration: 0.15)) { readOnlyHint = UUID() }
    }

    private func statusBar(hasDraft: Bool) -> some View {
        HStack(spacing: 8) {
            if !showsSource && model.selected == nil && model.store.system.enabled {
                StatusPill(label: "已接管", systemImage: "pencil", tint: .accentColor)
                Text("/etc/hosts").font(.caption.monospaced()).lineLimit(1)
                if model.pendingSystemDraft != nil {
                    StatusDotSeparator()
                    Text("草稿待保存").foregroundStyle(.secondary)
                } else if model.systemDraft != nil {
                    StatusDotSeparator()
                    Text("待应用更改").foregroundStyle(.orange)
                }
            } else if showsSource || model.selected == nil {
                StatusPill(label: "只读", systemImage: "lock.fill", tint: .secondary)
                Text(duplicatePreview != nil ? "重复项来源 · 生效版本" : (showsSource ? "/etc/hosts 完整原文" : "系统原有条目"))
                    .lineLimit(1)
                    .help("可接管系统 hosts 直接编辑，也可将自定义映射转为分组。")
            } else if let group = model.selected {
                let isEnabled = model.active[group.id] != nil
                StatusPill(label: isEnabled ? "已启用" : "未启用", dotColor: isEnabled ? .green : .secondary.opacity(0.55),
                           tint: isEnabled ? .green : .secondary)
                if model.pendingText[group.id] != nil {
                    Text("草稿待保存")
                } else if model.hasUnappliedDraft(group) {
                    Text("有更改待应用").foregroundStyle(.orange)
                } else {
                    Text("草稿已保存")
                }
            }

            Spacer(minLength: 6)

            if duplicates.count > 0 {
                Button { duplicatesExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text("\(duplicates.count) 项重复")
                            .fontWeight(.medium)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { duplicatesPopover = true } }
                .popover(isPresented: $duplicatesPopover, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("全部重复位置 · \(duplicates.locationCount) 处").font(.headline)
                            Spacer()
                            Text("\(duplicates.count) 项").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(10)
                        Divider()
                        HostsDuplicateList(report: duplicates, open: openDuplicate)
                    }.frame(width: 450, height: 350)
                }
                .accessibilityIdentifier("duplicate-summary")
            }

            if let group = model.selected, !showsSource {
                if duplicates.count > 0 { StatusDotSeparator() }
                Text("\(group.rules.count) 条映射")
                    .monospacedDigit()
                    .fixedSize()
            }
            if model.selected != nil || model.document != nil {
                if (model.selected != nil && !showsSource) || duplicates.count > 0 { StatusDotSeparator() }
                Text("共 \(lineCount) 行").monospacedDigit().fixedSize()
            }
            if model.busy {
                StatusDotSeparator()
                ProgressView().controlSize(.mini)
                Text("正在应用…").lineLimit(1)
            } else if hasDraft {
                StatusDotSeparator()
                HStack(spacing: 4) {
                    Circle().fill(.orange).frame(width: 5, height: 5)
                    Text("有更改待应用").foregroundStyle(.orange)
                }.fixedSize()
            } else if !model.lastAction.isEmpty {
                StatusDotSeparator()
                Text(model.lastAction)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    @ViewBuilder private var documentEditor: some View {
        if let group = model.selected {
            let text = model.text(for: group)
            HostsTextEditor(text: text, editable: !model.busy, isCurrent: !showsSource,
                            errorLine: model.pendingText[group.id] == nil ? model.syntaxIssues[group.id]?.line : nil,
                            placeholder: "# 输入 IP 和域名，例如 127.0.0.1  dev.test",
                            jump: jump?.groupID == group.id ? jump : nil, onJump: finishJump, onLineCount: { lineCount = $0 },
                            onEdit: { model.edit($0, in: group.id) },
                            duplicateDocument: HostsDuplicateDocument(groupID: group.id, name: group.name, text: text),
                            duplicatePeers: (model.document.map { [HostsDuplicateDocument(name: "系统 Hosts", text: $0.baseText,
                                snapshot: model.systemDraft != nil)] } ?? []) + model.duplicatePeers(excluding: group.id),
                            duplicateOptions: duplicateOptions, onDuplicates: { duplicates = $0 }, onDuplicateOpen: openDuplicate)
                .id(group.id)
        } else if let doc = model.document {
            let managed = model.store.system.enabled
            let text = managed ? (model.systemDraft?.text ?? doc.baseText) : doc.baseText
            HostsTextEditor(text: text, editable: managed && !model.busy, isCurrent: !showsSource,
                            focusOnOpen: managed, accessibilityName: "系统 hosts 文本",
                            jump: jump?.groupID == nil ? jump : nil, onJump: finishJump, onLineCount: { lineCount = $0 },
                            onEdit: model.editSystem, onReadOnlyAttempt: managed ? nil : showReadOnlyHint,
                            onSelection: { systemSelection = $0 },
                            duplicateDocument: HostsDuplicateDocument(name: "系统 Hosts", text: text),
                            duplicatePeers: model.duplicatePeers(excluding: nil), duplicateOptions: duplicateOptions,
                            onDuplicates: { duplicates = $0 }, onDuplicateOpen: openDuplicate)
                .id(managed)
        } else {
            ContentUnavailableView("无法读取 hosts", systemImage: "doc.text", description: Text("请检查 /etc/hosts 权限或点击重新载入。"))
        }
    }
}

private struct GroupDrop: DropDelegate {
    static let type = "local.autohosts.sidebar-group"
    let model: AppModel
    let target: UUID
    @Binding var dragged: UUID?
    @Binding var highlighted: UUID?

    func validateDrop(info: DropInfo) -> Bool { dragged != nil && !model.busy && info.hasItemsConforming(to: [Self.type]) }
    func dropEntered(info: DropInfo) { highlighted = target }
    func dropExited(info: DropInfo) { if highlighted == target { highlighted = nil } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        defer { dragged = nil; highlighted = nil }
        guard let dragged, let index = model.groups.firstIndex(where: { $0.id == target }) else { return false }
        do { try model.moveGroup(dragged, to: index); return true }
        catch { model.report(error); return false }
    }
}

private struct SidebarRowView<Accessory: View>: View {
    let name: String
    let icon: String
    let iconColor: Color
    let selected: Bool
    let isDimmed: Bool
    let hasPendingDraft: Bool
    let badgeText: String?
    var helpText: String? = nil
    var renameAction: (() -> Void)? = nil
    let selectAction: () -> Void
    @ViewBuilder let accessory: () -> Accessory
    @ViewState private var isHovered = false

    var body: some View {
        HStack(spacing: 7) {
            Button(action: selectAction) {
                HStack(spacing: 7) {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .frame(width: 16)
                        .foregroundStyle(iconColor)
                    Text(name)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : (isDimmed ? Color.secondary : Color.primary.opacity(0.88)))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    if hasPendingDraft {
                        Circle()
                            .fill(.orange)
                            .frame(width: 6, height: 6)
                            .help("有尚未应用的更改")
                    }
                    if let badgeText {
                        Text(badgeText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                (selected ? Color.accentColor : Color.primary).opacity(0.11),
                                in: Capsule()
                            )
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture(count: 2).onEnded { renameAction?() })
            .help(helpText ?? name)
            accessory()
        }
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .background(
            selected ? Color.accentColor.opacity(0.20) : (isHovered ? Color.primary.opacity(0.055) : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.32) : Color.clear, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
    }
}

private struct CompactSwitch: View {
    let label: String
    let isOn: Bool
    let isRowSelected: Bool
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 0.5)
                    )
                Circle()
                    .fill(Color.white.opacity(isDisabled ? 0.55 : (isOn ? 0.98 : 0.82)))
                    .shadow(color: .black.opacity(0.22), radius: 1, x: 0, y: 0.5)
                    .frame(width: 11, height: 11)
                    .padding(2)
            }
            .frame(width: 26, height: 15)
            .contentShape(Rectangle().inset(by: -3))
            .animation(.snappy(duration: 0.16), value: isOn)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1)
        .onHover { isHovered = $0 }
        .help((isOn ? "停用 " : "启用 ") + label)
        .accessibilityLabel("启用 " + label)
        .accessibilityValue(isOn ? "已启用" : "未启用")
    }

    private var trackColor: Color {
        if isOn {
            return Color.accentColor.opacity(isRowSelected ? 0.92 : (isHovered ? 0.84 : 0.66))
        }
        return Color.primary.opacity(isHovered ? 0.18 : 0.12)
    }

    private var borderColor: Color {
        isOn ? Color.white.opacity(0.14) : Color.primary.opacity(0.10)
    }
}

private struct StatusDotSeparator: View {
    var body: some View {
        Text("·")
            .foregroundStyle(.quaternary)
            .fixedSize()
    }
}

private struct SidebarIconButton: View {
    let systemImage: String
    let label: String
    let help: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

private struct StatusPill: View {
    let label: String
    var systemImage: String? = nil
    var dotColor: Color? = nil
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .semibold))
            } else if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(label)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(tint.opacity(0.11), in: Capsule())
        .fixedSize()
    }
}

private struct SidebarDisableAllButton: View {
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("全部停用")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(
                    Color.primary.opacity(isHovered ? 0.11 : 0.06),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help("停用当前所有已启用的分组")
        .accessibilityLabel("停用所有分组")
    }
}

private struct DocumentSwitcherPill: View {
    let title: String
    let showsSource: Bool
    let selectedGroup: Group?
    let isGroupEnabled: Bool
    let isSystemManaged: Bool
    let groups: [Group]
    let activeIDs: Set<UUID>
    let onSelect: (UUID?) -> Void
    @ViewState private var isHovered = false
    @ViewState private var anchorView: NSView?

    var body: some View {
        Button(action: openMenu) {
            HStack(spacing: 6) {
                if selectedGroup != nil && !showsSource {
                    Circle()
                        .fill(isGroupEnabled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6.5, height: 6.5)
                } else {
                    Image(systemName: showsSource ? "doc.plaintext" : "server.rack")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if selectedGroup == nil && !showsSource {
                    Text(isSystemManaged ? "已接管" : "只读")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isSystemManaged ? Color.accentColor : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((isSystemManaged ? Color.accentColor : Color.primary).opacity(0.11), in: Capsule())
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: 260)
            .background(
                isHovered ? Color.primary.opacity(0.08) : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .background(PopupMenuAnchor(view: $anchorView))
        .help("切换文档 · " + title)
        .accessibilityLabel("切换文档，当前为" + title)
    }

    private func openMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let handler = SwitcherMenuHandler(onSelect: onSelect)
        objc_setAssociatedObject(menu, &SwitcherMenuHandler.key, handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let sysItem = menu.addItem(withTitle: "系统 Hosts", action: #selector(SwitcherMenuHandler.pick(_:)), keyEquivalent: "")
        sysItem.target = handler
        sysItem.state = (!showsSource && selectedGroup == nil) ? .on : .off
        sysItem.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
        if isSystemManaged { sysItem.badge = NSMenuItemBadge(string: "已接管") }

        if !groups.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "配置分组"))
            for group in groups {
                let item = menu.addItem(withTitle: group.name, action: #selector(SwitcherMenuHandler.pick(_:)), keyEquivalent: "")
                item.target = handler
                item.representedObject = group.id
                item.state = (!showsSource && selectedGroup?.id == group.id) ? .on : .off
                item.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
                if activeIDs.contains(group.id) {
                    item.badge = NSMenuItemBadge(string: "已启用")
                }
            }
        }

        if let anchorView {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 4), in: anchorView)
        } else if let event = NSApp.currentEvent, let view = NSApp.keyWindow?.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }
}

@MainActor private final class SwitcherMenuHandler: NSObject {
    static var key: UInt8 = 0
    let onSelect: (UUID?) -> Void
    init(onSelect: @escaping (UUID?) -> Void) { self.onSelect = onSelect }
    @objc func pick(_ sender: NSMenuItem) {
        onSelect(sender.representedObject as? UUID)
    }
}

private struct PopupMenuAnchor: NSViewRepresentable {
    @Binding var view: NSView?
    final class FlippedAnchor: NSView { override var isFlipped: Bool { true } }
    func makeNSView(context: Context) -> NSView {
        let v = FlippedAnchor()
        DispatchQueue.main.async { view = v }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if view !== nsView { DispatchQueue.main.async { view = nsView } }
    }
}
