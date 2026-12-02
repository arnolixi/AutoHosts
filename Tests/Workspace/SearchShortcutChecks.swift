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
    guard dispatch(3, [.command,.shift]) else { throw HostsError("默认 ⇧⌘F 没有触发菜单") }
    settle()
    guard descendants(window.contentView!).contains(where: { $0 is NSSearchField }) else { throw HostsError("默认快捷键未打开全局搜索") }

    let panel = NSWindow(contentViewController: NSHostingController(rootView: SearchShortcutSettingsView(preferences: preferences)
        .frame(width: 440, height: 155)))
    panel.isReleasedWhenClosed = false
    panel.makeKeyAndOrderFront(nil)
    defer { panel.contentViewController = nil; panel.close() }
    settle()
    guard panel.isKeyWindow else {
        throw HostsError("快捷键录制测试需要前台窗口。请解锁 Mac 并让测试窗口保持在前台，再运行 Scripts/test.sh --ui。")
    }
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
    recorder.performClick(nil)
    press(37, "L", [.shift,.command])
    let custom = SearchShortcut("l", [.command,.shift])
    guard preferences.bindings.all == custom, SearchShortcutPreferences(defaults: defaults).bindings.all == custom,
          recorder.title == custom.label else { throw HostsError("录制或持久化 ⇧⌘L 失败") }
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
