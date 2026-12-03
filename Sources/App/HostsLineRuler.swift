import AppKit

/// 编辑器配色与排版常量；随行号栏一起编译，便于独立测试。
enum HostsSyntaxTheme {
    static let lineSpacing: CGFloat = 4.5

    static let ipAddress = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.42, green: 0.72, blue: 1.00, alpha: 1.0)
            : NSColor(srgbRed: 0.04, green: 0.32, blue: 0.72, alpha: 1.0)
    }

    static let protectedHost = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.34, green: 0.83, blue: 0.86, alpha: 1.0)
            : NSColor(srgbRed: 0.05, green: 0.46, blue: 0.54, alpha: 1.0)
    }

    static let aliasHost = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(white: 0.82, alpha: 1.0) : NSColor(white: 0.24, alpha: 1.0)
    }

    static let comment = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.50, green: 0.55, blue: 0.62, alpha: 1.0)
            : NSColor(srgbRed: 0.43, green: 0.47, blue: 0.52, alpha: 1.0)
    }

    static let readOnlyBackground = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.972, alpha: 1)
    }
}

/// UTF-16 offsets of logical line starts, including the empty line after a final terminator.
struct HostsLineIndex {
    private(set) var starts = [0]

    func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while low + 1 < high {
            let mid = low + (high - low) / 2
            if starts[mid] <= offset { low = mid } else { high = mid }
        }
        return low
    }

    mutating func update(_ source: NSString, edited: NSRange, delta: Int) {
        // Include neighbours so joining or separating the two halves of CRLF is handled.
        let first = max(0, line(at: edited.location) - 1)
        let resume = min(starts.count, line(at: NSMaxRange(edited) - delta) + 2)
        let hasSuffix = resume < starts.count
        let stop = hasSuffix ? starts[resume] + delta : source.length
        var offset = starts[first]
        var changed: [Int] = []
        while offset < stop {
            var end = 0, contentEnd = 0
            source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            if end > contentEnd && (!hasSuffix || end < stop) { changed.append(end) }
            offset = end
        }
        if delta != 0 {
            for i in resume..<starts.count { starts[i] += delta }
        }
        starts.replaceSubrange((first + 1)..<resume, with: changed)
    }
}

/// Reserve a real viewport below the native find bar rather than relying on
/// content insets: NSTextView can scroll a match underneath an inset-only bar.
final class HostsScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard isFindBarVisible, let bar = findBarView else { return }
        let barFrame = convert(bar.bounds, from: bar)
        guard barFrame.height > 0 else { return }
        func belowBar(_ frame: NSRect) -> NSRect {
            if isFlipped {
                let top = min(frame.maxY, max(frame.minY, barFrame.maxY))
                return NSRect(x: frame.minX, y: top, width: frame.width, height: frame.maxY - top)
            }
            let top = max(frame.minY, min(frame.maxY, barFrame.minY))
            return NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: top - frame.minY)
        }
        // Older macOS versions may already tile the clip view below the bar.
        // Clamping to its edge avoids reserving the same space twice.
        contentView.frame = belowBar(contentView.frame)
        if let scroller = verticalScroller { scroller.frame = belowBar(scroller.frame) }
    }
}

final class HostsEditorPane: NSView {
    let scroll: NSScrollView
    let ruler: HostsLineRuler

    init(scroll: NSScrollView, editor: NSTextView) {
        self.scroll = scroll
        ruler = HostsLineRuler(scroll: scroll, editor: editor)
        super.init(frame: .zero)
        clipsToBounds = true
        for view in [ruler as NSView, scroll as NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        ruler.setContentHuggingPriority(.required, for: .horizontal)
        ruler.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            ruler.leadingAnchor.constraint(equalTo: leadingAnchor), ruler.topAnchor.constraint(equalTo: topAnchor),
            ruler.bottomAnchor.constraint(equalTo: bottomAnchor), ruler.trailingAnchor.constraint(equalTo: scroll.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("HostsEditorPane is created with its editor") }
}

final class HostsLineRuler: NSView {
    private weak var editor: NSTextView?
    private var width: CGFloat = 38
    override var intrinsicContentSize: NSSize { NSSize(width: width, height: NSView.noIntrinsicMetric) }
    private(set) var lines = HostsLineIndex()
    var errorLine: Int? {
        didSet { if oldValue != errorLine { needsDisplay = true; editor?.needsDisplay = true } }
    }
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private let activeNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    override var isFlipped: Bool { true }

    init(scroll: NSScrollView, editor: NSTextView) {
        self.editor = editor
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
        let source = editor.string as NSString
        update(source, edited: NSRange(location: 0, length: source.length), delta: source.length)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        editor.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.frameDidChangeNotification, object: editor)
    }
    required init?(coder: NSCoder) { fatalError("HostsLineRuler is created with its editor") }
    @objc private func redraw() { needsDisplay = true }

    func update(_ source: NSString, edited: NSRange, delta: Int) {
        lines.update(source, edited: edited, delta: delta)
        let width = CGFloat(max(2, String(lines.starts.count).count)) * 8 + 22
        if self.width != width { self.width = width; invalidateIntrinsicContentSize() }
        needsDisplay = true
    }

    override func draw(_ rect: NSRect) {
        (editor?.backgroundColor ?? .textBackgroundColor).setFill()
        rect.fill()
        NSColor.labelColor.withAlphaComponent(0.022).setFill()
        rect.fill()
        NSColor.separatorColor.withAlphaComponent(0.38).setFill()
        NSRect(x: bounds.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height).fill()
        guard let editor, let layout = editor.layoutManager,
              let container = editor.textContainer, let font = editor.font else { return }
        let origin = editor.textContainerOrigin
        let visible = editor.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        guard let context = NSGraphicsContext.current?.cgContext, let clip = editor.enclosingScrollView?.contentView else { return }
        let viewport = convert(clip.bounds, from: clip)
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: viewport.minY, width: bounds.width, height: viewport.height))
        defer { context.restoreGState() }
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let length = editor.textStorage?.length ?? 0
        let activeLine: Int? = {
            guard editor.isEditable, editor.window?.firstResponder === editor else { return nil }
            let sel = editor.selectedRange()
            return sel.length == 0 ? lines.line(at: min(sel.location, length)) : nil
        }()
        let defaultHeight = layout.defaultLineHeight(for: font)
        let defaultAttrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: NSColor.tertiaryLabelColor]
        let activeAttrs: [NSAttributedString.Key: Any] = [.font: activeNumberFont, .foregroundColor: NSColor.labelColor]
        let errorAttrs: [NSAttributedString.Key: Any] = [.font: activeNumberFont, .foregroundColor: NSColor.systemOrange]
        var i = lines.line(at: chars.location)
        while i < lines.starts.count {
            let start = lines.starts[i]
            if start > NSMaxRange(chars) { break }
            if start >= chars.location {
                let fragment: NSRect
                let glyphHeight: CGFloat
                if start == length {
                    fragment = layout.extraLineFragmentRect
                    glyphHeight = fragment.height > 0 ? min(fragment.height, defaultHeight) : defaultHeight
                } else {
                    let glyph = layout.glyphIndexForCharacter(at: start)
                    fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    glyphHeight = fragment.height > defaultHeight ? fragment.height - HostsSyntaxTheme.lineSpacing : (fragment.height > 0 ? fragment.height : defaultHeight)
                }
                let y = convert(NSPoint(x: 0, y: origin.y + fragment.minY + glyphHeight / 2), from: editor).y
                let isError = i + 1 == errorLine
                let attrs = isError ? errorAttrs : (i == activeLine ? activeAttrs : defaultAttrs)
                let label = String(i + 1) as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: bounds.maxX - 10 - size.width, y: y - size.height / 2), withAttributes: attrs)
                if isError {
                    NSColor.systemOrange.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 4, y: y - 2, width: 4, height: 4)).fill()
                }
            }
            i += 1
        }
    }
}
