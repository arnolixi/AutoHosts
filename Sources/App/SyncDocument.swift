import Foundation

struct SyncedGroup: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    let text: String

    var fingerprint: String {
        // NUL is excluded from names, making this separator unambiguous.
        digest(Data((name + "\0" + text).utf8))
    }
}

struct SyncDocument: Codable, Equatable {
    static let byteLimit = 16 * 1024 * 1024
    let version: Int
    var groups: [SyncedGroup]
    let preferences: SyncedPreferences?

    init(groups: [SyncedGroup], preferences: SyncedPreferences? = nil) {
        self.groups = groups
        self.preferences = preferences
        version = preferences == nil ? 1 : 2
    }
    var hashes: [String: String] {
        Dictionary(uniqueKeysWithValues: groups.map { ($0.id.uuidString, $0.fingerprint) })
    }
    func validate() throws {
        guard version == (preferences == nil ? 1 : 2) else { throw HostsError("此配置文件的版本不受支持。") }
        try preferences?.validate()
        var ids = Set<UUID>(), names = Set<String>()
        for group in groups {
            guard ids.insert(group.id).inserted, names.insert(group.name).inserted,
                  !group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  HostSyntax.singleLine(group.name), group.name.utf8.count <= 256 else {
                throw HostsError("同步文件包含重复分组或无效名称。")
            }
        }
    }
    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.byteLimit else { throw HostsError("同步文件超过 16 MiB。") }
        return bytes
    }
}

enum ConflictSide { case local, remote }

struct SyncMerge {
    let document: SyncDocument
    let conflicts: [String]

    init(local: SyncDocument, remote: SyncDocument, base: [String: String],
         previousOrder: [UUID]? = nil, previousPreferences: SyncedPreferences? = nil, prefer: ConflictSide? = nil) throws {
        try local.validate()
        try remote.validate()
        let left = Dictionary(uniqueKeysWithValues: local.groups.map { ($0.id, $0) })
        let right = Dictionary(uniqueKeysWithValues: remote.groups.map { ($0.id, $0) })
        var merged: [SyncedGroup] = [], conflicts: [String] = [], names = Set<String>()
        let localOrder = local.groups.map(\.id), remoteOrder = remote.groups.map(\.id)
        var localFirst = false
        if let previousOrder {
            let shared = Set(left.keys).intersection(right.keys)
            let baseShared = previousOrder.filter(shared.contains)
            let localShared = localOrder.filter(shared.contains), remoteShared = remoteOrder.filter(shared.contains)
            if localShared != remoteShared && localShared != baseShared {
                if remoteShared == baseShared { localFirst = true }
                else {
                    conflicts.append("分组顺序")
                    localFirst = prefer != .remote
                }
            }
        }
        let order = localFirst ? localOrder + remoteOrder.filter { left[$0] == nil }
                               : remoteOrder + localOrder.filter { right[$0] == nil }
        for id in order {
            let l = left[id], r = right[id], old = base[id.uuidString]
            let chosen: SyncedGroup?
            if l == r { chosen = l }
            else if l?.fingerprint == old { chosen = r }
            else if r?.fingerprint == old { chosen = l }
            else {
                conflicts.append((l ?? r)!.name)
                chosen = prefer == .remote ? r : l
            }
            if var group = chosen {
                let original = group.name
                var suffix = 2
                while !names.insert(group.name).inserted {
                    let tail = " (\(suffix))"
                    var prefix = original
                    while prefix.utf8.count + tail.utf8.count > 256 { prefix.removeLast() }
                    group.name = prefix + tail
                    suffix += 1
                }
                merged.append(group)
            }
        }
        var preferences = local.preferences ?? remote.preferences
        if let l = local.preferences, let r = remote.preferences {
            preferences = l.merged(with: r, base: previousPreferences ?? SyncedPreferences(), prefer: prefer, conflicts: &conflicts)
        }
        document = SyncDocument(groups: merged, preferences: preferences)
        self.conflicts = conflicts
    }
}
