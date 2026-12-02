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
    @ViewState private var discardingSystemDraft = false
    @ViewState private var groupToEnable: Group?
    @ViewState private var showsOriginal = false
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
    private var titleSymbol: String {
        if showsSource { return "doc.plaintext" }
        return model.selected == nil ? "doc.badge.gearshape" : "doc.text"
    }

    var body: some View {
        let hasDraft = model.hasDraft
        HSplitView {
            if showsSidebar {
                sidebar.frame(minWidth: 168, idealWidth: 204, maxWidth: 252)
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
                    Button { select(nil) } label: {
                        Label(model.selection == nil && !showsSource ? "✓ 系统 Hosts" : "系统 Hosts", systemImage: "doc.badge.gearshape")
                    }
                    if !model.groups.isEmpty { Divider() }
                    ForEach(model.groups) { group in
                        Button { select(group.id) } label: {
                            let current = !showsSource && model.selection == group.id
                            let enabled = model.active[group.id] != nil
                            Label((current ? "✓ " : "") + group.name + (enabled ? "（已启用）" : ""),
                                  systemImage: enabled ? "doc.text.fill" : "doc.text")
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: titleSymbol)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(title)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: 210)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .help("切换文档 · " + title).accessibilityLabel("切换文档，当前为" + title)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if showsSource {
                    Button("完成") { showsOriginal = false; duplicatePreview = nil }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("返回先前的文档（⌥⌘U）")
                } else {
                    if model.selected == nil, model.document != nil, !model.store.system.enabled {
                        Button { setManagement(true) } label: {
                            Label("接管系统 Hosts", systemImage: "pencil")
                        }
                        .disabled(model.busy)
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
                        Button("查看 hosts 原文（⌥⌘U）") { showsOriginal = true }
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
        .confirmationDialog("启用此分组并保存到系统 Hosts？", isPresented: Binding(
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
        .onChange(of: model.store.system.enabled) { _, _ in systemSelection = NSRange(location: 0, length: 0) }
        .onChange(of: model.selection) { _, _ in
            duplicates = HostsDuplicateReport()
            showsOriginal = false
            duplicatePreview = nil
            systemSelection = NSRange(location: 0, length: 0)
        }
        .onChange(of: showsOriginal) { _, _ in duplicates = HostsDuplicateReport() }
        .onChange(of: duplicatePreview) { _, _ in duplicates = HostsDuplicateReport() }
        .onChange(of: model.document?.original) { _, _ in
            systemSelection = NSRange(location: 0, length: 0)
            if model.document == nil { showsOriginal = false }
        }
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
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .padding(.top, 10)
                .padding(.bottom, 4)
            SidebarRowView(
                name: "系统 Hosts",
                icon: "doc.badge.gearshape",
                iconColor: (showsSource || model.selection == nil) ? .accentColor : .secondary,
                selected: showsSource ? true : model.selection == nil,
                hasWarning: false,
                hasPendingDraft: model.store.system.enabled && (model.pendingSystemDraft != nil || model.systemDraft != nil),
                badgeText: model.store.system.enabled ? "已接管" : nil,
                selectAction: { select(nil) }
            ) { EmptyView() }
            .padding(.horizontal, 8)

            HStack(spacing: 5) {
                Text("配置分组")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !model.groups.isEmpty {
                    Text("\(model.groups.count)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
                Spacer()
                SidebarIconButton(systemImage: "plus", label: "新建分组", help: "新建分组（⌘N）") {
                    sheet = .group(nil)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.top, 12)
            .padding(.bottom, 4)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.groups) { group in
                        let selected = !showsSource && model.selection == group.id
                        let isEnabled = model.active[group.id] != nil
                        let issue = model.syntaxIssues[group.id]
                        SidebarRowView(
                            name: group.name,
                            icon: issue != nil ? "exclamationmark.triangle.fill" : (isEnabled ? "doc.text.fill" : "doc.text"),
                            iconColor: issue != nil ? .orange : (selected || isEnabled ? .accentColor : .secondary),
                            selected: selected,
                            hasWarning: issue != nil,
                            hasPendingDraft: issue == nil && model.hasUnappliedDraft(group),
                            badgeText: nil,
                            helpText: issue.map { "\(group.name)\n\($0)" } ?? group.name,
                            selectAction: { select(group.id) }
                        ) {
                            Toggle("启用 " + group.name, isOn: Binding(get: { isEnabled }, set: { _ in model.toggle(group) }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .disabled(model.busy || model.document == nil)
                        }
                        .contextMenu {
                            Button(isEnabled ? "停用分组" : "启用分组") { model.toggle(group) }
                                .disabled(model.busy || model.document == nil)
                            Divider()
                            Button("重命名…") { sheet = .group(group) }
                            Button("删除分组…", role: .destructive) { confirmDeleteGroup(group) }
                                .disabled(isEnabled)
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
                Text("已启用 \(model.active.count) 个分组")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                SidebarIconButton(systemImage: "gearshape", label: "设置", help: "设置（⌘,）", action: settings)
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(height: 28)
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
                                        duplicateDocument: source, duplicatePeers: duplicatePreview != nil ? duplicatePreviewPeers : [],
                                        duplicateOptions: duplicateOptions,
                                        onDuplicates: { duplicates = $0 }, onDuplicateOpen: openDuplicate)
                            .id(source.groupID?.uuidString ?? (source.original ? "original" : "system-preview"))
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !duplicates.groups.isEmpty {
                Divider()
                HostsDuplicatePanel(report: duplicates, expanded: $duplicatesExpanded, open: openDuplicate)
            }
            if let group = model.selected, !showsSource, let issue = model.syntaxIssues[group.id], model.pendingText[group.id] == nil {
                Divider()
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(issue).lineLimit(2).help(issue)
                    Spacer(minLength: 0)
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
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

    private func statusBar(hasDraft: Bool) -> some View {
        HStack(spacing: 8) {
            if !showsSource && model.selected == nil && model.store.system.enabled {
                StatusPill(label: "已接管", systemImage: "pencil", tint: .accentColor)
                Text("/etc/hosts").font(.caption.monospaced()).lineLimit(1)
                if model.pendingSystemDraft != nil {
                    Text("· 草稿待保存").foregroundStyle(.secondary)
                } else if model.systemDraft != nil {
                    Text("· 待应用更改").foregroundStyle(.orange)
                }
            } else if showsSource || model.selected == nil {
                StatusPill(label: "只读", systemImage: "lock.fill", tint: .secondary)
                Text(duplicatePreview != nil ? "重复项来源 · 生效版本" : (showsSource ? "/etc/hosts 完整原文" : "系统原有条目"))
                    .lineLimit(1)
                    .help("可接管系统 hosts 直接编辑，也可将自定义映射转为分组。")
            } else if let group = model.selected {
                let isEnabled = model.active[group.id] != nil
                StatusPill(label: isEnabled ? "已启用" : "未启用", dotColor: isEnabled ? .green : .secondary.opacity(0.55),
                           tint: isEnabled ? .primary : .secondary)
                if model.pendingText[group.id] != nil {
                    Text("草稿待保存")
                } else if model.hasUnappliedDraft(group) {
                    Text("有更改待应用").foregroundStyle(.orange)
                } else {
                    Text("草稿已保存")
                }
            }
            Spacer(minLength: 4)
            if duplicates.count > 0 {
                Button { duplicatesExpanded.toggle() } label: {
                    Label("\(duplicates.count) 项重复", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize()
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { duplicatesPopover = true } }
                .popover(isPresented: $duplicatesPopover, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("全部重复位置 · \(duplicates.locationCount) 处").font(.headline).padding(10)
                        Divider()
                        HostsDuplicateList(report: duplicates, open: openDuplicate)
                    }.frame(width: 450, height: 350)
                }
                .accessibilityIdentifier("duplicate-summary")
            }
            Menu { HostsDuplicateSettings() } label: { Image(systemName: "slider.horizontal.3") }
                .menuStyle(.borderlessButton).fixedSize().help("重复检测设置")
            if let group = model.selected, !showsSource {
                Text("\(group.rules.count) 条映射")
                    .monospacedDigit()
                    .fixedSize()
                Text("·").foregroundStyle(.quaternary)
            }
            if model.selected != nil || model.document != nil {
                Text("共 \(lineCount) 行").monospacedDigit().fixedSize()
            }
            if model.busy {
                ProgressView().controlSize(.mini)
                Text("正在应用…").lineLimit(1)
            } else if hasDraft {
                HStack(spacing: 4) {
                    Circle().fill(.orange).frame(width: 5, height: 5)
                    Text("有更改待应用").foregroundStyle(.orange)
                }.fixedSize()
            } else if !model.lastAction.isEmpty {
                Text("· " + model.lastAction)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    @ViewBuilder private var documentEditor: some View {
        if let group = model.selected {
            let text = model.text(for: group)
            HostsTextEditor(text: text, editable: !model.busy, isCurrent: !showsSource,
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
                            onEdit: model.editSystem, onSelection: { systemSelection = $0 },
                            duplicateDocument: HostsDuplicateDocument(name: "系统 Hosts", text: text),
                            duplicatePeers: model.duplicatePeers(excluding: nil), duplicateOptions: duplicateOptions,
                            onDuplicates: { duplicates = $0 }, onDuplicateOpen: openDuplicate)
                .id(managed)
        } else {
            ContentUnavailableView("无法读取 hosts", systemImage: "doc.text", description: Text("请检查 /etc/hosts 权限或点击重新载入。"))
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

private struct SidebarRowView<Accessory: View>: View {
    let name: String
    let icon: String
    let iconColor: Color
    let selected: Bool
    let hasWarning: Bool
    let hasPendingDraft: Bool
    let badgeText: String?
    var helpText: String? = nil
    let selectAction: () -> Void
    @ViewBuilder let accessory: () -> Accessory
    @ViewState private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: selectAction) {
                HStack(spacing: 7) {
                    Image(systemName: icon)
                        .font(.system(size: 13))
                        .frame(width: 16)
                        .foregroundStyle(iconColor)
                    Text(name)
                        .font(.callout)
                        .fontWeight(selected ? .medium : .regular)
                        .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.9))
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
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                (selected ? Color.accentColor : Color.primary).opacity(0.1),
                                in: Capsule()
                            )
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText ?? name)
            accessory()
        }
        .padding(.horizontal, 8)
        .background(
            selected ? Color.accentColor.opacity(0.16) : (isHovered ? Color.primary.opacity(0.05) : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHovered = $0 }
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
