import AppKit
import SwiftUI

@MainActor func checkSearchShortcuts() throws {
    let suite = "local.autohosts.key-test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SearchShortcutPreferences(defaults: defaults)
    let app = AppDelegate(searchShortcuts: preferences)
    let previousMenu = NSApp.mainMenu
    let previousWindowsMenu = NSApp.windowsMenu
    defer { NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu }
    app.buildMenu()
    guard let about = NSApp.mainMenu?.items.first?.submenu?.items.first,
          about.title == "关于 AutoHosts", about.action == #selector(AppDelegate.showAbout) else {
        throw HostsError("应用菜单缺少原生关于面板入口")
    }

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let hosts = folder.appendingPathComponent("hosts")
    try Data("127.0.0.1 localhost\n".utf8).write(to: hosts)
    let transaction = FileTransaction(hosts: hosts, backups: folder.appendingPathComponent("backups"))
    app.model = AppModel(storageURL: folder.appendingPathComponent("groups.json"), hosts: hosts,
                         writeHosts: { try transaction.apply($0) })
    app.showWindow()
    let window = app.window!
    defer { window.delegate = nil; window.contentViewController = nil; window.close() }
    settle()
    try focusTestWindow(window)

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func event(_ code: UInt16, _ chars: String, _ modifiers: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }
    func dispatch(_ code: UInt16, _ mods: NSEvent.ModifierFlags) -> Bool {
        // Let AppKit translate modifiers from a key code just as it does for a physical keyboard.
        let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        key.flags = CGEventFlags(rawValue: UInt64(mods.rawValue))
        return NSApp.mainMenu!.performKeyEquivalent(with: NSEvent(cgEvent: key)!)
    }
    try app.model.setSystemManagement(true)
    let edited = "127.0.0.1 localhost\n192.0.2.41 shortcut.test\n"
    app.model.editSystem(edited)
    guard dispatch(1, .command) else { throw HostsError("⌘S 没有触发系统保存") }
    settle()
    guard try Data(contentsOf: hosts) == Data(edited.utf8), app.model.systemDraft == nil else {
        throw HostsError("⌘S 未写入测试系统 hosts")
    }
    print("✓ 通过文件菜单快捷键 ⌘S 保存系统 hosts")
    try focusTestWindow(window)
    guard let text = descendants(window.contentView!).compactMap({ $0 as? PlainHostsView }).first(where: { $0.isEditable && $0.acceptsFind }),
          window.makeFirstResponder(text) else { throw HostsError("未找到可接收快捷键的编辑器") }
    text.setSelectedRange(NSRange(location: 0, length: edited.utf16.count))
    settle(0.1)
    guard dispatch(44, .command) else {
        let target = NSApp.target(forAction: #selector(PlainHostsView.toggleComment(_:))) as? PlainHostsView
        throw HostsError("⌘/ 未送达编辑器：前台窗口=\(window.isKeyWindow)，正文有焦点=\(window.firstResponder === text)，菜单目标为正文=\(target === text)")
    }
    settle()
    guard text.string == "# 127.0.0.1 localhost\n# 192.0.2.41 shortcut.test\n", dispatch(6, .command) else {
        throw HostsError("⌘/ 或 ⌘Z 多行操作未生效")
    }
    settle()
    guard text.string == edited else { throw HostsError("⌘Z 未一次撤销所有注释") }
    print("✓ 通过编辑菜单快捷键 ⌘/ 切换多行注释、⌘Z 一次撤销")
    guard dispatch(3, [.command,.shift]) else { throw HostsError("默认 ⇧⌘F 没有触发菜单") }
    settle()
    guard descendants(window.contentView!).contains(where: { $0 is NSSearchField }) else { throw HostsError("默认快捷键未打开全局搜索") }

    let panel = NSWindow(contentViewController: NSHostingController(rootView: SearchShortcutSettingsView(preferences: preferences)
        .frame(width: 440, height: 155)))
    panel.isReleasedWhenClosed = false
    panel.makeKeyAndOrderFront(nil)
    defer { panel.contentViewController = nil; panel.close() }
    settle()
    try focusTestWindow(panel)
    guard let recorder = descendants(panel.contentView!).compactMap({ $0 as? ShortcutRecordButton })
        .first(where: { $0.accessibilityLabel() == "全局搜索快捷键" }) else { throw HostsError("缺少全局搜索录制控件") }

    func press(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags) {
        NSApp.postEvent(event(code, chars, mods, in: panel), atStart: true)
        settle(0.1)
    }
    recorder.performClick(nil)
    press(8, "c", .command)
    guard preferences.bindings == SearchBindings(), panel.firstResponder === recorder else { throw HostsError("编辑命令冲突未保留旧快捷键") }
    press(53, "\u{1B}", [])
    guard recorder.title == SearchBindings().all.label else { throw HostsError("Esc 未取消录制") }
    try focusTestWindow(panel)
    recorder.performClick(nil)
    press(37, "L", [.shift,.command])
    let custom = SearchShortcut("l", [.command,.shift])
    guard waitForUI({ preferences.bindings.all == custom && recorder.title == custom.label }),
          SearchShortcutPreferences(defaults: defaults).bindings.all == custom else {
        throw HostsError("录制或持久化 ⇧⌘L 失败：当前绑定=\(preferences.bindings.all.label)，按钮=\(recorder.title)，前台窗口=\(panel.isKeyWindow)")
    }
    panel.orderOut(nil)
    window.makeKeyAndOrderFront(nil)
    settle()
    guard !dispatch(3, [.command,.shift]), dispatch(37, [.command,.shift]) else { throw HostsError("新旧菜单快捷键切换失败") }
    settle()
    let swapped = try preferences.assign(SearchShortcut("f", .command), to: .all, in: NSApp.mainMenu)
    guard swapped, preferences.bindings.document == custom, dispatch(3, .command) else { throw HostsError("交换 ⌘F 失败") }
    guard dispatch(37, [.shift,.command]) else { throw HostsError("交换后查找当前文档快捷键失效") }
    settle()
    guard descendants(window.contentView!).compactMap({ $0 as? NSScrollView }).contains(where: { $0.isFindBarVisible }) else {
        throw HostsError("新快捷键未打开文档查找栏")
    }
    preferences.reset()
    guard preferences.bindings == SearchBindings(), SearchShortcutPreferences(defaults: defaults).bindings == SearchBindings(),
          dispatch(3, [.shift,.command]), !dispatch(37, [.shift,.command]) else { throw HostsError("恢复默认失败") }
    print("✓ 搜索快捷键录制、冲突、Esc 取消、菜单触发、交换、跨启动保存和恢复默认")
}
