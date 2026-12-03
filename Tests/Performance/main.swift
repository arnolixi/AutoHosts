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
    let request = ApplyRequest(expected: document.version, groups: [group])
    let applied = try HostsDocument(document.render(request))
    try applied.original.write(to: hosts)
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
    let renderTime = try clock.measure {
        for _ in 0..<3 { checksum += try document.render(request).count }
    }
    let disableTime = try clock.measure {
        for _ in 0..<10 { checksum += try applied.render(ApplyRequest(expected: applied.version, groups: [])).count }
    }
    let reloadTime = clock.measure {
        for _ in 0..<5 { model.reload(); checksum += model.document!.entries.count }
    }
    let source = library.text(for: group)
    let duplicates = HostsDuplicateInput(documents: [.init(text: source), .init(text: source)])
    let duplicateTime = try clock.measure {
        for _ in 0..<3 { checksum += try duplicates.find().locationCount }
    }
    let selection = NSRange(location: document.baseText.utf16.count - 8, length: 4)
    let selectionTime = clock.measure {
        for _ in 0..<100 { checksum += document.selectedEntries(in: selection).count }
    }
    let storedGroup = model.groups[0]
    let groupTextTime = clock.measure {
        for _ in 0..<100 { checksum += model.text(for: storedGroup).utf8.count }
    }
    let saveTime = try clock.measure {
        for i in 0..<5 {
            model.edit(source + "192.0.2.3 edit-\(i).test\n", in: group.id)
            guard model.savePendingText() else { throw HostsError(model.problem ?? "保存失败") }
            checksum += model.groups[0].rules.count
        }
    }
    let invalid = "bad first line\n" + source
    let invalidTime = try clock.measure {
        for _ in 0..<5 {
            do { _ = try GroupSource.rules(invalid, previous: storedGroup.rules, applied: nil) }
            catch let issue as HostSyntax.Issue { checksum += issue.line; continue }
            throw HostsError("无效草稿未报错")
        }
    }
    let commented = (0..<10_000).map { "192.0.2.1 dup.test # 🐈 dup.test host-\($0).test\n" }.joined()
    let commentTime = try clock.measure {
        checksum += try HostsDuplicateInput(documents: [.init(text: commented)], options: .init(comments: true)).find().locationCount
    }
    print("draft-status-100: \(draftTime), base-text-100: \(textTime), parse-10: \(parseTime)")
    print("render-3: \(renderTime), disable-10: \(disableTime), reload-5: \(reloadTime), duplicates-3: \(duplicateTime)")
    print("selection-100: \(selectionTime), checksum: \(checksum)")
    print("group-text-100: \(groupTextTime), draft-save-5: \(saveTime), invalid-draft-5: \(invalidTime), comment-duplicates-1: \(commentTime)")
}
try MainActor.assumeIsolated { try benchmark() }
