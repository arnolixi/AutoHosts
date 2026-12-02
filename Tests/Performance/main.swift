import Foundation

@MainActor func benchmark() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let hosts = directory.appendingPathComponent("hosts")
    let storage = directory.appendingPathComponent("groups.json")
    let group = Group(name: "Large", rules: (0..<10_000).map { Rule(domain: "host-\($0).example.test", ip: "192.0.2.1") })
    let base = Data(("127.0.0.1 localhost\n" + (0..<10_000).map { "192.0.2.2 base-\($0).test\n" }.joined()).utf8)
    let document = try HostsDocument(base)
    let revision = try group.revision()
    let library = EditorLibrary(library: Library(groups: [group], revisions: [revision: group]))
    try JSONEncoder().encode(library).write(to: storage)
    try document.render(ApplyRequest(expected: document.version, groups: [group])).write(to: hosts)
    let model = AppModel(storageURL: storage, hosts: hosts)
    let clock = ContinuousClock()
    var checksum = 0
    let draftTime = clock.measure {
        for _ in 0..<100 { checksum += model.hasUnappliedDraft(group) ? 1 : 0 }
    }
    let textTime = clock.measure {
        for _ in 0..<100 { checksum += model.document!.baseText.utf8.count }
    }
    let parseTime = try clock.measure {
        for _ in 0..<10 { checksum += try HostsDocument(base).entries.count }
    }
    print("draft-status-100: \(draftTime), base-text-100: \(textTime), parse-10: \(parseTime), checksum: \(checksum)")
}
try MainActor.assumeIsolated { try benchmark() }
