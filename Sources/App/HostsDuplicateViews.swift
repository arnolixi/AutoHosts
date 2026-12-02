import AppKit
import SwiftUI

extension AppModel {
    func duplicatePeers(excluding id: UUID?) -> [HostsDuplicateDocument] {
        appliedPeers(excluding: id).map { applied in
            let current = groups.first { $0.id == applied.id }
            if let current, !hasUnappliedDraft(current) {
                return HostsDuplicateDocument(groupID: current.id, name: current.name, text: text(for: current))
            }
            return HostsDuplicateDocument(groupID: applied.id, name: current?.name ?? applied.name,
                text: EditorLibrary().text(for: applied), snapshot: true)
        }
    }
}

struct HostsDuplicateSettings: View {
    @AppStorage(HostsDuplicateOptions.domainsKey) private var domains = true
    @AppStorage(HostsDuplicateOptions.addressesKey) private var addresses = false
    @AppStorage(HostsDuplicateOptions.commentsKey) private var comments = false
    var body: some View {
        Toggle("检查重复域名", isOn: $domains)
        Toggle("检查重复 IP 地址", isOn: $addresses)
        Divider()
        Toggle("包含注释中的域名和 IP", isOn: $comments)
    }
}

struct HostsDuplicateSettingsPage: View {
    var body: some View {
        Form {
            Section { HostsDuplicateSettings() } footer: {
                Text("检查当前文档、系统 Hosts 与其他已启用分组。域名的 IPv4 与 IPv6 分开检查；开启注释检查后，# 后的域名和 IP 也参与比较。重复提醒始终不影响保存和应用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

struct HostsDuplicateList: View {
    let report: HostsDuplicateReport
    var compact = false
    let open: (HostsDuplicateDocument, HostsDuplicateOccurrence) -> Void
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(report.groups) { group in
                    Section {
                        ForEach(group.locations) { location in
                            let doc = report.documents[location.document]
                            Button { open(doc, location) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                                    if compact {
                                        Text("\(doc.name)\(doc.snapshot ? " · 生效" : "") · \(location.line):\(location.column)\(location.comment ? " · 注释" : "")")
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).frame(width: 170, alignment: .leading)
                                        Text(preview(doc.text, location.range)).font(.system(size: 11, design: .monospaced))
                                            .lineLimit(1).truncationMode(.middle)
                                    } else {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(doc.name)\(doc.snapshot ? " · 生效版本" : "") · 第 \(location.line) 行，列 \(location.column)\(location.comment ? " · 注释" : "")")
                                                .font(.caption).foregroundStyle(.secondary)
                                            Text(preview(doc.text, location.range)).font(.system(size: 11, design: .monospaced))
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 3).padding(.horizontal, 5)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("跳转到 \(doc.name) 第 \(location.line) 行，列 \(location.column)：\(location.match)")
                            .accessibilityIdentifier("duplicate-location-\(location.id)")
                        }
                    } header: {
                        HStack {
                            Text(group.key.value).font(.system(.callout, design: .monospaced).weight(.semibold))
                                .textSelection(.enabled)
                            Spacer(minLength: 4)
                            Text("\(group.key.label) · \(group.locations.count) 处").font(.caption).foregroundStyle(.secondary)
                        }.padding(.top, 4)
                    } footer: { Divider().padding(.vertical, 3) }
                }
            }.padding(10)
        }
        .accessibilityIdentifier("duplicate-locations")
    }

    private func preview(_ text: String, _ range: NSRange) -> String {
        let source = text as NSString
        let line = source.lineRange(for: range)
        let start = max(line.location, range.location - 35), end = min(NSMaxRange(line), NSMaxRange(range) + 65)
        let safe = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        return source.substring(with: safe).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct HostsDuplicatePanel: View {
    let report: HostsDuplicateReport
    @Binding var expanded: Bool
    let open: (HostsDuplicateDocument, HostsDuplicateOccurrence) -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    Label("全部重复项 · \(report.count) 项，\(report.locationCount) 处", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.orange)
                }.buttonStyle(.plain).accessibilityIdentifier("toggle-duplicates")
                Spacer(minLength: 0)
                Text("点击位置跳转").foregroundStyle(.secondary)
                Menu { HostsDuplicateSettings() } label: { Image(systemName: "slider.horizontal.3") }
                    .menuStyle(.borderlessButton).fixedSize().help("重复检测设置")
            }.font(.caption).padding(.horizontal, 12).frame(height: 28)
            if expanded {
                HostsDuplicateList(report: report, compact: true, open: open).frame(height: 190)
            }
        }.background(Color.orange.opacity(0.035))
    }
}

/// Uses text-layout coordinates so wrapped aliases and UTF-16 offsets share the
/// exact same target as highlighting and click-to-jump.
@MainActor final class HostsDuplicateHover: NSObject {
    weak var editor: NSTextView?
    var open: ((HostsDuplicateDocument, HostsDuplicateOccurrence) -> Void)?
    private(set) var report = HostsDuplicateReport()
    private var positions: [(NSRange, [Int])] = []
    private var tracking: NSTrackingArea?
    private var pending: DispatchWorkItem?
    private var closing: DispatchWorkItem?
    private(set) var popover: NSPopover?
    private var shownRange: NSRange?

    init(editor: NSTextView) {
        self.editor = editor
        super.init()
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        editor.addTrackingArea(area)
        tracking = area
    }

    func update(_ report: HostsDuplicateReport) {
        close()
        self.report = report
        var indexed: [Int: (NSRange, [Int])] = [:]
        for (group, item) in report.groups.enumerated() {
            for hit in item.locations where hit.document == 0 {
                if indexed[hit.range.location] == nil { indexed[hit.range.location] = (hit.range, []) }
                indexed[hit.range.location]?.1.append(group)
            }
        }
        positions = indexed.values.sorted { $0.0.location < $1.0.location }
    }

    func groups(at index: Int) -> (NSRange, [HostsDuplicateGroup])? {
        var low = 0, high = positions.count
        while low < high {
            let mid = (low + high) / 2
            if positions[mid].0.location <= index { low = mid + 1 } else { high = mid }
        }
        guard low > 0, NSLocationInRange(index, positions[low - 1].0) else { return nil }
        let item = positions[low - 1]
        return (item.0, item.1.map { report.groups[$0] })
    }

    @objc(mouseMoved:) func mouseMoved(with event: NSEvent) {
        guard let editor, let layout = editor.layoutManager, let container = editor.textContainer,
              !positions.isEmpty else { return }
        let point = editor.convert(event.locationInWindow, from: nil)
        let local = NSPoint(x: point.x - editor.textContainerOrigin.x, y: point.y - editor.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: local, in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).insetBy(dx: -2, dy: 0).contains(local),
              let (range, _) = groups(at: layout.characterIndexForGlyph(at: glyph)) else { scheduleClose(); return }
        closing?.cancel()
        if shownRange == range { return }
        pending?.cancel()
        shownRange = range
        let work = DispatchWorkItem { [weak self] in self?.show(at: range.location) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    @objc(mouseExited:) func mouseExited(with event: NSEvent) { scheduleClose() }

    func show(at index: Int) {
        guard let editor, editor.window != nil, let layout = editor.layoutManager, let container = editor.textContainer,
              let (range, groups) = groups(at: index) else { return }
        popover?.close()
        let panel = NSPopover()
        panel.behavior = .transient
        panel.animates = false
        let selected = HostsDuplicateReport(documents: report.documents, groups: groups)
        let view = VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("全部重复位置（\(selected.locationCount) 处）").font(.headline)
                Spacer()
                Button { [weak self] in self?.close() } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }.padding(10)
            Divider()
            HostsDuplicateList(report: selected) { [weak self] doc, hit in
                guard let self else { return }
                self.close()
                self.open?(doc, hit)
            }
        }.frame(width: 430, height: min(380, CGFloat(selected.locationCount * 44 + groups.count * 40 + 45)))
            .onHover { [weak self] inside in
                if inside { self?.closing?.cancel() } else { self?.scheduleClose() }
            }
        panel.contentViewController = NSHostingController(rootView: view)
        popover = panel
        shownRange = range
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        let anchor = rect.intersection(editor.visibleRect)
        guard !anchor.isEmpty else { close(); return }
        panel.show(relativeTo: anchor, of: editor, preferredEdge: .maxY)
    }

    private func scheduleClose() {
        pending?.cancel()
        closing?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let window = self.popover?.contentViewController?.view.window, window.frame.contains(NSEvent.mouseLocation) { return }
            self.close()
        }
        closing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func close() {
        pending?.cancel(); closing?.cancel()
        popover?.close(); popover = nil; shownRange = nil
    }

    func dismantle() {
        close()
        if let tracking { editor?.removeTrackingArea(tracking) }
        tracking = nil
    }
}
