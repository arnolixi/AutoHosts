import Foundation
import CoreLocation

private struct CheckFailed: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
private func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw CheckFailed(message) }
}
@MainActor private func until(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
        if Date() > deadline { throw CheckFailed("等待网络规则超时") }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

@MainActor private final class FakeNetwork: OfficeNetworkMonitoring {
    var changed: (() -> Void)?
    var locationStatus: CLAuthorizationStatus = .notDetermined
    var sample = OfficeNetwork()
    var observing = false, starts = 0, reads = 0, usedWiFi = false
    func start() throws { observing = true; starts += 1 }
    func stop() { observing = false }
    func read(includeWiFi: Bool) throws -> OfficeNetwork {
        reads += 1
        usedWiFi = includeWiFi
        return sample
    }
    func requestWiFiAccess() { locationStatus = .authorizedAlways; changed?() }
}

@main private struct NetworkTests {
    static func validation() throws {
        let id = UUID(), ids: Set<UUID> = [id]
        let wifi = NetworkRule(condition: .wifi, value: "Office", groups: ids)
        let gateway = try NetworkRule(condition: .gateway, value: " 192.0.2.1 ", groups: ids).validated(alongside: [wifi], available: ids)
        let fallback = NetworkRule(condition: .other, groups: [])
        let rules = [fallback, gateway, wifi]
        func matched(_ state: OfficeNetwork) -> UUID? {
            if case .matched(let rule) = NetworkMatch.choose(state, rules: rules) { return rule.id }
            return nil
        }
        try check(matched(OfficeNetwork(primary: "en0", gateway: "192.0.2.1", ssids: ["Office"])) == wifi.id, "Wi-Fi 优先级")
        try check(matched(OfficeNetwork(primary: "en0", gateway: "192.0.2.1", unknownWiFi: true)) == gateway.id, "无定位许可仍应匹配明确的网关")
        try check(matched(OfficeNetwork(primary: "en1", gateway: "198.51.100.1")) == fallback.id, "已连接其他网络")
        try check(matched(OfficeNetwork(primary: "en0", unknownWiFi: true)) == nil, "未知 SSID 触发了默认切换")
        try check(matched(OfficeNetwork()) == nil, "断网触发了默认切换")
        try check(matched(OfficeNetwork(primary: "en0", ssids: ["office"])) == fallback.id, "SSID 未精确匹配")
        for invalid in [NetworkRule(condition: .gateway, value: "999.1.1.1", groups: ids),
                        NetworkRule(condition: .wifi, value: "Office", groups: ids),
                        NetworkRule(condition: .wifi, value: "", groups: ids),
                        NetworkRule(condition: .wifi, value: "Home", groups: [UUID()])] {
            do { _ = try invalid.validated(alongside: [wifi], available: ids); throw CheckFailed("无效规则通过校验") }
            catch is HostsError {}
        }
        print("✓ 网络条件、优先级、权限不足、离线和默认规则")
    }

    @MainActor static func transitions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hosts = dir.appendingPathComponent("hosts")
        let original = "# 本机\n127.0.0.1 localhost\n192.0.2.7 outside.test\n"
        try Data(original.utf8).write(to: hosts)
        let tx = FileTransaction(hosts: hosts, backups: dir.appendingPathComponent("backup"))
        var writes = 0, writerDelay: UInt64 = 0
        let model = AppModel(storageURL: dir.appendingPathComponent("groups.json"), hosts: hosts) { request in
            writes += 1
            if writerDelay > 0 { try await Task.sleep(nanoseconds: writerDelay) }
            return try tx.apply(request)
        }
        let suite = "AutoHosts.network-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let net = FakeNetwork()
        let switcher = NetworkSwitchController(model: model, defaults: defaults, monitor: net)
        func group(_ name: String, _ ip: String, _ host: String) throws -> Group {
            let g = Group(name: name, rules: [Rule(domain: host, ip: ip)])
            try model.saveGroup(g)
            return g
        }
        let common = try group("公共", "192.0.2.10", "common.test")
        let office = try group("办公室", "192.0.2.11", "api.test")
        let home = try group("家", "192.0.2.12", "api.test")
        let officeRule = NetworkRule(condition: .wifi, value: "Office", groups: [common.id, office.id])
        let homeRule = NetworkRule(condition: .gateway, value: "192.0.2.1", groups: [common.id, home.id])
        let atOffice = OfficeNetwork(primary: "en0", gateway: "192.0.2.254", ssids: ["Office"])
        let atHome = OfficeNetwork(primary: "en1", gateway: "192.0.2.1")

        switcher.start()
        try switcher.upsert(homeRule)
        try check(!net.observing && writes == 0, "未启用时监听或写入")
        net.sample = atHome
        try switcher.enable(true)
        await switcher.matchNow()
        try check(writes == 1 && !net.usedWiFi && Set(model.active.keys) == homeRule.groups, "纯网关规则")
        try switcher.upsert(officeRule)
        net.sample = atOffice
        net.changed?(); net.changed?(); net.changed?()
        try await until { Set(model.active.keys) == officeRule.groups && !switcher.hasPendingWork }
        try check(writes == 2, "同一次切网多次写入")
        let appliedCommon = model.active[common.id]
        model.edit("192.0.2.77 common.test", in: common.id)
        net.sample = atHome
        await switcher.matchNow()
        let current = try String(contentsOf: hosts, encoding: .utf8)
        try check(writes == 3 && model.active[common.id] == appliedCommon && model.hasDraft, "切换时擅自应用公共分组草稿")
        try check(current.contains("192.0.2.12\tapi.test") && !current.contains("192.0.2.11") && current.contains(original), "组合未一次替换或原有 hosts 被改动")
        print("✓ 订阅去抖、Wi-Fi 与网关切换、保留公共分组的生效版本")

        model.toggle(home)
        try await until { !model.busy && Set(model.active.keys) == [common.id] }
        let afterManual = writes, readCount = net.reads
        net.changed?()
        try await until { net.reads > readCount && !switcher.hasPendingWork }
        try check(writes == afterManual, "同一网络覆盖了手动选择")
        let handoffNet = FakeNetwork()
        handoffNet.sample = atHome
        let handoff = NetworkSwitchController(model: model, defaults: defaults, monitor: handoffNet, resumeMenu: true)
        handoff.start()
        try await until { handoffNet.reads > 0 && !handoff.hasPendingWork }
        try check(writes == afterManual, "菜单栏接管覆盖了手动选择")
        handoffNet.changed = nil
        await switcher.matchNow()
        try check(Set(model.active.keys) == homeRule.groups, "主动重新匹配未生效")
        net.sample = OfficeNetwork()
        await switcher.matchNow()
        try check(Set(model.active.keys) == homeRule.groups, "断网清空了分组")
        net.sample = OfficeNetwork(primary: "en1", gateway: "203.0.113.1")
        await switcher.matchNow()
        try check(Set(model.active.keys) == homeRule.groups, "未知网络没有保留当前配置")
        print("✓ 手动选择、菜单栏接管、断网及未匹配网络")

        let fallback = NetworkRule(condition: .other, groups: [])
        try switcher.upsert(fallback)
        net.sample.unknownWiFi = true
        await switcher.matchNow()
        try check(Set(model.active.keys) == homeRule.groups, "无法识别 SSID 时错误停用了分组")
        net.sample.unknownWiFi = false
        await switcher.matchNow()
        try check(model.active.isEmpty && (try Data(contentsOf: hosts)) == Data(original.utf8), "明确设置的兜底未还原系统原文")
        // Clear a candidate's draft into an invalid mapping. A failed transition must not partially enable the other group.
        model.edit("bad-address api.test", in: office.id)
        let before = writes
        net.sample = atOffice
        await switcher.matchNow()
        try check(switcher.failed && writes == before && model.active.isEmpty, "无效草稿未阻止整个切换")
        model.edit("192.0.2.10 common.test", in: office.id)
        await switcher.matchNow()
        try check(!switcher.failed && writes > before && Set(model.active.keys) == officeRule.groups, "重复域名不应阻止切换")
        model.edit("192.0.2.11 api.test", in: office.id)
        try await model.saveGroupToSystem(office.id)
        await switcher.matchNow()
        try check(!switcher.failed && Set(model.active.keys) == officeRule.groups, "修复草稿后重试失败")
        try model.delete(home)
        net.sample = atHome
        let ok = try Data(contentsOf: hosts)
        await switcher.matchNow()
        try check(switcher.failed && (try Data(contentsOf: hosts)) == ok, "缺失目标分组导致配置被清空")
        print("✓ 兜底、缺失分组、无效草稿、冲突与失败后重试")

        // A second network arrives while the first helper call is still running.
        net.sample = OfficeNetwork(primary: "en1", gateway: "203.0.113.1")
        writerDelay = 220_000_000
        let first = Task { await switcher.matchNow() }
        try await until { model.busy }
        net.sample = atOffice
        await switcher.matchNow()
        await first.value
        try await until { !model.busy && Set(model.active.keys) == officeRule.groups }
        try switcher.enable(false)
        try check(!net.observing && !NetworkSwitchController.enabled(in: defaults), "关闭后监听未释放")
        let final = writes
        net.sample = atHome
        switcher.preview(true)
        await switcher.matchNow()
        try check(writes == final, "只查看网络状态触发了写入")
        switcher.preview(false)
        try check(!net.observing, "退出设置后仍监听")
        print("✓ 切网与进行中的写入串行，连续变化最终采用最新网络")
    }

    static func main() async {
        do { try validation(); try await transitions() }
        catch { fputs("网络规则测试失败：\(error.localizedDescription)\n", stderr); exit(1) }
    }
}
