import Foundation
import Combine
import AppKit

private struct SyncCheckpoint: Codable {
    let account: String
    let hashes: [String: String]
    let order: [UUID]?
    let date: Date
    let preferences: SyncedPreferences?
}

struct SyncConflict {
    let names: [String]
    fileprivate let local: SyncDocument
    fileprivate let remote: SyncDocument
}

struct DAVConnectionDraft: Codable, Equatable {
    var address: String
    var username: String
    var automatic: Bool
    var hasPassword = false

    // Keep unfinished credentials separate from the active connection and bound to the typed endpoint.
    var credentialAccount: String { "form." + digest(Data((address + "\0" + username).utf8)) }
}

@MainActor final class DAVSyncController: ObservableObject {
    private static let settingsKey = "webdav.settings.v1"
    private static let checkpointKey = "webdav.checkpoint.v1"
    private static let preferencesKey = "webdav.includePreferences"
    private static let draftKey = "webdav.connectionDraft.v1"
    private let defaults: UserDefaults
    private let model: AppModel
    private let makeClient: (DAVSettings) throws -> DAVClient
    private var scheduled: Task<Void, Never>?
    private var changedWhileSyncing = false
    private var importing = false
    private var defaultsObserver: AnyCancellable?
    private var observedPreferences: SyncedPreferences?
    var onPreferencesImported: (() -> Void)?
    @Published private(set) var includePreferences: Bool
    @Published private(set) var connectionDraft: DAVConnectionDraft?
    var connectionForm: DAVConnectionDraft {
        connectionDraft ?? DAVConnectionDraft(address: settings?.directory.absoluteString ?? "",
                                              username: settings?.username ?? "", automatic: settings?.automatic ?? false)
    }
    var onIdle: (() -> Void)?
    var hasPendingWork: Bool { scheduled != nil || working }
    @Published private(set) var settings: DAVSettings?
    @Published private(set) var working = false
    @Published private(set) var feedback = ""
    @Published private(set) var failed = false
    @Published private(set) var pendingCertificate: DAVCertificate?
    @Published private(set) var conflict: SyncConflict?
    @Published private(set) var lastSync: Date?

    static func automaticEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: settingsKey).flatMap { try? JSONDecoder().decode(DAVSettings.self, from: $0) }?.automatic == true
    }

    init(model: AppModel, defaults: UserDefaults = .standard, makeClient: @escaping (DAVSettings) throws -> DAVClient = {
        DAVClient(settings: $0, password: $0.username.isEmpty ? "" : try DAVKeychain.read($0.account))
    }) {
        self.model = model
        self.defaults = defaults
        self.makeClient = makeClient
        includePreferences = defaults.bool(forKey: Self.preferencesKey)
        connectionDraft = defaults.data(forKey: Self.draftKey).flatMap { try? JSONDecoder().decode(DAVConnectionDraft.self, from: $0) }
        settings = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(DAVSettings.self, from: $0) }
        lastSync = checkpoint?.date
        model.onConfigurationChange = { [weak self] in self?.localChanged() }
        observePreferences()
    }

    func editConnection(_ form: DAVConnectionDraft, password: String? = nil) throws {
        guard !working else { throw HostsError("同步进行中。") }
        let previous = connectionDraft
        var draft = form
        if previous?.credentialAccount != draft.credentialAccount { draft.hasPassword = false }
        if let password {
            if password.isEmpty {
                if draft.hasPassword { try DAVKeychain.remove(draft.credentialAccount) }
            } else { try DAVKeychain.save(password, account: draft.credentialAccount) }
            draft.hasPassword = !password.isEmpty
        }
        defaults.set(try JSONEncoder().encode(draft), forKey: Self.draftKey)
        connectionDraft = draft
        scheduled?.cancel()
        scheduled = nil
        if let previous, previous.hasPassword, previous.credentialAccount != draft.credentialAccount {
            try DAVKeychain.remove(previous.credentialAccount)
        }
    }

    func finishConnectionEdits() throws {
        guard let draft = connectionDraft else { return }
        let password = draft.hasPassword ? try DAVKeychain.read(draft.credentialAccount) : ""
        if draft.hasPassword && password.isEmpty { throw HostsError("请重新填写 WebDAV 密码。") }
        try configure(address: draft.address, username: draft.username, password: password, automatic: draft.automatic)
        try clearConnectionDraft()
        failed = false
        feedback = "连接设置已保存"
        schedule()
    }

    private func clearConnectionDraft() throws {
        if let draft = connectionDraft, draft.hasPassword { try DAVKeychain.remove(draft.credentialAccount) }
        defaults.removeObject(forKey: Self.draftKey)
        connectionDraft = nil
    }

    func finishConnectionEditsIfValid() {
        do { try finishConnectionEdits() }
        catch { failed = true; feedback = error.localizedDescription }
    }

    func setIncludePreferences(_ enabled: Bool) {
        guard !working else { return }
        includePreferences = enabled
        defaults.set(enabled, forKey: Self.preferencesKey)
        observePreferences()
        schedule()
    }

    private func observePreferences() {
        defaultsObserver = nil
        guard includePreferences else { observedPreferences = nil; return }
        observedPreferences = try? SyncedPreferences.read(defaults)
        defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, let current = try? SyncedPreferences.read(self.defaults),
                      current != self.observedPreferences else { return }
                self.observedPreferences = current
                self.localChanged()
            }
    }

    private func currentPreferences() throws -> SyncedPreferences? {
        try includePreferences ? SyncedPreferences.read(defaults) : nil
    }

    private func checkPreferences(_ expected: SyncedPreferences?) throws {
        guard try currentPreferences() == expected else { throw HostsError("同步期间本机设置已更改，请重新同步。") }
    }

    private var checkpoint: SyncCheckpoint? {
        guard let data = defaults.data(forKey: Self.checkpointKey),
              let saved = try? JSONDecoder().decode(SyncCheckpoint.self, from: data),
              saved.account == settings?.account else { return nil }
        return saved
    }

    @discardableResult
    func configure(address: String, username: String, password: String, automatic: Bool) throws -> DAVSettings {
        guard !working else { throw HostsError("同步进行中。") }
        // Keep an older connection's location if it already synced successfully.
        var new = try DAVSettings(address: address, username: username, automatic: automatic,
                                  existingDirectory: lastSync == nil ? nil : settings?.directory)
        if let pin = settings?.certificate, pin.belongs(to: new.directory) { new.certificate = pin }
        var credential = password
        if credential.isEmpty, let old = settings, !old.username.isEmpty, old.username == new.username,
           old.account != new.account, DAVSettings.syncDirectory(for: old.directory) == new.directory.appendingPathComponent("", isDirectory: true) {
            credential = try DAVKeychain.read(old.account)
        }
        if !credential.isEmpty {
            guard !new.username.isEmpty else { throw HostsError("填写密码时也需要填写用户名。") }
            try DAVKeychain.save(credential, account: new.account)
        }
        if let old = settings, old.account != new.account && !old.username.isEmpty { try DAVKeychain.remove(old.account) }
        if settings?.account != new.account {
            defaults.removeObject(forKey: Self.checkpointKey)
            lastSync = nil
            conflict = nil
            pendingCertificate = nil
        }
        try save(new)
        if !automatic { scheduled?.cancel(); scheduled = nil }
        return new
    }

    private func save(_ new: DAVSettings) throws {
        defaults.set(try JSONEncoder().encode(new), forKey: Self.settingsKey)
        settings = new
    }

    func trustAndSync(_ certificate: DAVCertificate) async throws {
        guard !working, var current = settings, certificate == pendingCertificate, certificate.belongs(to: current.directory) else {
            throw HostsError("连接或证书已变化，请重新同步并核对指纹。")
        }
        current.certificate = certificate
        try save(current)
        await synchronize()
    }

    func forgetCertificate() throws {
        guard !working, var current = settings else { throw HostsError("请在同步完成后重试。") }
        current.certificate = nil
        try save(current)
        pendingCertificate = nil
        failed = false
        feedback = "已恢复系统证书验证"
    }

    func disconnect() throws {
        guard !working else { throw HostsError("同步进行中。") }
        try clearConnectionDraft()
        if let settings, !settings.username.isEmpty { try DAVKeychain.remove(settings.account) }
        scheduled?.cancel()
        scheduled = nil
        defaults.removeObject(forKey: Self.settingsKey)
        defaults.removeObject(forKey: Self.checkpointKey)
        settings = nil
        pendingCertificate = nil
        conflict = nil
        lastSync = nil
        feedback = ""
        failed = false
    }

    private func localChanged() {
        guard !importing, settings?.automatic == true else { return }
        if working { changedWhileSyncing = true } else { schedule() }
    }

    func schedule() {
        guard connectionDraft == nil, settings?.automatic == true, !working, conflict == nil, pendingCertificate == nil else { return }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            self?.scheduled = nil
            await self?.synchronize()
        }
    }

    func synchronize(prefer side: ConflictSide? = nil) async {
        guard !working, connectionDraft == nil, var settings else { return }
        scheduled?.cancel()
        scheduled = nil
        changedWhileSyncing = false
        failed = false
        pendingCertificate = nil
        feedback = "正在同步…"
        defer {
            working = false
            if changedWhileSyncing { schedule() }
            if !hasPendingWork { onIdle?() }
        }
        do {
            // Retry a never-successful legacy connection using the new directory convention.
            if lastSync == nil, settings.directory != DAVSettings.syncDirectory(for: settings.directory) {
                settings = try configure(address: settings.directory.absoluteString, username: settings.username,
                                         password: "", automatic: settings.automatic)
            }
            working = true
            let client = try makeClient(settings)
            defer { client.session.finishTasksAndInvalidate() }
            let local = try SyncDocument(groups: model.syncSnapshot().groups, preferences: currentPreferences())
            let remote = try await client.fetch()
            let server = remote?.document ?? SyncDocument(groups: [])
            let sameConflict = conflict?.local == local && conflict?.remote == server
            let choice = sameConflict ? side : nil
            // A missing local library is a fresh device, even if it still has an old checkpoint.
            let savedCheckpoint = checkpoint
            let base = remote != nil && model.hasSavedConfiguration ? savedCheckpoint : nil
            let previousPreferences = savedCheckpoint?.preferences
            let merge = try SyncMerge(local: local, remote: server, base: base?.hashes ?? [:], previousOrder: base?.order,
                                      previousPreferences: remote == nil ? nil : previousPreferences, prefer: choice)
            if !merge.conflicts.isEmpty && choice == nil {
                conflict = SyncConflict(names: merge.conflicts, local: local, remote: server)
                throw HostsError("两端修改了同一项配置，请选择要保留的版本。")
            }
            conflict = nil
            // Check for local edits or system activation changes made while the GET was in flight.
            try model.checkSyncImport(merge.document, expected: local)
            try checkPreferences(local.preferences)
            if includePreferences, merge.document.preferences?.shortcuts != local.preferences?.shortcuts {
                try merge.document.preferences?.validateShortcuts(in: NSApp?.mainMenu)
            }
            let upload = remote == nil || merge.document != server
            if upload { try await client.put(merge.document, replacing: remote) }
            importing = true
            defer { importing = false }
            try checkPreferences(local.preferences)
            try model.importSync(merge.document, expected: local)
            if includePreferences, let preferences = merge.document.preferences, preferences != local.preferences {
                try preferences.apply(to: defaults)
                observedPreferences = preferences
                onPreferencesImported?()
            }
            let now = Date()
            let saved = SyncCheckpoint(account: settings.account, hashes: merge.document.hashes, order: merge.document.groups.map(\.id), date: now,
                                       preferences: includePreferences ? merge.document.preferences : previousPreferences)
            defaults.set(try JSONEncoder().encode(saved), forKey: Self.checkpointKey)
            lastSync = now
            feedback = !upload && merge.document.groups == local.groups && (!includePreferences || merge.document.preferences == local.preferences)
                ? "已是最新配置" : "已同步 \(merge.document.groups.count) 个分组" + (includePreferences ? "和应用设置" : "")
        } catch let certificate as DAVCertificate {
            pendingCertificate = certificate
            failed = true
            feedback = settings.certificate == nil ? "系统无法验证此服务器的证书，请核对指纹。" : "服务器证书已更换，请重新核对指纹。"
        } catch {
            failed = true
            feedback = error.localizedDescription
        }
    }
}
