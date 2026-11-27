import AppKit
import SwiftUI

enum SearchCommand: String, CaseIterable {
    case all, document

    var title: String { self == .all ? "全局搜索" : "查找当前文档" }
    var menuID: NSUserInterfaceItemIdentifier { .init("AutoHosts.search." + rawValue) }
}

struct SearchShortcut: Codable, Equatable {
    let key: String
    private let flags: UInt

    static let modifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: flags) }

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags) {
        self.key = key.lowercased()
        flags = modifiers.intersection(Self.modifiers).rawValue
    }

    private var functionNumber: Int? {
        guard key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first else { return nil }
        let n = Int(scalar.value) - Int(NSEvent.SpecialKey.f1.rawValue) + 1
        return (1...20).contains(n) ? n : nil
    }

    var isValid: Bool {
        guard flags == modifiers.intersection(Self.modifiers).rawValue else { return false }
        if functionNumber != nil { return true }
        guard !modifiers.intersection([.command, .control, .option]).isEmpty,
              key == key.lowercased(), key.count == 1 else { return false }
        if key == " " { return true }
        return key.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && $0.properties.generalCategory != .privateUse
        }
    }

    init?(event: NSEvent) {
        let mods = event.modifierFlags.intersection(Self.modifiers)
        let key: String?
        if let special = event.specialKey, (NSEvent.SpecialKey.f1.rawValue...NSEvent.SpecialKey.f20.rawValue).contains(special.rawValue) {
            key = event.charactersIgnoringModifiers
        } else {
            key = event.characters(byApplyingModifiers: mods.intersection(.command))
        }
        guard let key, key.count == 1 else { return nil }
        self.init(key, mods)
        if !isValid { return nil }
    }

    var label: String {
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.compactMap { modifiers.contains($0.0) ? $0.1 : nil }.joined()
            + (functionNumber.map { "F\($0)" } ?? (key == " " ? "空格" : key.uppercased()))
    }

    @MainActor func apply(to item: NSMenuItem) {
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = modifiers
    }

    @MainActor func conflictingItem(in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if let nested = conflictingItem(in: item.submenu) { return nested }
            guard !item.keyEquivalent.isEmpty, !SearchCommand.allCases.contains(where: { $0.menuID == item.identifier }) else { continue }
            var mods = item.keyEquivalentModifierMask
            if item.keyEquivalent != item.keyEquivalent.lowercased() { mods.insert(.shift) }
            if self == SearchShortcut(item.keyEquivalent, mods) { return item }
        }
        return nil
    }
}

struct SearchBindings: Codable, Equatable {
    var all = SearchShortcut("f", [.command, .shift])
    var document = SearchShortcut("f", .command)

    subscript(_ command: SearchCommand) -> SearchShortcut {
        get { command == .all ? all : document }
        set { if command == .all { all = newValue } else { document = newValue } }
    }
}

@MainActor final class SearchShortcutPreferences: ObservableObject {
    private let defaults: UserDefaults
    private static let key = "search.shortcuts.v1"
    @Published private(set) var bindings: SearchBindings

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode(SearchBindings.self, from: data),
           saved.all.isValid, saved.document.isValid, saved.all != saved.document {
            bindings = saved
        } else { bindings = SearchBindings() }
    }

    @discardableResult func assign(_ shortcut: SearchShortcut, to command: SearchCommand, in menu: NSMenu?) throws -> Bool {
        guard shortcut.isValid else { throw HostsError("请按组合键，或使用 F1–F20。") }
        if let item = shortcut.conflictingItem(in: menu) {
            throw HostsError("\(shortcut.label) 已用于“\(item.title)”，请换一个组合键。")
        }
        let other: SearchCommand = command == .all ? .document : .all
        var next = bindings
        let swap = next[other] == shortcut
        if swap { next[other] = next[command] }
        next[command] = shortcut
        defaults.set(try JSONEncoder().encode(next), forKey: Self.key)
        bindings = next
        return swap
    }

    func reset() {
        defaults.removeObject(forKey: Self.key)
        bindings = SearchBindings()
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    let command: SearchCommand
    let shortcut: SearchShortcut
    let record: (SearchShortcut) throws -> Void
    let feedback: (String) -> Void

    func makeNSView(context: Context) -> ShortcutRecordButton {
        let button = ShortcutRecordButton()
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(ShortcutRecordButton.toggleCapture)
        return button
    }
    func updateNSView(_ button: ShortcutRecordButton, context: Context) {
        button.shortcut = shortcut
        button.record = record
        button.feedback = feedback
        button.setAccessibilityLabel(command.title + "快捷键")
        button.refresh()
    }
    static func dismantleNSView(_ button: ShortcutRecordButton, coordinator: ()) { button.stopCapture() }
}

final class ShortcutRecordButton: NSButton {
    var shortcut = SearchBindings().all
    var record: ((SearchShortcut) throws -> Void)?
    var feedback: ((String) -> Void)?
    private var monitor: Any?
    override var acceptsFirstResponder: Bool { true }

    func refresh() {
        title = monitor == nil ? shortcut.label : "请按快捷键…"
        toolTip = monitor == nil ? "点击录制快捷键" : "按 Esc 取消"
        setAccessibilityValue(title)
    }

    @objc func toggleCapture() {
        if monitor != nil { stopCapture(); return }
        guard let window, window.makeFirstResponder(self) else { return }
        feedback?("")
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, let window = self.window else { return false }
                guard window.isKeyWindow, window.firstResponder === self, !self.isHiddenOrHasHiddenAncestor else {
                    self.stopCapture()
                    return false
                }
                guard event.window == nil || event.window === window else { return false }
                self.capture(event)
                return true
            }
            return handled ? nil : event
        }
        NotificationCenter.default.addObserver(self, selector: #selector(stopCapture),
                                               name: NSWindow.didResignKeyNotification, object: window)
        refresh()
    }

    private func capture(_ event: NSEvent) {
        if event.isARepeat { return }
        if event.keyCode == 53 && event.modifierFlags.intersection(SearchShortcut.modifiers).isEmpty {
            stopCapture()
            feedback?("")
            return
        }
        guard let next = SearchShortcut(event: event) else {
            feedback?("请同时按 ⌘、⌥ 或 ⌃ 与字母、数字或标点，也可使用功能键。")
            return
        }
        do {
            try record?(next)
            stopCapture()
        } catch { feedback?(error.localizedDescription) }
    }

    @objc func stopCapture() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        refresh()
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { stopCapture() }
        return resigned
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { stopCapture() }
        super.viewWillMove(toWindow: newWindow)
    }
}

struct SearchShortcutSettingsView: View {
    @ObservedObject var preferences: SearchShortcutPreferences
    @ViewState private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(SearchCommand.allCases, id: \.self) { command in
                HStack {
                    Text(command.title)
                    Spacer()
                    ShortcutRecorder(command: command, shortcut: preferences.bindings[command], record: { key in
                        let swapped = try preferences.assign(key, to: command, in: NSApp.mainMenu)
                        message = swapped ? "已交换两项搜索快捷键。" : ""
                    }, feedback: { message = $0 })
                    .frame(width: 120, height: 24)
                }
            }
            Divider()
            HStack(alignment: .top) {
                Text(message.isEmpty ? "点击录制，Esc 取消。两项可交换，在 AutoHosts 前台生效。" : message)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("恢复默认") { preferences.reset(); message = "" }
                    .controlSize(.small).disabled(preferences.bindings == SearchBindings())
            }
        }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
