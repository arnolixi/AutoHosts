import AppKit
import SwiftUI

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
        font = monitor == nil ? .monospacedSystemFont(ofSize: 12, weight: .medium) : .systemFont(ofSize: 12)
        contentTintColor = monitor == nil ? nil : .controlAccentColor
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
        Form {
            Section {
                ForEach(SearchCommand.allCases, id: \.self) { command in
                    LabeledContent {
                        ShortcutRecorder(command: command, shortcut: preferences.bindings[command], record: { key in
                            let swapped = try preferences.assign(key, to: command, in: NSApp.mainMenu)
                            message = swapped ? "已交换两项搜索快捷键。" : ""
                        }, feedback: { message = $0 })
                        .frame(width: 124, height: 24)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(command.title)
                            Text(command == .all ? "检索系统 Hosts 与全部分组（含未启用草稿）" : "在当前打开的编辑器中查找文本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("搜索快捷键")
            } footer: {
                HStack(alignment: .top, spacing: 8) {
                    Text(message.isEmpty ? "点击右侧按钮录制新组合键，按 Esc 取消。两项可互换，在 AutoHosts 前台时生效。" : message)
                        .font(.caption)
                        .foregroundStyle(message.isEmpty || message.hasPrefix("已交换") ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("恢复默认") { preferences.reset(); message = "" }
                        .controlSize(.small)
                        .disabled(preferences.bindings == SearchBindings())
                }
                .padding(.top, 4)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}
