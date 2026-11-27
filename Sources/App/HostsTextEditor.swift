import AppKit
import SwiftUI

private final class PlainHostsView: NSTextView {
    var acceptsFind = true
    var focusWhenAttached = false

    var pendingJump: HostsJump?
    var didJump: ((UUID) -> Void)?

    func revealAfterLayout() {
        guard let jump = pendingJump else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingJump?.id == jump.id, self.acceptsFind, let window = self.window else { return }
            self.pendingJump = nil
            let source = self.string as NSString
            if NSMaxRange(jump.range) <= source.length && source.substring(with: jump.range) == jump.match {
                window.makeFirstResponder(self)
                self.setSelectedRange(jump.range)
                self.scrollRangeToVisible(jump.range)
                self.showFindIndicator(for: jump.range)
            }
            self.didJump?(jump.id)
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard isEditable, !hasMarkedText(), modifiers == .shift, event.keyCode == 36 || event.keyCode == 76 else {
            super.keyDown(with: event)
            return
        }
        let source = string as NSString
        let selection = selectedRange()
        let last = selection.length == 0 ? selection.location : NSMaxRange(selection) - 1
        var start = 0, end = 0, contentEnd = 0
        source.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: last, length: 0))
        let insertion = NSRange(location: contentEnd, length: 0)
        // For an unterminated last line, inherit the preceding line's terminator.
        if end == contentEnd && start > 0 {
            source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start - 1, length: 0))
        }
        let newline = end == contentEnd ? "\n" : source.substring(with: NSRange(location: contentEnd, length: end - contentEnd))
        breakUndoCoalescing()
        setSelectedRange(insertion)
        insertText(newline, replacementRange: insertion)
        breakUndoCoalescing()
        scrollRangeToVisible(selectedRange())
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        revealAfterLayout()
        if focusWhenAttached, window != nil {
            focusWhenAttached = false
            focusAfterLayout()
        }
    }

    func focusAfterLayout() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.acceptsFind, let window = self.window, window.attachedSheet == nil else { return }
            window.makeFirstResponder(self)
        }
    }

    private let documentUndo = UndoManager()
    override var undoManager: UndoManager? { documentUndo }
    @objc func undo(_ sender: Any?) { documentUndo.undo() }
    @objc func redo(_ sender: Any?) { documentUndo.redo() }
    @objc func findInDocument(_ notification: Notification) {
        guard acceptsFind, let window, window.isVisible, window.attachedSheet == nil else { return }
        window.makeFirstResponder(self)
        let command = NSMenuItem()
        command.tag = NSTextFinder.Action.showFindInterface.rawValue
        performFindPanelAction(command)
    }
}

struct HostsTextEditor: NSViewRepresentable {
    let text: String
    let editable: Bool
    var isCurrent = true
    var focusOnOpen = false
    var accessibilityName: String?
    var jump: HostsJump?
    var onJump: ((UUID) -> Void)?
    var onLineCount: ((Int) -> Void)?
    var onEdit: (String) -> Void = { _ in }
    var onSelection: ((NSRange) -> Void)?

    final class Coordinator: NSObject, NSTextViewDelegate, NSLayoutManagerDelegate {
        var parent: HostsTextEditor
        var updating = false
        weak var ruler: HostsLineRuler?
        var reportedCount: Int?

        func reportCount() {
            guard parent.isCurrent, let ruler else { reportedCount = nil; return }
            let count = ruler.lines.starts.count
            guard count != reportedCount else { return }
            reportedCount = count
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isCurrent, self.reportedCount == count else { return }
                self.parent.onLineCount?(count)
            }
        }
        // TextKit asks only for ranges it draws. Keep a single line of token ranges
        // so color never changes the document, the undo stack or the pasteboard.
        private var line = NSRange()
        private var address = NSRange()
        private var comment = NSRange()
        init(_ parent: HostsTextEditor) { self.parent = parent }

        private func readLine(in source: NSString, at index: Int) {
            line = source.lineRange(for: NSRange(location: index, length: 0))
            address = NSRange()
            let hash = source.range(of: "#", options: .literal, range: line)
            let end = hash.location == NSNotFound ? NSMaxRange(line) : hash.location
            comment = NSRange(location: end, length: NSMaxRange(line) - end)
            let content = NSRange(location: line.location, length: end - line.location)
            let start = source.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted, range: content)
            guard start.location != NSNotFound else { return }
            let rest = NSRange(location: start.location, length: end - start.location)
            let space = source.rangeOfCharacter(from: .whitespacesAndNewlines, range: rest)
            let token = NSRange(location: rest.location, length: space.location == NSNotFound ? rest.length : space.location - rest.location)
            if token.length <= 45, HostSyntax.address(source.substring(with: token)) != nil { address = token }
        }

        func layoutManager(_ layoutManager: NSLayoutManager, shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
                           forDrawingToScreen screen: Bool, atCharacterIndex index: Int,
                           effectiveRange range: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
            guard screen else { return nil }
            guard let range, let storage = layoutManager.textStorage, index < storage.length,
                  attrs[.foregroundColor] == nil else { return attrs }
            if !NSLocationInRange(index, line) { readLine(in: storage.mutableString, at: index) }
            var span = line
            var color: NSColor?
            for (token, ink) in [(address, NSColor.systemIndigo), (comment, NSColor.secondaryLabelColor)] where token.length > 0 {
                if NSLocationInRange(index, token) {
                    span = token
                    color = ink
                    break
                } else if index < token.location {
                    span.length = token.location - span.location
                    break
                } else {
                    span = NSRange(location: NSMaxRange(token), length: NSMaxRange(line) - NSMaxRange(token))
                }
            }
            range.pointee = NSIntersectionRange(range.pointee, span)
            guard let color else { return attrs }
            var result = attrs
            result[.foregroundColor] = color
            return result
        }
        @objc func charactersChanged(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
            line = NSRange()
            ruler?.update(storage.mutableString, edited: storage.editedRange, delta: storage.changeInLength)
            reportCount()
            if !updating && parent.isCurrent && parent.editable { parent.onEdit(storage.string) }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, parent.isCurrent, let selection = parent.onSelection, let editor = notification.object as? NSTextView else { return }
            selection(editor.selectedRange())
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> HostsEditorPane {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let editor = PlainHostsView(frame: scroll.contentView.bounds)
        editor.focusWhenAttached = focusOnOpen
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.allowsUndo = editable
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textColor = .textColor
        editor.backgroundColor = .textBackgroundColor
        editor.textContainerInset = NSSize(width: 7, height: 7)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.string = text
        editor.acceptsFind = isCurrent
        editor.isEditable = editable && isCurrent
        editor.isSelectable = true
        editor.setAccessibilityLabel(accessibilityName ?? (editable ? "分组 hosts 文本" : "系统 hosts 原文"))
        scroll.documentView = editor
        let pane = HostsEditorPane(scroll: scroll, editor: editor)
        context.coordinator.ruler = pane.ruler
        editor.delegate = context.coordinator
        editor.layoutManager?.delegate = context.coordinator
        if let storage = editor.textStorage {
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.charactersChanged(_:)),
                                                   name: NSTextStorage.didProcessEditingNotification, object: storage)
        }
        NotificationCenter.default.addObserver(editor, selector: #selector(PlainHostsView.findInDocument(_:)), name: .findHosts, object: nil)
        return pane
    }

    func updateNSView(_ pane: HostsEditorPane, context: Context) {
        context.coordinator.parent = self
        guard let editor = pane.scroll.documentView as? PlainHostsView else { return }
        if isCurrent && !editor.acceptsFind { editor.focusAfterLayout() }
        editor.acceptsFind = isCurrent
        editor.isEditable = editable && isCurrent
        if editor.string != text, !editor.hasMarkedText() {
            context.coordinator.updating = true
            let selection = editor.selectedRange()
            editor.string = text
            editor.undoManager?.removeAllActions()
            editor.setSelectedRange(NSRange(location: min(selection.location, text.utf16.count), length: 0))
            context.coordinator.updating = false
        }
        editor.didJump = onJump
        editor.pendingJump = isCurrent ? jump : nil
        editor.revealAfterLayout()
        context.coordinator.reportCount()
    }
}
