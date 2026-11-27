import AppKit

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
    private var width: CGFloat = 25
    override var intrinsicContentSize: NSSize { NSSize(width: width, height: NSView.noIntrinsicMetric) }
    private(set) var lines = HostsLineIndex()
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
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
        let width = CGFloat(max(2, String(lines.starts.count).count)) * 7 + 11
        if self.width != width { self.width = width; invalidateIntrinsicContentSize() }
        needsDisplay = true
    }

    override func draw(_ rect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        rect.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 0.5, height: rect.height).fill()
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
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: NSColor.secondaryLabelColor]
        var i = lines.line(at: chars.location)
        while i < lines.starts.count {
            let start = lines.starts[i]
            if start > NSMaxRange(chars) { break }
            if start >= chars.location {
                let fragment: NSRect
                if start == length {
                    fragment = layout.extraLineFragmentRect
                } else {
                    let glyph = layout.glyphIndexForCharacter(at: start)
                    fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                }
                let height = fragment.height > 0 ? fragment.height : layout.defaultLineHeight(for: font)
                let y = convert(NSPoint(x: 0, y: origin.y + fragment.minY + height / 2), from: editor).y
                let label = String(i + 1) as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: bounds.maxX - 5 - size.width, y: y - size.height / 2), withAttributes: attrs)
            }
            i += 1
        }
    }
}
