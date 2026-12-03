import AppKit
import SwiftUI
import ServiceManagement
import Combine

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    lazy var model = AppModel()
    let searchShortcuts: SearchShortcutPreferences
    private var shortcutObserver: AnyCancellable?
    lazy var updates: AppUpdates = {
        let service = AppUpdates()
        service.prepareToInstall = { [weak self] in
            guard let self, !self.model.busy, self.model.savePendingText(), self.syncService?.hasPendingWork != true,
                  self.networkService?.hasPendingWork != true else {
                throw HostsError("请在当前保存、同步或系统写入完成后，再点“检查更新…”继续安装。")
            }
        }
        return service
    }()

    override init() {
        searchShortcuts = SearchShortcutPreferences()
        super.init()
    }

    init(searchShortcuts: SearchShortcutPreferences) {
        self.searchShortcuts = searchShortcuts
        super.init()
    }
    private var networkService: NetworkSwitchController?
    var networkSwitch: NetworkSwitchController {
        if let networkService { return networkService }
        let service = NetworkSwitchController(model: model, monitor: OfficeNetworkMonitor(),
                                             resumeMenu: CommandLine.arguments.contains("--resume-network"))
        networkService = service
        return service
    }
    private var syncService: DAVSyncController?
    private var quitAfterSync = false
    var webDAV: DAVSyncController {
        if let syncService { return syncService }
        let service = DAVSyncController(model: model)
        service.onPreferencesImported = { [weak self] in
            guard let self else { return }
            self.searchShortcuts.reload()
            self.networkService?.reloadRules()
            self.setStatus(self.showStatus)
            if !self.showStatus && self.window == nil && self.settingsWindow == nil { self.showWindow() }
        }
        service.onIdle = { [weak self] in
            guard let self else { return }
            if self.quitAfterSync {
                self.quitAfterSync = false
                NSApp.reply(toApplicationShouldTerminate: true)
            } else { self.releaseEditorCachesIfNeeded() }
        }
        syncService = service
        return service
    }
    var window: NSWindow?
    var settingsWindow: NSWindow?
    var status: NSStatusItem?
    private var statusCountObserver: AnyCancellable?
    private var idleAfterWrite: AnyCancellable?
    private var handingOff = false
    var showStatus: Bool { UserDefaults.standard.object(forKey: "menuBar") as? Bool ?? true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        updates.startIfEnabled()
        setStatus(showStatus)
        if NetworkSwitchController.enabled() { networkSwitch.start() }
        if showStatus && CommandLine.arguments.contains("--menu-bar") {
            NSApp.setActivationPolicy(.accessory)
        } else {
            showWindow()
        }
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--updated", let id = UUID(uuidString: args[2]) {
            let folder = UpdatePackage.stage(id, for: Bundle.main.bundleURL)
            try? Data().write(to: folder.appendingPathComponent("launched"), options: .withoutOverwriting)
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard window != nil else { return }
        model.reload()
        if DAVSyncController.automaticEnabled() { webDAV.schedule() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.busy, model.savePendingText() else { updates.cancelledQuit(); return .terminateCancel }
        syncService?.finishConnectionEditsIfValid()
        networkService?.stop()
        if syncService?.hasPendingWork == true {
            quitAfterSync = true
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { updates.willQuit() }
    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let content = WorkspaceView(model: model, searchShortcuts: searchShortcuts, settings: showSettings)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 610),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "AutoHosts"
            w.titleVisibility = .hidden
            w.toolbarStyle = .unifiedCompact
            w.titlebarSeparatorStyle = .line
            w.minSize = NSSize(width: 560, height: 340)
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: content)
            w.setFrame(NSRect(x: 0, y: 0, width: 980, height: 638), display: false)
            w.center()
            w.setFrameAutosaveName("AutoHostsWorkspace")
            w.delegate = self
            window = w
            if DAVSyncController.automaticEnabled() { webDAV.schedule() }
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender !== window || model.savePendingText()
    }
    func windowDidResignKey(_ notification: Notification) {
        if let editor = notification.object as? NSWindow, editor === window {
            model.savePendingText()
        }
    }
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === window { window = nil }
        if closed === settingsWindow { syncService?.finishConnectionEditsIfValid(); settingsWindow = nil }
        if window == nil && settingsWindow == nil {
            if showStatus {
                NSApp.setActivationPolicy(.accessory)
                DispatchQueue.main.async {
                    closed.contentViewController = nil
                    closed.contentView = nil
                    DispatchQueue.main.async {
                        _ = malloc_zone_pressure_relief(nil, 0)
                        self.releaseEditorCachesIfNeeded()
                    }
                }
            }
            else { NSApp.terminate(nil) }
        }
    }
    // SwiftUI and accessibility can keep process-wide caches after all views are released.
    // Check once on close. Only an over-budget editor hands its menu to a clean instance.
    private func releaseEditorCachesIfNeeded() {
        guard showStatus, window == nil, settingsWindow == nil, !handingOff, !updates.isBusy, syncService?.hasPendingWork != true else { return }
        if let networkService, networkService.hasPendingWork {
            networkService.whenIdle = { [weak self] in self?.releaseEditorCachesIfNeeded() }
            return
        }
        if model.busy {
            idleAfterWrite = model.$busy.dropFirst().first(where: { !$0 }).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.releaseEditorCachesIfNeeded() }
            return
        }
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) }
        }
        guard result == 0, usage.ri_phys_footprint > 48 * 1024 * 1024,
              Bundle.main.bundleURL.pathExtension == "app" else { return }
        handingOff = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = ["--menu-bar", "--resume-network"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { replacement, _ in
            DispatchQueue.main.async {
                self.handingOff = false
                guard let replacement, replacement.processIdentifier != getpid() else { return }
                if self.window == nil && self.settingsWindow == nil && self.showStatus && !self.model.busy {
                    NSApp.terminate(nil)
                } else {
                    replacement.terminate()
                }
            }
        }
    }
    @objc func showSettings() {
        if settingsWindow == nil {
            let content = SettingsView(delegate: self)
            let w = NSWindow(contentViewController: NSHostingController(rootView: content))
            w.title = "AutoHosts 设置"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func setStatus(_ show: Bool) {
        if show && status == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let mark = NSImage(named: "MenuMark") ?? NSImage(systemSymbolName: "doc.plaintext", accessibilityDescription: "AutoHosts")
            mark?.size = NSSize(width: 18, height: 18)
            mark?.isTemplate = true
            item.button?.image = mark
            item.button?.setAccessibilityLabel("AutoHosts")
            statusCountObserver = model.$document.map { $0?.active.count ?? 0 }.removeDuplicates()
                .sink { [weak item] count in item?.button?.toolTip = "AutoHosts · 已启用 \(count) 个分组" }
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            status = item
        } else if !show, let status {
            statusCountObserver = nil
            NSStatusBar.system.removeStatusItem(status)
            self.status = nil
        }
    }
    @objc func newGroup() { showWindow(); NotificationCenter.default.post(name: .newGroup, object: nil) }
    @objc func matchNetwork() { Task { await networkSwitch.matchNow() } }
    @objc func toggleOriginal() {
        showWindow()
        NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    }
    @objc func toggleSidebar() {
        showWindow()
        NotificationCenter.default.post(name: .toggleHostsSidebar, object: nil)
    }
    @objc func searchAll() { showWindow(); NotificationCenter.default.post(name: .searchAllHosts, object: nil) }
    @objc func find() { showWindow(); NotificationCenter.default.post(name: .findHosts, object: nil) }
    @objc func saveDraft() { model.savePendingText() }
    @objc func saveToSystem() {
        guard window?.isKeyWindow == true, window?.attachedSheet == nil else { return }
        NotificationCenter.default.post(name: .saveHostsToSystem, object: nil)
    }
    @objc func toggle(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let group = model.groups.first(where: { $0.id == id }) { model.toggle(group) }
    }
    @objc private func applyDrafts() { model.applyDrafts() }
    @objc private func disableAllGroups() { model.disableAllGroups() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        model.reload()
        menu.removeAllItems()
        menu.autoenablesItems = false
        func action(_ title: String, _ symbol: String, _ selector: Selector, target: AnyObject, key: String = "", enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: key)
            item.target = target
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.image?.size = NSSize(width: 16, height: 16)
            item.image?.isTemplate = true
            item.isEnabled = enabled
        }
        menu.addItem(.sectionHeader(title: "配置分组 · 已启用 \(model.active.count) / \(model.groups.count)"))
        if model.groups.isEmpty {
            menu.addItem(withTitle: "暂无分组", action: nil, keyEquivalent: "").isEnabled = false
        }
        for group in model.groups {
            let item = menu.addItem(withTitle: group.name, action: #selector(toggle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = group.id
            item.state = model.active[group.id] == nil ? .off : .on
            if model.syntaxIssues[group.id] != nil { item.badge = NSMenuItemBadge(string: "格式有误") }
            else if model.hasUnappliedDraft(group) { item.badge = NSMenuItemBadge(string: "待应用") }
            item.isEnabled = !model.busy && model.document != nil
        }
        menu.addItem(.separator())
        if !model.active.isEmpty {
            if model.hasDraft {
                action("应用分组更改", "checkmark.circle", #selector(applyDrafts), target: self, enabled: !model.busy)
            }
            action("停用所有分组", "xmark.circle", #selector(disableAllGroups), target: self, enabled: !model.busy && model.document != nil)
            menu.addItem(.separator())
        }
        if let networkService, networkService.preferences.enabled {
            let info = menu.addItem(withTitle: networkService.status.components(separatedBy: .newlines).first ?? "网络自动切换", action: nil, keyEquivalent: "")
            info.isEnabled = false
            action("重新匹配网络", "arrow.clockwise", #selector(matchNetwork), target: self)
            menu.addItem(.separator())
        }
        action("打开 AutoHosts", "macwindow", #selector(showWindow), target: self)
        action("检查更新…", "arrow.down.circle", #selector(AppUpdates.check), target: updates)
        action("设置…", "gearshape", #selector(showSettings), target: self)
        menu.addItem(.separator())
        action("退出 AutoHosts", "power", #selector(NSApplication.terminate(_:)), target: NSApp, key: "q")
    }
    @objc func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ]
        let credits = NSMutableAttributedString(string: "macOS 原生 hosts 分组与网络自动切换工具\n", attributes: baseAttrs)
        let repository = URL(string: "https://github.com/arnolixi/AutoHosts")!
        var linkAttrs = baseAttrs
        linkAttrs[.link] = repository
        credits.append(NSAttributedString(string: "GitHub · arnolixi/AutoHosts", attributes: linkAttrs))
        credits.append(NSAttributedString(string: "\nMIT License", attributes: baseAttrs))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    func buildMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let parent = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            parent.submenu = menu
            return menu
        }
        let app = submenu("AutoHosts")
        app.addItem(withTitle: "关于 AutoHosts", action: #selector(showAbout), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "检查更新…", action: #selector(AppUpdates.check), keyEquivalent: "").target = updates
        app.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "退出 AutoHosts", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("文件")
        file.addItem(withTitle: "新建分组…", action: #selector(newGroup), keyEquivalent: "n").target = self
        file.addItem(withTitle: "保存到系统 Hosts", action: #selector(saveToSystem), keyEquivalent: "s").target = self
        file.addItem(withTitle: "保存草稿", action: #selector(saveDraft), keyEquivalent: "").target = self
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("编辑")
        for (label, action, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"),
                                      ("拷贝", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: label, action: Selector(action), keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "切换注释", action: #selector(PlainHostsView.toggleComment(_:)), keyEquivalent: "/")
        let documentSearch = edit.addItem(withTitle: "查找当前文档…", action: #selector(find), keyEquivalent: "")
        let globalSearch = edit.addItem(withTitle: "全局搜索…", action: #selector(searchAll), keyEquivalent: "")
        documentSearch.identifier = SearchCommand.document.menuID
        globalSearch.identifier = SearchCommand.all.menuID
        documentSearch.target = self
        globalSearch.target = self
        shortcutObserver = searchShortcuts.$bindings.sink { bindings in
            bindings.document.apply(to: documentSearch)
            bindings.all.apply(to: globalSearch)
        }

        let view = submenu("显示")
        let sidebar = view.addItem(withTitle: "显示或隐藏侧栏", action: #selector(toggleSidebar), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.control, .command]
        sidebar.target = self
        let original = view.addItem(withTitle: "查看或关闭 hosts 原文", action: #selector(toggleOriginal), keyEquivalent: "u")
        original.keyEquivalentModifierMask = [.command, .option]
        original.target = self
        let windows = submenu("窗口")
        windows.addItem(withTitle: "打开主窗口", action: #selector(showWindow), keyEquivalent: "0").target = self
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }
}

private struct SettingsView: View {
    let delegate: AppDelegate
    @AppStorage("menuBar") private var menuBar = true
    @ViewState var serviceStatus = ""
    @ViewState var serviceDot: Color = .secondary
    @ViewState private var tab = SettingsTab.general

    init(delegate: AppDelegate) {
        self.delegate = delegate
    }

    private enum SettingsTab: Hashable {
        case general, network, sync, shortcuts, duplicates, updates
        var height: CGFloat {
            switch self {
            case .general: return 226
            case .network: return 430
            case .sync: return 446
            case .shortcuts: return 244
            case .duplicates: return 280
            case .updates: return 276
            }
        }
    }

    var body: some View {
        TabView(selection: $tab) {
            general.tabItem { Label("通用", systemImage: "gearshape") }.tag(SettingsTab.general)
            NetworkSettingsView(controller: delegate.networkSwitch, model: delegate.model)
                .tabItem { Label("网络", systemImage: "network") }.tag(SettingsTab.network)
            DAVSettingsView(sync: delegate.webDAV)
                .tabItem { Label("同步", systemImage: "arrow.triangle.2.circlepath") }.tag(SettingsTab.sync)
            SearchShortcutSettingsView(preferences: delegate.searchShortcuts)
                .tabItem { Label("快捷键", systemImage: "keyboard") }.tag(SettingsTab.shortcuts)
            HostsDuplicateSettingsPage()
                .tabItem { Label("重复检测", systemImage: "doc.on.doc") }.tag(SettingsTab.duplicates)
            UpdateSettingsView(updates: delegate.updates)
                .tabItem { Label("更新", systemImage: "arrow.down.circle") }.tag(SettingsTab.updates)
        }
        .frame(width: 528, height: tab.height)
        .onChange(of: tab) { oldTab, newTab in
            if oldTab == .sync { delegate.webDAV.finishConnectionEditsIfValid() }
            guard let window = delegate.settingsWindow else { return }
            var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 528, height: newTab.height))
            frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
            window.setFrame(frame, display: true, animate: true)
        }
    }

    private var general: some View {
        Form {
            Section {
                Toggle(isOn: $menuBar) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("菜单栏入口")
                        Text("开启后，关闭主窗口仍会驻留菜单栏运行，方便随时切换分组。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: menuBar) { _, show in
                    delegate.setStatus(show)
                }
            }
            Section {
                LabeledContent {
                    Button("系统设置…") { SMAppService.openSystemSettingsLoginItems() }
                        .controlSize(.small)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("系统写入服务")
                        HStack(spacing: 5) {
                            Circle().fill(serviceDot).frame(width: 6, height: 6)
                            Text(serviceStatus)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear { updateStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in updateStatus() }
    }

    private func updateStatus() {
        switch SMAppService.daemon(plistName: Service.plist).status {
        case .enabled:
            serviceStatus = "已批准 · 按需启动"
            serviceDot = .green
        case .requiresApproval:
            serviceStatus = "等待系统批准"
            serviceDot = .orange
        case .notRegistered:
            serviceStatus = "首次应用规则时启用"
            serviceDot = .secondary.opacity(0.6)
        default:
            serviceStatus = "尚未就绪"
            serviceDot = .secondary.opacity(0.6)
        }
    }
}
