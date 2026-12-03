import AppKit
import SwiftUI

final class PlainHostsView: NSTextView {
    var acceptsFind = true
    var onReadOnlyAttempt: (() -> Void)?
    var focusWhenAttached = false
    var scrollToTopWhenAttached = true
    weak var lineRuler: HostsLineRuler?
    var placeholder = "" {
        didSet { if oldValue != placeholder { needsDisplay = true } }
    }

    var pendingJump: HostsJump?
    var didJump: ((UUID) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { needsDisplay = true; lineRuler?.needsDisplay = true }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { needsDisplay = true; lineRuler?.needsDisplay = true }
        return ok
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawErrorLine(in: rect)
        guard isEditable, acceptsFind, window?.firstResponder === self else { return }
        let sel = selectedRange()
        guard sel.length == 0, let layout = layoutManager, let storage = textStorage else { return }
        let origin = textContainerOrigin
        let baseHeight = font.map { layout.defaultLineHeight(for: $0) } ?? 16
        let fragMinY: CGFloat
        let glyphHeight: CGFloat
        if storage.length == 0 {
            fragMinY = 0
            glyphHeight = baseHeight
        } else if sel.location >= storage.length {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 {
                fragMinY = extra.minY
                glyphHeight = min(extra.height, baseHeight)
            } else {
                let glyph = layout.glyphIndexForCharacter(at: storage.length - 1)
                let frag = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                fragMinY = frag.minY
                glyphHeight = frag.height > baseHeight ? frag.height - HostsSyntaxTheme.lineSpacing : frag.height
            }
        } else {
            let glyph = layout.glyphIndexForCharacter(at: sel.location)
            let frag = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            fragMinY = frag.minY
            glyphHeight = frag.height > baseHeight ? frag.height - HostsSyntaxTheme.lineSpacing : frag.height
        }
        let bandRect = NSRect(x: 0, y: origin.y + fragMinY - 2, width: bounds.width, height: glyphHeight + 4)
        if bandRect.intersects(rect) {
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            bandRect.intersection(rect).fill()
        }
    }

    private func drawErrorLine(in rect: NSRect) {
        guard let ruler = lineRuler, let number = ruler.errorLine,
              (1...ruler.lines.starts.count).contains(number),
              let layout = layoutManager, let container = textContainer, let length = textStorage?.length else { return }
        let start = ruler.lines.starts[number - 1]
        let end = number < ruler.lines.starts.count ? ruler.lines.starts[number] : length
        let origin = textContainerOrigin
        let visible = layout.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let chars = layout.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
        let range = NSIntersectionRange(chars, NSRange(location: start, length: end - start))
        guard range.length > 0 else { return }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        NSColor.systemOrange.withAlphaComponent(0.06).setFill()
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
            NSRect(x: 0, y: origin.y + fragment.minY, width: self.bounds.width, height: fragment.height).intersection(rect).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let origin = textContainerOrigin
        let pad = textContainer?.lineFragmentPadding ?? 5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.placeholderTextColor
        ]
        (placeholder as NSString).draw(at: NSPoint(x: origin.x + pad, y: origin.y), withAttributes: attrs)
    }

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

    private var canToggleComment: Bool { isEditable && acceptsFind && !hasMarkedText() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleComment(_:)) { return canToggleComment }
        return super.validateMenuItem(menuItem)
    }

    @objc func toggleComment(_ sender: Any?) {
        guard canToggleComment, let storage = textStorage else { return }
        let source = storage.mutableString
        let selection = selectedRange()
        let last = selection.length == 0 ? selection.location : NSMaxRange(selection) - 1
        var start = 0
        source.getLineStart(&start, end: nil, contentsEnd: nil, for: NSRange(location: selection.location, length: 0))
        let blockStart = start
        var end = start
        // Each prefix marks the insertion point and the existing comment marker, if any.
        var prefixes: [(range: NSRange, blank: Bool)] = []
        repeat {
            var contentEnd = 0
            source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start, length: 0))
            let content = NSRange(location: start, length: contentEnd - start)
            let token = source.rangeOfCharacter(from: CharacterSet.whitespaces.inverted, options: [], range: content)
            let blank = token.location == NSNotFound
            let offset = blank ? start : token.location
            var length = 0
            if !blank && source.character(at: offset) == 35 {
                length = offset + 1 < contentEnd && source.character(at: offset + 1) == 32 ? 2 : 1
            }
            prefixes.append((NSRange(location: offset, length: length), blank))
            start = end
        } while end <= last && end < source.length

        let nonblank = prefixes.filter { !$0.blank }
        let removing = !nonblank.isEmpty && nonblank.allSatisfy { $0.range.length > 0 }
        let edits = removing ? nonblank : (nonblank.isEmpty ? [prefixes[0]] : prefixes)
        let marker = removing ? "" : "# "
        var replacement = "", cursor = blockStart
        var newStart = selection.location, newEnd = NSMaxRange(selection)
        for prefix in edits {
            let offset = prefix.range.location
            let removed = removing ? prefix.range.length : 0
            replacement += source.substring(with: NSRange(location: cursor, length: offset - cursor)) + marker
            cursor = offset + removed
            // Keep a selected line start anchored before its new prefix. A caret follows it.
            func shift(_ position: Int, followInsertion: Bool) -> Int {
                guard position > offset || (position == offset && followInsertion) else { return 0 }
                return marker.utf16.count - min(removed, position - offset)
            }
            newStart += shift(selection.location, followInsertion: selection.length == 0)
            newEnd += shift(NSMaxRange(selection), followInsertion: true)
        }
        replacement += source.substring(with: NSRange(location: cursor, length: end - cursor))
        let block = NSRange(location: blockStart, length: end - blockStart)
        breakUndoCoalescing()
        guard shouldChangeText(in: block, replacementString: replacement) else { return }
        storage.replaceCharacters(in: block, with: replacement)
        didChangeText()
        setSelectedRange(NSRange(location: newStart, length: newEnd - newStart))
        breakUndoCoalescing()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if !isEditable, acceptsFind, modifiers.isDisjoint(with: [.command, .control]) {
            let printable = event.characters?.unicodeScalars.contains {
                !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
            } ?? false
            if printable || [51, 117, 36, 76, 48].contains(event.keyCode) {
                onReadOnlyAttempt?()
                return
            }
        }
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
        window?.acceptsMouseMovedEvents = true
        if scrollToTopWhenAttached, window != nil {
            scrollToTopWhenAttached = false
            if pendingJump == nil, let sv = enclosingScrollView {
                sv.contentView.scroll(to: .zero)
                sv.reflectScrolledClipView(sv.contentView)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.pendingJump == nil, let sv = self.enclosingScrollView else { return }
                    sv.contentView.scroll(to: .zero)
                    sv.reflectScrolledClipView(sv.contentView)
                }
            }
        }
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
    var errorLine: Int?
    var focusOnOpen = false
    var placeholder = ""
    var accessibilityName: String?
    var jump: HostsJump?
    var onJump: ((UUID) -> Void)?
    var onLineCount: ((Int) -> Void)?
    var onEdit: (String) -> Void = { _ in }
    var onReadOnlyAttempt: (() -> Void)?
    var onSelection: ((NSRange) -> Void)?
    var duplicateDocument: HostsDuplicateDocument?
    var duplicatePeers: [HostsDuplicateDocument] = []
    var duplicateOptions = HostsDuplicateOptions()
    var onDuplicates: ((HostsDuplicateReport) -> Void)?
    var onDuplicateOpen: ((HostsDuplicateDocument, HostsDuplicateOccurrence) -> Void)?

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSLayoutManagerDelegate {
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
        private var tokens: [(range: NSRange, color: NSColor)] = []
        private static let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted
        var duplicateHover: HostsDuplicateHover?
        private var duplicateInput: HostsDuplicateInput?
        private var duplicateTask: Task<Void, Never>?
        init(_ parent: HostsTextEditor) { self.parent = parent }
        deinit { duplicateTask?.cancel() }

        func cancelDuplicates() {
            duplicateTask?.cancel()
            duplicateTask = nil
            duplicateInput = nil
        }

        func updateDuplicates(in editor: NSTextView) {
            guard parent.isCurrent else { cancelDuplicates(); duplicateHover?.update(HostsDuplicateReport()); return }
            var current = parent.duplicateDocument ?? HostsDuplicateDocument(text: editor.string)
            current.text = editor.string
            let input = HostsDuplicateInput(documents: [current] + parent.duplicatePeers, options: parent.duplicateOptions)
            guard duplicateInput != input else { return }
            duplicateTask?.cancel()
            duplicateInput = input
            // Hide stale ranges immediately; a changed document must never offer an old jump.
            duplicateHover?.update(HostsDuplicateReport())
            line = NSRange()
            editor.needsDisplay = true
            // Full-document analysis is debounced and off the main thread.
            duplicateTask = Task { @MainActor [weak self, weak editor] in
                do {
                    try await Task.sleep(nanoseconds: 150_000_000)
                    let worker = Task.detached(priority: .userInitiated) { try input.find() }
                    let found = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    try Task.checkCancellation()
                    guard let self, let editor, self.parent.isCurrent else { return }
                    self.duplicateHover?.update(found)
                    self.line = NSRange()
                    editor.needsDisplay = true
                    self.parent.onDuplicates?(found)
                } catch { /* A newer edit or a different document replaced this analysis. */ }
            }
        }

        private func readLine(in source: NSString, at index: Int) {
            line = source.lineRange(for: NSRange(location: index, length: 0))
            tokens.removeAll(keepingCapacity: true)
            let hash = source.range(of: "#", options: .literal, range: line)
            let end = hash.location == NSNotFound ? NSMaxRange(line) : hash.location
            let content = NSRange(location: line.location, length: end - line.location)
            let start = source.rangeOfCharacter(from: Self.nonWhitespace, range: content)
            if start.location != NSNotFound {
                let rest = NSRange(location: start.location, length: end - start.location)
                let space = source.rangeOfCharacter(from: .whitespacesAndNewlines, range: rest)
                let firstToken = NSRange(location: rest.location, length: space.location == NSNotFound ? rest.length : space.location - rest.location)
                if firstToken.length <= 45, HostSyntax.address(source.substring(with: firstToken)) != nil {
                    tokens.append((firstToken, HostsSyntaxTheme.ipAddress))
                    var scan = NSMaxRange(firstToken)
                    var hostIndex = 0
                    while scan < end {
                        let tail = NSRange(location: scan, length: end - scan)
                        let hostStart = source.rangeOfCharacter(from: Self.nonWhitespace, range: tail)
                        guard hostStart.location != NSNotFound else { break }
                        let hostTail = NSRange(location: hostStart.location, length: end - hostStart.location)
                        let hostEnd = source.rangeOfCharacter(from: .whitespacesAndNewlines, range: hostTail)
                        let hostRange = NSRange(location: hostStart.location,
                                                length: hostEnd.location == NSNotFound ? hostTail.length : hostEnd.location - hostStart.location)
                        let key = HostSyntax.key(source.substring(with: hostRange))
                        if HostSyntax.protected.contains(key) {
                            tokens.append((hostRange, HostsSyntaxTheme.protectedHost))
                        } else if hostIndex > 0 {
                            tokens.append((hostRange, HostsSyntaxTheme.aliasHost))
                        }
                        hostIndex += 1
                        scan = NSMaxRange(hostRange)
                    }
                }
            }
            if end < NSMaxRange(line) {
                tokens.append((NSRange(location: end, length: NSMaxRange(line) - end), HostsSyntaxTheme.comment))
            }
        }

        nonisolated func layoutManager(_ layoutManager: NSLayoutManager, lineSpacingAfterGlyphAt glyphIndex: Int,
                                       withProposedLineFragmentRect rect: NSRect) -> CGFloat {
            HostsSyntaxTheme.lineSpacing
        }

        func layoutManager(_ layoutManager: NSLayoutManager, shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
                           forDrawingToScreen screen: Bool, atCharacterIndex index: Int,
                           effectiveRange range: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
            guard screen else { return nil }
            guard let range, let storage = layoutManager.textStorage, index < storage.length else { return attrs }
            if !NSLocationInRange(index, line) { readLine(in: storage.mutableString, at: index) }
            var low = 0, high = tokens.count
            while low < high {
                let mid = (low + high) / 2
                if NSMaxRange(tokens[mid].range) <= index { low = mid + 1 } else { high = mid }
            }
            var span: NSRange
            var attributes: [NSAttributedString.Key: Any] = [:]
            if low < tokens.count, NSLocationInRange(index, tokens[low].range) {
                span = tokens[low].range
                attributes[.foregroundColor] = tokens[low].color
            } else {
                let start = low == 0 ? line.location : NSMaxRange(tokens[low - 1].range)
                let end = low == tokens.count ? NSMaxRange(line) : tokens[low].range.location
                span = NSRange(location: start, length: end - start)
            }
            // Intersect syntax spans with every diagnostic token, including IPs and comments.
            if let duplicate = duplicateHover?.report.positions(atOrAfter: index).first?.range {
                if NSLocationInRange(index, duplicate) {
                    span = NSIntersectionRange(span, duplicate)
                    attributes[.backgroundColor] = NSColor.systemOrange.withAlphaComponent(0.20)
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attributes[.underlineColor] = NSColor.systemOrange
                } else if duplicate.location < NSMaxRange(span) {
                    span.length = duplicate.location - span.location
                }
            }
            range.pointee = NSIntersectionRange(range.pointee, span)
            return attrs.merging(attributes) { existing, _ in existing }
        }
        @objc func charactersChanged(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
            line = NSRange()
            ruler?.update(storage.mutableString, edited: storage.editedRange, delta: storage.changeInLength)
            storage.layoutManagers.first?.firstTextView?.needsDisplay = true
            reportCount()
            if !updating && parent.isCurrent && parent.editable { parent.onEdit(storage.string) }
            if let editor = storage.layoutManagers.first?.firstTextView { updateDuplicates(in: editor) }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            editor.needsDisplay = true
            ruler?.needsDisplay = true
            guard !updating, parent.isCurrent, let selection = parent.onSelection else { return }
            selection(editor.selectedRange())
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> HostsEditorPane {
        let scroll = HostsScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.findBarPosition = .aboveContent
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView.automaticallyAdjustsContentInsets = false
        scroll.borderType = .noBorder
        let editor = PlainHostsView(frame: scroll.contentView.bounds)
        editor.focusWhenAttached = focusOnOpen
        editor.placeholder = placeholder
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
        let canEdit = editable && isCurrent
        editor.backgroundColor = canEdit ? .textBackgroundColor : HostsSyntaxTheme.readOnlyBackground
        editor.textContainerInset = NSSize(width: 12, height: 10)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.string = text
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.acceptsFind = isCurrent
        editor.isEditable = canEdit
        editor.isSelectable = true
        editor.setAccessibilityLabel(accessibilityName ?? (editable ? "分组 hosts 文本" : "系统 hosts 原文"))
        scroll.documentView = editor
        let pane = HostsEditorPane(scroll: scroll, editor: editor)
        editor.lineRuler = pane.ruler
        context.coordinator.duplicateHover = HostsDuplicateHover(editor: editor)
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
        pane.ruler.errorLine = errorLine
        context.coordinator.duplicateHover?.open = onDuplicateOpen
        guard let editor = pane.scroll.documentView as? PlainHostsView else { return }
        if isCurrent && !editor.acceptsFind { editor.focusAfterLayout() }
        editor.acceptsFind = isCurrent
        let canEdit = editable && isCurrent
        editor.isEditable = canEdit
        editor.placeholder = placeholder
        let targetBg = canEdit ? NSColor.textBackgroundColor : HostsSyntaxTheme.readOnlyBackground
        if editor.backgroundColor != targetBg {
            editor.backgroundColor = targetBg
            pane.ruler.needsDisplay = true
        }
        if editor.string != text, !editor.hasMarkedText() {
            context.coordinator.updating = true
            let selection = editor.selectedRange()
            editor.string = text
            editor.undoManager?.removeAllActions()
            editor.setSelectedRange(NSRange(location: min(selection.location, text.utf16.count), length: 0))
            editor.needsDisplay = true
            context.coordinator.updating = false
        }
        editor.didJump = onJump
        editor.onReadOnlyAttempt = onReadOnlyAttempt
        editor.pendingJump = isCurrent ? jump : nil
        editor.revealAfterLayout()
        context.coordinator.reportCount()
        context.coordinator.updateDuplicates(in: editor)
    }

    static func dismantleNSView(_ pane: HostsEditorPane, coordinator: Coordinator) {
        (pane.scroll.documentView as? PlainHostsView)?.onReadOnlyAttempt = nil
        coordinator.cancelDuplicates()
        coordinator.duplicateHover?.dismantle()
    }
}
