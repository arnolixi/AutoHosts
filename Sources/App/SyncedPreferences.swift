import AppKit

struct SyncedPreferences: Codable, Equatable {
    var menuBar = true
    var sidebar = true
    var shortcuts = SearchBindings()
    var networkRules: [NetworkRule] = []

    static func read(_ defaults: UserDefaults) throws -> Self {
        let decoder = JSONDecoder()
        let shortcuts = try defaults.data(forKey: SearchBindings.defaultsKey).map { try decoder.decode(SearchBindings.self, from: $0) }
        let network = try defaults.data(forKey: NetworkPreferences.defaultsKey).map { try decoder.decode(NetworkPreferences.self, from: $0) }
        return Self(menuBar: defaults.object(forKey: "menuBar") as? Bool ?? true,
                    sidebar: defaults.object(forKey: "workspaceShowsSidebar") as? Bool ?? true,
                    shortcuts: shortcuts ?? SearchBindings(), networkRules: network?.rules ?? [])
    }

    func validate() throws {
        guard shortcuts.valid else { throw HostsError("同步设置中的快捷键无效。") }
        guard Set(networkRules.map(\.id)).count == networkRules.count else { throw HostsError("同步设置中存在重复的网络规则。") }
        var conditions: [NetworkCondition: Set<Data>] = [:]
        for rule in networkRules {
            // A rule can still reference a deleted group. The network settings UI lets the user repair it.
            let normalized = try rule.validated(alongside: [], available: rule.groups)
            guard normalized.value == rule.value,
                  conditions[rule.condition, default: []].insert(Data(rule.value.utf8)).inserted else {
                throw HostsError("同步设置中的网络条件无效或重复。")
            }
        }
    }

    @MainActor func validateShortcuts(in menu: NSMenu?) throws {
        for shortcut in [shortcuts.all, shortcuts.document] {
            if let item = shortcut.conflictingItem(in: menu) {
                throw HostsError("\(shortcut.label) 已用于本机的“\(item.title)”，请调整搜索快捷键后同步。")
            }
        }
    }

    func apply(to defaults: UserDefaults) throws {
        let current = try Self.read(defaults)
        guard current != self else { return }
        var network = try defaults.data(forKey: NetworkPreferences.defaultsKey).map {
            try JSONDecoder().decode(NetworkPreferences.self, from: $0)
        } ?? NetworkPreferences()
        network.rules = networkRules
        let bindings = try JSONEncoder().encode(shortcuts)
        let rules = try JSONEncoder().encode(network)
        if current.shortcuts != shortcuts { defaults.set(bindings, forKey: SearchBindings.defaultsKey) }
        if current.networkRules != networkRules { defaults.set(rules, forKey: NetworkPreferences.defaultsKey) }
        if current.menuBar != menuBar { defaults.set(menuBar, forKey: "menuBar") }
        if current.sidebar != sidebar { defaults.set(sidebar, forKey: "workspaceShowsSidebar") }
    }

    func merged(with remote: Self, base: Self, prefer: ConflictSide?, conflicts: inout [String]) -> Self {
        func merge<T: Equatable>(_ key: KeyPath<Self, T>, _ label: String) -> T {
            let local = self[keyPath: key], other = remote[keyPath: key]
            if local == other || other == base[keyPath: key] { return local }
            if local == base[keyPath: key] { return other }
            conflicts.append(label)
            return prefer == .remote ? other : local
        }
        return Self(menuBar: merge(\.menuBar, "菜单栏入口"), sidebar: merge(\.sidebar, "侧栏"),
                    shortcuts: merge(\.shortcuts, "搜索快捷键"), networkRules: merge(\.networkRules, "网络规则"))
    }
}
