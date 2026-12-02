import AppKit
import SwiftUI
import ServiceManagement

@MainActor final class AppModel: ObservableObject {
    @Published private(set) var store = EditorLibrary() {
        didSet { draftRevisions.removeAll(keepingCapacity: true) }
    }
    private var draftRevisions: [UUID: (group: Group, revision: String?)] = [:]
    @Published private(set) var pendingSystemDraft: SystemHostsDraft?
    var systemDraft: SystemHostsDraft? { pendingSystemDraft ?? store.system.draft }
    @Published private(set) var pendingText: [UUID: String] = [:]
    @Published private(set) var syntaxIssues: [UUID: String] = [:]
    var onConfigurationChange: (() -> Void)?
    private var autosave: Task<Void, Never>?
    private var saveDeadline: ContinuousClock.Instant?
    private var library: Library { store.library }
    @Published private(set) var document: HostsDocument?
    @Published private(set) var busy = false
    @Published var selection: UUID?
    @Published var problem: String?
    @Published var lastAction = ""
    private var libraryReadable = true
    private var libraryVersion: String?
    private let storage: URL
    private let hosts: URL
    private let writeHosts: (ApplyRequest) async throws -> Data
    var groups: [Group] { library.groups }
    var hasSavedConfiguration: Bool { libraryVersion != nil }
    var selected: Group? { groups.first { $0.id == selection } }
    var active: [UUID: String] { document?.active ?? [:] }
    // Other groups keep their applied revision when saving the current document.
    func appliedPeers(excluding id: UUID?) -> [Group] {
        groups.compactMap { group in
            guard group.id != id, let revision = active[group.id] else { return nil }
            return library.revisions[revision]
        }
    }
    func hasUnappliedDraft(_ group: Group) -> Bool {
        guard let revision = active[group.id] else { return false }
        if pendingText[group.id] != nil || syntaxIssues[group.id] != nil { return true }
        if draftRevisions[group.id]?.group != group {
            draftRevisions[group.id] = (group, try? group.revision())
        }
        return draftRevisions[group.id]?.revision != revision
    }
    var hasDraft: Bool {
        groups.contains(where: hasUnappliedDraft)
    }

    init(storageURL: URL? = nil, hosts: URL = Service.hosts,
         writeHosts: @escaping (ApplyRequest) async throws -> Data = { try await WriterClient.call(request: $0) }) {
        self.writeHosts = writeHosts
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.hosts = hosts
        storage = storageURL ?? support.appendingPathComponent("AutoHosts/groups.json")
        reload()
    }

    func reload() {
        guard !busy else { return }
        guard savePendingText() else { return }
        do {
            try refreshLibrary()
            let file = try HostsDocument(Data(contentsOf: hosts))
            try adopt(file)
            if libraryReadable { problem = nil }
        } catch {
            document = nil
            problem = error.localizedDescription
        }
    }

    func reloadFromWindow() {
        guard !busy else { return }
        if (!pendingText.isEmpty || pendingSystemDraft != nil) && !savePendingText() {
            let alert = NSAlert()
            alert.messageText = "有草稿尚未保存"
            alert.informativeText = (problem ?? "") + "\n可以先复制编辑框中的文字，或放弃未保存的编辑并从磁盘重新载入。"
            alert.addButton(withTitle: "继续编辑")
            alert.addButton(withTitle: "放弃编辑并重新载入")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            pendingText.removeAll()
            pendingSystemDraft = nil
        }
        reload()
    }

    private func refreshLibrary() throws {
        do {
            let data = FileManager.default.fileExists(atPath: storage.path) ? try Data(contentsOf: storage) : nil
            let version = data.map(digest)
            if version != libraryVersion {
                store = try data.map { try JSONDecoder().decode(EditorLibrary.self, from: $0) } ?? EditorLibrary()
                syntaxIssues = [:]
                for group in groups {
                    if let text = store.sources[group.id.uuidString], let issue = HostSyntax.paste(text).issues.first {
                        syntaxIssues[group.id] = issue
                    }
                }
                libraryVersion = version
            }
            libraryReadable = true
        } catch {
            libraryReadable = false
            throw HostsError("无法读取本地分组：\(error.localizedDescription)")
        }
    }
    private func adopt(_ file: HostsDocument) throws {
        var next = library
        for (id, hash) in file.active where !next.groups.contains(where: { $0.id == id }) {
            if let restored = next.revisions[hash], restored.id == id { next.groups.append(restored) }
        }
        if next.groups != library.groups { try persist(next) }
        document = file
    }
    private func persist(_ next: Library, sources: [String: String]? = nil, system: SystemHostsManagement? = nil) throws {
        guard libraryReadable else { throw HostsError("分组文件无法读取，请先恢复本地数据。") }
        try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockPath = storage.deletingLastPathComponent().appendingPathComponent(".groups.lock")
        let fd = open(lockPath.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HostsError("无法锁定分组文件。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HostsError("另一个窗口正在保存，请稍后重试。") }
        let disk = FileManager.default.fileExists(atPath: storage.path) ? try Data(contentsOf: storage) : nil
        guard disk.map(digest) == libraryVersion else { throw HostsError("本地分组已发生变化，请重新载入。") }
        let updated = EditorLibrary(library: next, sources: sources ?? store.sources, system: system ?? store.system)
        let bytes = try JSONEncoder().encode(updated)
        try bytes.write(to: storage, options: .atomic)
        libraryVersion = digest(bytes)
        let changed = updated.library.groups != library.groups || updated.sources != store.sources
        store = updated
        if changed { onConfigurationChange?() }
    }

    func syncSnapshot() throws -> SyncDocument {
        guard !busy else { throw HostsError("正在应用系统配置，请稍后同步。") }
        try flushText()
        try refreshLibrary()
        try adopt(HostsDocument(Data(contentsOf: hosts)))
        return SyncDocument(groups: groups.map { SyncedGroup(id: $0.id, name: $0.name, text: store.text(for: $0)) })
    }

    func checkSyncImport(_ incoming: SyncDocument, expected: SyncDocument) throws {
        guard try syncSnapshot().groups == expected.groups else { throw HostsError("同步期间本机草稿已更改，请重新同步。") }
        let retained = Set(incoming.groups.map(\.id))
        if let missing = groups.first(where: { active[$0.id] != nil && !retained.contains($0.id) }) {
            throw HostsError("远端已删除本机启用中的「\(missing.name)」。请先停用该分组，再同步删除。")
        }
    }

    func importSync(_ incoming: SyncDocument, expected: SyncDocument) throws {
        try incoming.validate()
        try checkSyncImport(incoming, expected: expected)
        guard incoming.groups != expected.groups else { return }
        let previous = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        var next = library, sources: [String: String] = [:], issues: [UUID: String] = [:]
        next.groups = incoming.groups.map { item in
            var group = previous[item.id] ?? Group(id: item.id, name: item.name)
            group.name = item.name
            sources[item.id.uuidString] = item.text
            do {
                group.rules = try GroupSource.rules(item.text, previous: group.rules, applied: active[item.id].flatMap { library.revisions[$0]?.rules })
            } catch { issues[item.id] = error.localizedDescription }
            return group
        }
        try persist(next, sources: sources)
        syntaxIssues = issues
        if let selection, !groups.contains(where: { $0.id == selection }) { self.selection = nil }
    }
    func text(for group: Group) -> String { pendingText[group.id] ?? store.text(for: group) }

    func edit(_ text: String, in id: UUID) {
        pendingText[id] = text
        scheduleSave()
    }

    func setSystemManagement(_ enabled: Bool) throws {
        guard !busy else { throw HostsError("正在应用配置，请稍候。") }
        try flushText()
        try refreshLibrary()
        try adopt(HostsDocument(Data(contentsOf: hosts)))
        var state = store.system
        state.enabled = enabled
        try persist(library, system: state)
        problem = nil
    }

    func editSystem(_ text: String) {
        guard store.system.enabled, !busy, let document else { return }
        let version = systemDraft?.baseVersion ?? digest(Data(document.baseText.utf8))
        pendingSystemDraft = SystemHostsDraft(baseVersion: version, text: text)
        scheduleSave()
    }

    func discardSystemDraft() throws {
        guard !busy else { throw HostsError("正在应用配置，请稍候。") }
        try adopt(HostsDocument(Data(contentsOf: hosts)))
        var state = store.system
        state.draft = nil
        try persist(library, system: state)
        pendingSystemDraft = nil
        problem = nil
    }

    func applySystemDraft() async throws {
        guard !busy else { throw HostsError("正在应用配置，请稍候。") }
        try flushText()
        guard store.system.enabled, let draft = store.system.draft else { return }
        try refreshLibrary()
        guard store.system.enabled, let saved = store.system.draft,
              saved.baseVersion == draft.baseVersion, saved.text.utf8.elementsEqual(draft.text.utf8) else {
            throw HostsError("另一个窗口已修改系统草稿。请核对当前内容后再应用。")
        }
        let current = try HostsDocument(Data(contentsOf: hosts))
        try adopt(current)
        let base = current.baseText
        busy = true
        defer { busy = false }
        if !base.utf8.elementsEqual(draft.text.utf8) {
            guard digest(Data(base.utf8)) == draft.baseVersion else {
                throw HostsError("系统 hosts 已被其他程序修改，草稿已保留。可在“查看 hosts 原文”核对，或选择“放弃系统草稿”载入磁盘版本。")
            }
            do { try await apply(try appliedGroups(), replacementBase: draft.text) }
            catch {
                // The helper may have written the file before its reply was lost.
                if let actual = try? HostsDocument(Data(contentsOf: hosts)) { try? adopt(actual) }
                throw error
            }
        }
        var state = store.system
        state.draft = nil
        try persist(library, system: state)
        lastAction = "已应用系统 hosts"
        problem = nil
    }

    private func scheduleSave() {
        let now = ContinuousClock.now
        let deadline = saveDeadline ?? now.advanced(by: .seconds(5))
        saveDeadline = deadline
        // Checkpoint during continuous typing as well as after a short pause.
        if now >= deadline {
            savePendingText()
            return
        }
        autosave?.cancel()
        autosave = Task { [weak self] in
            do { try await Task.sleep(until: min(deadline, now.advanced(by: .milliseconds(350))), clock: .continuous) }
            catch { return }
            self?.savePendingText()
        }
    }

    @discardableResult func savePendingText() -> Bool {
        do { try flushText(); return true }
        catch { problem = error.localizedDescription; return false }
    }

    private func flushText() throws {
        autosave?.cancel()
        autosave = nil
        saveDeadline = nil
        guard !pendingText.isEmpty || pendingSystemDraft != nil else { return }
        var next = library, sources = store.sources, issues = syntaxIssues
        for (id, text) in pendingText {
            guard let index = next.groups.firstIndex(where: { $0.id == id }) else { throw HostsError("分组已删除，请复制尚未保存的文本。") }
            sources[id.uuidString] = text
            let applied = active[id].flatMap { library.revisions[$0] }
            do {
                next.groups[index].rules = try GroupSource.rules(text, previous: next.groups[index].rules, applied: applied?.rules)
                issues[id] = nil
            } catch { issues[id] = error.localizedDescription }
        }
        var state = store.system
        if let draft = pendingSystemDraft {
            state.draft = digest(Data(draft.text.utf8)) == draft.baseVersion ? nil : draft
        }
        try persist(next, sources: sources, system: state)
        syntaxIssues = issues
        pendingSystemDraft = nil
        pendingText.removeAll()
    }

    func checkedDraft(_ group: Group) throws -> Group {
        if let issue = syntaxIssues[group.id] { throw HostsError("「\(group.name)」\n\(issue)") }
        return groups.first(where: { $0.id == group.id }) ?? group
    }

    func saveGroup(_ group: Group) throws {
        guard !busy else { throw HostsError("正在应用配置，请稍候。") }
        try flushText()
        let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, HostSyntax.singleLine(name), name.utf8.count <= 256 else { throw HostsError("请输入有效的单行分组名。") }
        guard !groups.contains(where: { $0.id != group.id && $0.name == name }) else { throw HostsError("已有同名分组。") }
        var next = library, copy = groups.first(where: { $0.id == group.id }) ?? group
        copy.name = name
        if let i = next.groups.firstIndex(where: { $0.id == copy.id }) { next.groups[i] = copy }
        else { next.groups.append(copy) }
        try persist(next)
        selection = copy.id
    }
    func delete(_ group: Group) throws {
        guard !busy, document != nil, active[group.id] == nil else { throw HostsError("请先停用分组。") }
        try flushText()
        var next = library
        next.groups.removeAll { $0.id == group.id }
        var sources = store.sources
        sources[group.id.uuidString] = nil
        try persist(next, sources: sources)
        syntaxIssues[group.id] = nil
        selection = nil
    }
    private func appliedGroups(excluding id: UUID? = nil) throws -> [Group] {
        try active.sorted { $0.key.uuidString < $1.key.uuidString }.compactMap { key, hash in
            guard key != id else { return nil }
            guard let group = library.revisions[hash], group.id == key, try group.revision() == hash else {
                throw HostsError("找不到已生效分组的本地版本。请恢复其分组文件或使用「恢复上次写入」。")
            }
            return group
        }
    }
    func toggle(_ group: Group) {
        perform {
            var target = try self.appliedGroups(excluding: group.id)
            if self.active[group.id] == nil { target.append(try self.checkedDraft(group)) }
            try await self.apply(target)
        }
    }
    // Replace the selected set in one guarded file transaction. An overlapping
    // group retains its applied revision, even if its local draft has changed.
    func applyNetworkGroups(_ ids: Set<UUID>) async throws {
        guard !busy else { throw HostsError("另一个配置操作正在进行。") }
        try flushText()
        try refreshLibrary()
        try adopt(HostsDocument(Data(contentsOf: hosts)))
        guard ids.isSubset(of: Set(groups.map(\.id))) else { throw HostsError("目标分组已被删除，请编辑网络规则。") }
        guard ids != Set(active.keys) else { return }
        let applied = try Dictionary(uniqueKeysWithValues: appliedGroups().map { ($0.id, $0) })
        let target = try groups.filter { ids.contains($0.id) }.map { try applied[$0.id] ?? checkedDraft($0) }
        busy = true
        do {
            try await apply(target)
            busy = false
            problem = nil
        } catch {
            busy = false
            reload()
            throw error
        }
    }

    func applyDrafts() {
        perform {
            let current = try self.appliedGroups()
            let target = try current.map { try self.checkedDraft($0) }
            try await self.apply(target)
        }
    }
    func saveGroupToSystem(_ id: UUID, enableIfNeeded: Bool = false) async throws {
        guard !busy else { throw HostsError("正在应用配置，请稍候。") }
        try flushText()
        guard let group = groups.first(where: { $0.id == id }) else { throw HostsError("分组已删除。") }
        guard active[id] != nil || enableIfNeeded else { throw HostsError("请先确认启用此分组。") }
        let target = try appliedGroups(excluding: id) + [checkedDraft(group)]
        busy = true
        defer { busy = false }
        do {
            try await apply(target)
            problem = nil
        } catch {
            if let current = try? HostsDocument(Data(contentsOf: hosts)) { try? adopt(current) }
            throw error
        }
    }
    func migrate(_ ids: Set<Int>, name: String, version: String) {
        perform {
            guard let doc = self.document, doc.version == version, !ids.isEmpty else { throw HostsError("内容已变化，请重新选择条目。") }
            guard !self.groups.contains(where: { $0.name == name }) else { throw HostsError("已有同名分组。") }
            guard self.systemDraft == nil else { throw HostsError("请先应用或放弃系统草稿，再迁移条目。") }
            let selected = doc.entries.filter { ids.contains($0.id) }
            let group = Group(name: name, rules: selected.flatMap(\.rules))
            try await self.apply(try self.appliedGroups() + [group], migrating: ids)
            var sources = self.store.sources
            sources[group.id.uuidString] = selected.map { doc.base[$0.id].raw }.joined()
            try self.persist(self.library, sources: sources)
            self.selection = group.id
        }
    }
    private func apply(_ target: [Group], migrating: Set<Int> = [], replacementBase: String? = nil) async throws {
        guard let doc = document else { throw HostsError("请先重新载入 hosts。") }
        let request = ApplyRequest(expected: doc.version, groups: target.sorted { $0.id.uuidString < $1.id.uuidString }, migrating: migrating, replacementBase: replacementBase)
        let nextBytes = try doc.render(request)
        if nextBytes == doc.original { return }
        var next = library
        for group in target { next.revisions[try group.revision()] = group }
        // Persist revisions first so a crash or lost XPC reply can be reconciled from the hosts markers.
        try persist(next)
        let data = try await writeHosts(request)
        let applied = try HostsDocument(data)
        try adopt(applied)
        let retained = Set(doc.active.values).union(applied.active.values)
        var compact = library
        compact.revisions = compact.revisions.filter { retained.contains($0.key) }
        if compact.revisions.count != library.revisions.count { try? persist(compact) }
        lastAction = "已应用到系统"
    }
    func restore() {
        perform {
            guard let doc = self.document else { throw HostsError("请先重新载入 hosts。") }
            let data = try await WriterClient.call(request: nil, restore: doc.version)
            try self.adopt(HostsDocument(data))
            self.lastAction = "已恢复上一次写入前的配置"
        }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        guard savePendingText() else { return }
        busy = true
        Task {
            do {
                try await operation()
                busy = false
                problem = nil
            } catch {
                busy = false
                // A lost reply can follow a successful write. Always reconcile the actual file.
                reload()
                report(error)
            }
        }
    }
    func report(_ error: Error) {
        problem = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = error is ApprovalNeeded ? "允许系统写入" : "操作未完成"
        alert.informativeText = error.localizedDescription
        if error is ApprovalNeeded {
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        } else {
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }
}
