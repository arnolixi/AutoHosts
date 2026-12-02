import AppKit
import SwiftUI

@MainActor func checkFindBarLayout() throws {
    func editors(in view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView, !text.isFieldEditor { return [text] }
        return view.subviews.flatMap { editors(in: $0) }
    }
    for editable in [true, false] {
        let source = (1...80).map { "192.0.2.1 host-\($0).test alias-\($0).test\n" }.joined()
        let window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 700, height: 300),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: HostsTextEditor(text: source, editable: editable))
        window.setContentSize(NSSize(width: 700, height: 300))
        window.makeKeyAndOrderFront(nil)
        defer { window.contentViewController = nil; window.close() }
        NSApp.activate(ignoringOtherApps: true)
        settle()
        guard let editor = editors(in: window.contentView!).first, let scroll = editor.enclosingScrollView,
              let pane = scroll.superview as? HostsEditorPane, let layout = editor.layoutManager,
              let container = editor.textContainer else { throw HostsError("缺少查找栏测试编辑器") }
        let originalHeight = scroll.contentView.frame.height
        let first = (source as NSString).range(of: "host-1.test")
        let last = (source as NSString).range(of: "host-80.test")
        func command(_ action: NSTextFinder.Action) {
            let item = NSMenuItem()
            item.tag = action.rawValue
            editor.performFindPanelAction(item)
            settle()
        }
        func glyphRect(_ range: NSRange) -> NSRect {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            return layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        }
        func checkVisible(_ range: NSRange) throws {
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            settle()
            guard let bar = scroll.findBarView, scroll.isFindBarVisible else { throw HostsError("查找栏未显示") }
            let barRect = pane.convert(bar.bounds, from: bar)
            let viewport = pane.convert(scroll.contentView.bounds, from: scroll.contentView)
            let token = pane.convert(glyphRect(range), from: editor)
            guard !barRect.intersects(viewport), !barRect.intersects(token), viewport.insetBy(dx: -1, dy: -1).contains(token) else {
                throw HostsError("查找栏遮挡正文：bar=\(barRect)，viewport=\(viewport)，token=\(token)")
            }
            guard abs(pane.ruler.frame.minY - scroll.frame.minY) < 1,
                  abs(pane.ruler.frame.maxY - scroll.frame.maxY) < 1 else { throw HostsError("查找栏与行号区域重叠") }
        }
        window.makeFirstResponder(editor)
        command(.showFindInterface)
        try checkVisible(first)
        if editable, let path = ProcessInfo.processInfo.environment["AUTOHOSTS_FIND_BAR_SNAPSHOT"],
           let content = window.contentView, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        try checkVisible(last)
        command(.hideFindInterface)
        guard !scroll.isFindBarVisible, abs(scroll.contentView.frame.height - originalHeight) < 1 else { throw HostsError("关闭查找栏后残留空白") }
        for width: CGFloat in [560, 900] {
            window.setContentSize(NSSize(width: width, height: 340))
            settle()
            command(.showFindInterface)
            try checkVisible(first)
            if editable {
                command(.showReplaceInterface)
                try checkVisible(first)
                try checkVisible(last)
                command(.hideReplaceInterface)
                try checkVisible(first)
            }
            command(.hideFindInterface)
            guard !scroll.isFindBarVisible, editor.string == source else { throw HostsError("查找栏切换改变了文档") }
        }
        print("✓ \(editable ? "可编辑正文" : "只读原文")查找栏独立占位、首末匹配可见、行号对齐、替换展开及窄窗口")
    }
}
