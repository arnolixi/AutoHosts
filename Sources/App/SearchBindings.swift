import AppKit
import Combine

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
    static let defaultsKey = "search.shortcuts.v1"
    var valid: Bool { all.isValid && document.isValid && all != document }
    var all = SearchShortcut("f", [.command, .shift])
    var document = SearchShortcut("f", .command)

    subscript(_ command: SearchCommand) -> SearchShortcut {
        get { command == .all ? all : document }
        set { if command == .all { all = newValue } else { document = newValue } }
    }
}

@MainActor final class SearchShortcutPreferences: ObservableObject {
    private let defaults: UserDefaults
    @Published private(set) var bindings: SearchBindings

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        bindings = SearchBindings()
        reload()
    }

    func reload() {
        if let data = defaults.data(forKey: SearchBindings.defaultsKey), let saved = try? JSONDecoder().decode(SearchBindings.self, from: data),
           saved.valid {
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
        defaults.set(try JSONEncoder().encode(next), forKey: SearchBindings.defaultsKey)
        bindings = next
        return swap
    }

    func reset() {
        defaults.removeObject(forKey: SearchBindings.defaultsKey)
        bindings = SearchBindings()
    }
}
