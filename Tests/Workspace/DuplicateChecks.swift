import AppKit
import SwiftUI

@MainActor private func checkAliasColors() throws {
    let line = "  192.0.2.1 first.test second.test  LOCALHOST. # 🐈\n" as NSString
    let storage = NSTextStorage(string: line as String)
    let layout = NSLayoutManager()
    storage.addLayoutManager(layout)
    let coordinator = HostsTextEditor(text: line as String, editable: true).makeCoordinator()
    let spans: [(String, NSColor?)] = [("# 🐈\n", HostsSyntaxTheme.comment), ("LOCALHOST.", HostsSyntaxTheme.protectedHost),
                                      ("192.0.2.1", HostsSyntaxTheme.ipAddress), (" first.test ", nil),
                                      ("second.test", HostsSyntaxTheme.aliasHost)]
    for (text, color) in spans {
        let expected = line.range(of: text)
        var range = NSRange(location: 0, length: line.length)
        let attributes = coordinator.layoutManager(layout, shouldUseTemporaryAttributes: [:], forDrawingToScreen: true,
                                                    atCharacterIndex: NSMaxRange(expected) - 1, effectiveRange: &range)
        guard range == expected, (attributes?[.foregroundColor] as? NSColor) == color else {
            throw HostsError("别名行的着色范围错误：\(text.debugDescription) \(range)")
        }
    }
}

@MainActor func checkDuplicateHighlights() throws {
    try checkAliasColors()
    // All editor mutations below are direct test actions. Ignore physical input
    // delivered while the fixture temporarily becomes the foreground window.
    let keyboard = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { _ in nil }
    defer { if let keyboard { NSEvent.removeMonitor(keyboard) } }
    let name = "local.autohosts.duplicates-test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: folder)
    }
    let tx = FileTransaction(hosts: folder.appendingPathComponent("hosts"), backups: folder.appendingPathComponent("backups"))
    let baseline = "127.0.0.1 localhost\n192.0.2.1 system.test\n"
    try Data(baseline.utf8).write(to: tx.hosts)
    let peer = Group(name: "已启用", rules: [Rule(domain: "peer.test", ip: "192.0.2.1")])
    let inactive = Group(name: "停用", rules: [Rule(domain: "isolated.test", ip: "192.0.2.1")])
    let draft = Group(name: "重复提示")
    let storage = folder.appendingPathComponent("groups.json")
    try JSONEncoder().encode(EditorLibrary(library: Library(groups: [draft, peer, inactive], revisions: [try peer.revision(): peer]))).write(to: storage)
    _ = try tx.apply(ApplyRequest(expected: digest(tx.read()), groups: [peer]))
    let model = AppModel(storageURL: storage, hosts: tx.hosts, writeHosts: { try tx.apply($0) })
    let original = "# 🐈 同一域名的重复与地址冲突仅作提示\r\n192.0.2.2 local.test\r\n192.0.2.3 LOCAL.test.\n192.0.2.2 system.test peer.test isolated.test\n::1 dual.test\n127.0.0.1 dual.test\n# local.test"
    model.edit(original, in: draft.id)
    // Unsaved changes in another group do not replace its currently applied revision.
    model.edit("192.0.2.1 different.test", in: peer.id)
    model.selection = draft.id
    let window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 850, height: 440),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = NSHostingController(rootView: WorkspaceView(model: model,
        searchShortcuts: SearchShortcutPreferences(defaults: defaults), settings: {}).defaultAppStorage(defaults))
    window.setContentSize(NSSize(width: 850, height: 580))
    window.makeKeyAndOrderFront(nil)
    defer { window.contentViewController = nil; window.close() }
    NSApp.activate(ignoringOtherApps: true)
    settle(0.6)
    func editors(_ view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView, !text.isFieldEditor { return [text] }
        return view.subviews.flatMap(editors)
    }
    guard let text = editors(window.contentView!).first(where: \.isEditable),
          let layout = text.layoutManager, let coordinator = layout.delegate as? HostsTextEditor.Coordinator else {
        throw HostsError("缺少重复提示编辑器")
    }
    func highlighted(_ needle: String, last: Bool = false) -> Bool {
        let range = (text.string as NSString).range(of: needle, options: last ? .backwards : [])
        guard range.location != NSNotFound else { return false }
        var effective = range
        let attributes = coordinator.layoutManager(layout, shouldUseTemporaryAttributes: [:], forDrawingToScreen: true,
                                                    atCharacterIndex: range.location, effectiveRange: &effective)
        return attributes?[.backgroundColor] != nil && attributes?[.underlineStyle] != nil && NSLocationInRange(range.location, effective)
    }
    guard highlighted("local.test"), highlighted("LOCAL.test."), highlighted("system.test"), highlighted("peer.test"),
          !highlighted("isolated.test"), !highlighted("dual.test"), !highlighted("dual.test", last: true),
          !highlighted("local.test", last: true) else {
        throw HostsError("重复高亮、停用分组排除、已生效版本、双栈或注释识别错误")
    }
    guard text.string.utf8.elementsEqual(original.utf8), text.textStorage?.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil else {
        throw HostsError("高亮检查失败：正文一致=\(text.string.utf8.elementsEqual(original.utf8))，持久背景=\(text.textStorage?.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)，输入法编辑中=\(text.hasMarkedText())")
    }
    window.makeFirstResponder(text)
    let duplicate = (text.string as NSString).range(of: "LOCAL.test.")
    text.insertText("unique.test", replacementRange: duplicate)
    text.breakUndoCoalescing()
    settle(0.5)
    guard !highlighted("local.test"), !highlighted("unique.test") else { throw HostsError("修复重复后仍残留高亮") }
    text.undoManager?.undo()
    settle(0.5)
    guard highlighted("local.test"), text.string == original else { throw HostsError("撤销后重复提示或正文未恢复") }

    guard let hover = coordinator.duplicateHover else { throw HostsError("缺少悬浮列表") }
    guard hover.responds(to: #selector(NSResponder.mouseEntered(with:))),
          hover.responds(to: #selector(NSResponder.mouseMoved(with:))),
          hover.responds(to: #selector(NSResponder.mouseExited(with:))) else { throw HostsError("缺少原生鼠标事件响应") }
    let report = hover.report
    guard report.count == 3, report.locationCount == 6,
          let local = report.groups.first(where: { $0.key.value == "local.test" }), local.locations.count == 2 else {
        throw HostsError("页面重复项没有列出全部位置")
    }
    // Exercise mouse hit testing rather than opening the popover directly.
    let first = local.locations[0].range
    text.scrollRangeToVisible(first)
    settle()
    let glyph = layout.glyphRange(forCharacterRange: NSRange(location: first.location, length: 1), actualCharacterRange: nil)
    let rect = layout.boundingRect(forGlyphRange: glyph, in: text.textContainer!)
    let point = text.convert(NSPoint(x: rect.midX + text.textContainerOrigin.x, y: rect.midY + text.textContainerOrigin.y), to: nil)
    let mouse = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
    hover.mouseEntered(with: mouse)
    settle(0.4)
    guard hover.popover?.isShown == true else { throw HostsError("悬浮在高亮域名后未弹出列表") }
    guard let popoverView = hover.popover?.contentViewController?.view,
          let popupWindow = popoverView.window else { throw HostsError("没有悬浮内容") }
    // Click the second row in the rendered popover; assert the resulting source range.
    let click = popoverView.convert(NSPoint(x: 150, y: popoverView.isFlipped ? 125 : popoverView.bounds.height - 125), to: nil)
    for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: click, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: popupWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        NSApp.sendEvent(event)
    }
    settle(0.4)
    guard text.selectedRange() == local.locations[1].range else { throw HostsError("悬浮列表未跳到第二个重复位置") }
    guard let systemLocation = report.groups.first(where: { $0.key.value == "system.test" })?.locations.last else {
        throw HostsError("页面列表缺少系统重复位置")
    }
    hover.open?(report.documents[systemLocation.document], systemLocation)
    settle(0.5)
    guard model.selection == nil, let systemEditor = editors(window.contentView!).first,
          systemEditor.selectedRange() == (baseline as NSString).range(of: "system.test") else { throw HostsError("跨系统文档跳转错误") }
    model.selection = draft.id
    settle(0.5)
    guard let peerLocation = report.groups.first(where: { $0.key.value == "peer.test" })?.locations.last else {
        throw HostsError("页面列表缺少分组重复位置")
    }
    guard let restored = editors(window.contentView!).first(where: \.isEditable),
          let restoredCoordinator = restored.layoutManager?.delegate as? HostsTextEditor.Coordinator else { throw HostsError("返回分组失败") }
    restoredCoordinator.duplicateHover?.open?(report.documents[peerLocation.document], peerLocation)
    settle(0.5)
    guard let preview = editors(window.contentView!).first(where: { !$0.isEditable && $0.string == EditorLibrary().text(for: peer) }),
          preview.selectedRange() == (preview.string as NSString).range(of: "peer.test"),
          model.text(for: peer) == "192.0.2.1 different.test" else { throw HostsError("生效版本跳转异常：\(editors(window.contentView!).map { "editable=\($0.isEditable) selection=\($0.selectedRange()) text=\($0.string)" })；draft=\(model.text(for: peer))") }
    guard restoredCoordinator.duplicateHover?.report.count == 0 else { throw HostsError("被遮盖的编辑器仍保留悬浮响应") }
    guard let previewCoordinator = preview.layoutManager?.delegate as? HostsTextEditor.Coordinator,
          previewCoordinator.duplicateHover?.report.groups.first(where: { $0.key.value == "peer.test" })?.locations.count == 2 else {
        throw HostsError("生效版本中丢失了原来的重复位置")
    }
    // Return via the app command so the read-only preview is dismissed.
    NotificationCenter.default.post(name: .toggleHostsOriginal, object: nil)
    model.selection = inactive.id
    settle()
    model.selection = draft.id
    settle(0.5)
    defaults.set(true, forKey: HostsDuplicateOptions.commentsKey)
    defaults.set(true, forKey: HostsDuplicateOptions.addressesKey)
    settle(0.7)
    guard let updated = editors(window.contentView!).first(where: \.isEditable),
          let updatedCoordinator = updated.layoutManager?.delegate as? HostsTextEditor.Coordinator,
          let updatedReport = updatedCoordinator.duplicateHover?.report,
          updatedReport.groups.contains(where: { $0.key.kind == .address }),
          updatedReport.groups.first(where: { $0.key.value == "local.test" })?.locations.count == 3 else {
        throw HostsError("注释/IP 设置未即时生效")
    }
    guard let renderedLayout = updated.layoutManager, let renderedContainer = updated.textContainer else { throw HostsError("缺少正文布局") }
    renderedLayout.ensureLayout(for: renderedContainer)
    let visibleGlyphs = renderedLayout.glyphRange(forBoundingRect: updated.visibleRect.offsetBy(dx: -updated.textContainerOrigin.x, dy: -updated.textContainerOrigin.y), in: renderedContainer)
    guard visibleGlyphs.length > 0, updated.visibleRect.height > 40 else {
        throw HostsError("切换预览后正文不可见：visible=\(updated.visibleRect)，frame=\(updated.frame)，glyphs=\(visibleGlyphs)")
    }
    updated.needsDisplay = true
    updated.displayIfNeeded()
    window.displayIfNeeded()
    if let path = ProcessInfo.processInfo.environment["AUTOHOSTS_DUPLICATE_SNAPSHOT"], let content = window.contentView,
       let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    defaults.set(false, forKey: HostsDuplicateOptions.commentsKey)
    defaults.set(false, forKey: HostsDuplicateOptions.addressesKey)
    settle(0.5)
    guard updatedCoordinator.duplicateHover?.report.count == 3 else { throw HostsError("关闭注释/IP 后提示未更新") }
    print("✓ 悬浮完整列表、同文档/系统/生效版本点击跳转、页面全部位置及注释/IP 设置即时切换")

    var finished = false, failure: Error?
    Task {
        do { try await model.saveGroupToSystem(draft.id, enableIfNeeded: true) }
        catch { failure = error }
        finished = true
    }
    for _ in 0..<30 where !finished { settle(0.1) }
    if let failure { throw failure }
    guard finished, model.active[draft.id] != nil, model.pendingText.isEmpty else { throw HostsError("重复域名仍阻止保存和应用") }
    let applied = String(decoding: try tx.read(), as: UTF8.self)
    guard applied.contains("192.0.2.2\tlocal.test"), applied.contains("192.0.2.3\tLOCAL.test."),
          applied.contains("192.0.2.1\tpeer.test"), applied.contains("192.0.2.2\tpeer.test"),
          applied.hasPrefix(baseline) else { throw HostsError("保存重复映射丢失了地址或系统原文") }
    print("✓ 正文重复高亮、注释/双栈/停用分组排除、编辑消除、撤销恢复及允许保存应用")
}
