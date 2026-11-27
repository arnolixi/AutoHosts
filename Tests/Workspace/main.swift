import AppKit
import SwiftUI

@MainActor func settle(_ seconds: TimeInterval = 0.25) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                       inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        NSApp.updateWindows()
    }
}

@MainActor private func editors(in view: NSView) -> [NSTextView] {
    if let text = view as? NSTextView, !text.isFieldEditor { return [text] }
    return view.subviews.flatMap(editors)
}

private func checkLineIndex() throws {
    var state: UInt64 = 42
    func pick(_ n: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1
        return Int((state >> 32) % UInt64(n))
    }
    let text = NSMutableString(string: "a\r\nb\n")
    var index = HostsLineIndex()
    index.update(text, edited: NSRange(location: 0, length: text.length), delta: text.length)
    for _ in 0..<1500 {
        let pos = pick(text.length + 1), len = pick(min(5, text.length - pos) + 1)
        let inserted = ["\r", "\n", "\r\n", "", "abc", "\n\n", "\u{2028}"][pick(7)]
        text.replaceCharacters(in: NSRange(location: pos, length: len), with: inserted)
        let size = inserted.utf16.count
        index.update(text, edited: NSRange(location: pos, length: size), delta: size - len)
        var expected = [0], offset = 0
        while offset < text.length {
            var end = 0, content = 0
            text.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: offset, length: 0))
            if end > content { expected.append(end) }
            offset = end
        }
        guard index.starts == expected else { throw HostsError("增量行号与原文不一致") }
    }
}

@MainActor private func key(_ view: NSTextView, code: UInt16 = 36, shift: Bool = true) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                                 timestamp: 0, windowNumber: view.window!.windowNumber, context: nil,
                                 characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code)!
    view.keyDown(with: event)
}

@MainActor private func searchField(in view: NSView) -> NSSearchField? {
    if let field = view as? NSSearchField { return field }
    for child in view.subviews { if let field = searchField(in: child) { return field } }
    return nil
}

@MainActor private func checkWorkspace() throws {
    let name = "local.autohosts.workspace-test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: folder)
    }

    let hosts = folder.appendingPathComponent("hosts")
    let aliases = (1...90).map { "alias-\($0).example.test" }.joined(separator: " ")
    let original = "# 公共配置\r\n127.0.0.1 localhost\r\n192.0.2.1 " + aliases + "\r\n# 最后一行"
    try Data(original.utf8).write(to: hosts)
    let model = AppModel(storageURL: folder.appendingPathComponent("groups.json"), hosts: hosts,
                         writeHosts: { _ in throw HostsError("界面验证不应写入 hosts") })
    let group = Group(name: "办公室")
    try model.saveGroup(group)
    let draft = (1...90).map { "192.0.2.\($0)  host-\($0).example.test" }.joined(separator: "\n")
    model.edit(draft, in: group.id)
    guard model.savePendingText() else { throw HostsError("无法创建测试草稿") }

    let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.titleVisibility = .hidden
    window.toolbarStyle = .unifiedCompact
    window.contentViewController = NSHostingController(rootView: WorkspaceView(model: model, searchShortcuts: SearchShortcutPreferences(defaults: defaults), settings: {}).defaultAppStorage(defaults))
    window.setFrame(NSRect(x: 80, y: 100, width: 800, height: 490), display: true)
    window.makeKeyAndOrderFront(nil)
    defer { window.close() }
    NSApp.activate(ignoringOtherApps: true)
    settle()

    guard let content = window.contentView, let text = editors(in: content).first(where: { $0.isEditable }),
          let scroll = text.enclosingScrollView else { throw HostsError("缺少可编辑的正文") }
    let initialWidth = scroll.contentSize.width
    window.makeFirstResponder(text)
    let token = (draft as NSString).range(of: "host-50.example.test")
    text.setSelectedRange(token)
    text.scrollRangeToVisible(token)
    text.insertText("changed.example.test", replacementRange: token)
    text.breakUndoCoalescing()
    settle(0.5)
    let cursor = text.selectedRange(), offset = text.visibleRect.minY
    NotificationCenter.default.post(name: .toggleHostsSidebar, object: nil)
    settle()
    guard scroll.contentSize.width > initialWidth + 100, editors(in: content).contains(where: { $0 === text }) else {
        throw HostsError("折叠侧栏未扩展当前编辑器")
    }

    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    settle()
    guard let raw = editors(in: content).first(where: { $0 !== text }), !raw.isEditable,
          raw.string.utf8.elementsEqual(original.utf8), raw.visibleRect.minX == 0, raw.visibleRect.minY == 0 else {
        throw HostsError("原文的起始位置、内容或只读状态异常")
    }
    window.setFrame(NSRect(x: 80, y: 100, width: 560, height: 350), display: true)
    settle()
    guard let rawScroll = raw.enclosingScrollView, rawScroll.contentSize.width + ((rawScroll.superview as? HostsEditorPane)?.ruler.frame.width ?? 0) > 520,
          rawScroll.contentSize.height > 235, raw.bounds.width <= rawScroll.contentSize.width + 1 else {
        throw HostsError("窄窗口未充分显示原文或长行未换行")
    }
    NotificationCenter.default.post(name: .findHosts, object: nil)
    settle()
    guard rawScroll.isFindBarVisible, !scroll.isFindBarVisible else { throw HostsError("查找目标错误") }
    let end = (raw.string as NSString).range(of: "# 最后一行")
    raw.scrollRangeToVisible(end)
    settle()
    guard raw.visibleRect.minY > 0, raw.visibleRect.minX == 0 else { throw HostsError("无法纵向滚动至末行") }

    window.setFrame(NSRect(x: 80, y: 100, width: 800, height: 490), display: true)
    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    settle()
    guard text.isEditable, text.selectedRange() == cursor, abs(text.visibleRect.minY - offset) < 20,
          text.undoManager?.canUndo == true else { throw HostsError("返回编辑器后丢失编辑状态") }
    text.undoManager?.undo()
    settle(0.5)
    guard model.text(for: group) == draft, try Data(contentsOf: hosts) == Data(original.utf8) else {
        throw HostsError("撤销或测试文件校验失败")
    }
    print("✓ 紧凑编辑区、折叠侧栏、完整原文、长行换行、查找、光标与撤销")
    model.selection = nil
    settle()
    guard let readOnly = editors(in: content).first, !readOnly.isEditable else { throw HostsError("系统初始状态应为只读") }
    try model.setSystemManagement(true)
    settle()
    guard let system = editors(in: content).first(where: { $0.isEditable }), system.allowsUndo else {
        throw HostsError("接管后未显示可编辑的系统正文")
    }
    let extra = "\n192.0.2.18  editing.system.test\n"
    window.makeFirstResponder(system)
    system.insertText(extra, replacementRange: NSRange(location: system.string.utf16.count, length: 0))
    settle(0.5)
    guard model.systemDraft?.text == original + extra else { throw HostsError("原生编辑未保存为系统草稿") }
    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    settle()
    guard editors(in: content).contains(where: { !$0.isEditable && $0.string == original }) else {
        throw HostsError("原文预览未显示已生效版本")
    }
    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    settle()
    try model.setSystemManagement(false)
    settle()
    guard editors(in: content).allSatisfy({ !$0.isEditable }), try Data(contentsOf: hosts) == Data(original.utf8) else {
        throw HostsError("暂停后未恢复只读或草稿意外写入磁盘 hosts")
    }
    print("✓ 系统接管编辑、原文与草稿切换、暂停后只读")
    try model.setSystemManagement(true)
    let keyboardCases: [(String, NSRange, String, Int)] = [
        ("abc\ndef", NSRange(location: 1, length: 0), "abc\n\ndef", 4),
        ("a\r\nbc", NSRange(location: 4, length: 0), "a\r\nbc\r\n", 7),
        ("a\r\nbc", NSRange(location: 0, length: 1), "a\r\n\r\nbc", 3),
        ("abc\n", NSRange(location: 4, length: 0), "abc\n\n", 5),
        ("", NSRange(location: 0, length: 0), "\n", 1),
        ("a\nbc\nd", NSRange(location: 0, length: 4), "a\nbc\n\nd", 5)
    ]
    for (initial, sel, expected, caret) in keyboardCases {
        model.editSystem(initial); settle()
        let edit = editors(in: content).first(where: { $0.isEditable })!
        window.makeFirstResponder(edit)
        edit.setSelectedRange(sel)
        key(edit); settle()
        guard edit.string == expected && edit.selectedRange() == NSRange(location: caret, length: 0),
              model.systemDraft?.text == expected else {
            throw HostsError("Shift + 回车异常：\(edit.string.debugDescription) \(edit.selectedRange())，期望 \(caret)")
        }
        edit.undoManager?.undo(); settle()
        guard edit.string == initial else { throw HostsError("新建行不能撤销：\(initial.debugDescription) → \(edit.string.debugDescription)") }
    }
    model.editSystem("abcd"); settle()
    let current = editors(in: content).first(where: { $0.isEditable })!
    current.setSelectedRange(NSRange(location: 2, length: 0))
    key(current, shift: false); settle()
    guard current.string == "ab\ncd" else { throw HostsError("普通回车的行为已改变") }
    try model.discardSystemDraft()
    print("✓ Shift + 回车的行中、末行、多行选区、CRLF、撤销和普通回车")

    let second = Group(name: "停用分组")
    try model.saveGroup(second)
    let terms = "# 🐈\r\n" + draft + "\n192.0.2.99  prefix.target.test  TARGET.test  alt.test"
    model.edit(terms, in: second.id)
    model.selection = nil
    settle()
    let rows = try HostsSearchResults.find("target.test", in: model.searchDocuments, limit: 1)
    guard rows.total == 1, let hit = rows.rows.first, hit.line == 92, hit.match == "TARGET.test" else {
        throw HostsError("别名的整词匹配、UTF-16 或行号异常")
    }
    let groupStates = model.active
    NotificationCenter.default.post(name: .searchAllHosts, object: nil)
    settle()
    guard let field = searchField(in: content) else { throw HostsError("全局搜索没有显示") }
    window.makeFirstResponder(field)
    guard let input = field.currentEditor() as? NSTextView else { throw HostsError("搜索输入框没有获得焦点") }
    input.insertText("target.test", replacementRange: input.selectedRange())
    settle(0.5)
    input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    settle(0.5)
    guard searchField(in: content) == nil, model.selection == second.id,
          let focused = window.firstResponder as? NSTextView, focused.selectedRange() == hit.range,
          (focused.string as NSString).substring(with: hit.range) == "TARGET.test", focused.visibleRect.minY > 0,
          let ruler = (focused.enclosingScrollView?.superview as? HostsEditorPane)?.ruler,
          ruler.lines.starts.count == 92, ruler.lines.line(at: hit.range.location) + 1 == hit.line else {
        throw HostsError("搜索未跳至停用分组的目标行并选中域名")
    }
    guard model.active == groupStates, try Data(contentsOf: hosts) == Data(original.utf8) else {
        throw HostsError("搜索改变了分组或系统 hosts")
    }
    print("✓ 全局搜索打开停用分组、跨行定位别名、精确选中和滚动")

    let sysDraft = "# 系统草稿 🐈\r\n# 192.0.2.22  target.test"
    model.editSystem(sysDraft)
    let partial = HostsSearchDocument(groupID: UUID(), name: "其他", text: "192.0.2.33 sub.target.test")
    let page = try HostsSearchResults.find("target.test", in: [partial] + model.searchDocuments, limit: 1)
    guard page.total == 3, page.rows.count == 1, page.rows.first?.document == 1 else {
        throw HostsError("跨配置精确匹配优先级或分页统计错误")
    }
    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    settle()
    NotificationCenter.default.post(name: .searchAllHosts, object: nil)
    settle()
    guard let search = searchField(in:content), let editQuery = search.currentEditor() as? NSTextView else {
        throw HostsError("全局搜索打开后未自动获得焦点")
    }
    editQuery.insertText("target.test", replacementRange: editQuery.selectedRange())
    settle(0.4)
    editQuery.doCommand(by: #selector(NSResponder.moveDown(_:))); settle(0.1)
    editQuery.doCommand(by: #selector(NSResponder.moveUp(_:))); settle(0.1)
    editQuery.doCommand(by: #selector(NSResponder.insertNewline(_:))); settle(0.4)
    guard model.selection == nil, let located = window.firstResponder as? NSTextView,
          located.isEditable, located.string == sysDraft,
          located.selectedRange() == (sysDraft as NSString).range(of: "target.test"),
          try Data(contentsOf: hosts) == Data(original.utf8) else { throw HostsError("未从原文正确定位到系统草稿的注释映射") }
    print("✓ 同域名跨配置、键盘选择和系统草稿跳转")

}

MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.regular)
    NSApp.finishLaunching()
    do { try checkLineIndex(); try checkWorkspace(); try checkSearchShortcuts() }
    catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
}
