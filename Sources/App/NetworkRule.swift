import Foundation

enum NetworkCondition: String, Codable, CaseIterable, Identifiable {
    case wifi, gateway, other
    var id: Self { self }
    var title: String {
        switch self {
        case .wifi: return "Wi-Fi 名称"
        case .gateway: return "IPv4 网关"
        case .other: return "其他已连接网络"
        }
    }
}

struct NetworkRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var condition: NetworkCondition = .wifi
    var value = ""
    var groups: Set<UUID> = []

    var label: String { condition == .other ? condition.title : "\(condition.title) · \(value)" }

    func validated(alongside rules: [NetworkRule], available: Set<UUID>) throws -> Self {
        var result = self
        switch condition {
        case .wifi:
            guard !value.isEmpty, value.utf8.count <= 32, HostSyntax.singleLine(value) else {
                throw HostsError("请输入准确的 Wi-Fi 名称（最多 32 字节）。")
            }
        case .gateway:
            guard let ip = HostSyntax.address(value.trimmingCharacters(in: .whitespaces)),
                  !ip.contains(":") else { throw HostsError("请输入有效的 IPv4 网关地址。") }
            result.value = ip
        case .other: result.value = ""
        }
        guard !rules.contains(where: { $0.id != id && $0.condition == condition && $0.value.utf8.elementsEqual(result.value.utf8) }) else {
            throw HostsError("相同的网络条件已有规则，可直接编辑原规则。")
        }
        guard groups.isSubset(of: available) else { throw HostsError("目标分组已被删除，请重新选择。") }
        return result
    }
}

struct NetworkPreferences: Codable {
    static let defaultsKey = "networkSwitch.rules.v1"
    var enabled = false
    var rules: [NetworkRule] = []
}

struct OfficeNetwork: Equatable {
    var primary: String?
    var gateway: String?
    var ssids: [String] = []
    // At least one connected Wi-Fi interface has no readable SSID.
    var unknownWiFi = false
    var connected: Bool { primary != nil || !ssids.isEmpty }
}

enum NetworkMatch {
    case matched(NetworkRule), offline, unidentified, unmatched

    static func choose(_ net: OfficeNetwork, rules: [NetworkRule]) -> Self {
        if let rule = rules.first(where: { rule in rule.condition == .wifi && net.ssids.contains { $0.utf8.elementsEqual(rule.value.utf8) } }) { return .matched(rule) }
        if let rule = rules.first(where: { $0.condition == .gateway && $0.value == net.gateway }) { return .matched(rule) }
        guard net.connected else { return .offline }
        if net.unknownWiFi && rules.contains(where: { $0.condition == .wifi }) { return .unidentified }
        if let rule = rules.first(where: { $0.condition == .other }) { return .matched(rule) }
        return .unmatched
    }

    static func signature(_ rule: NetworkRule, on net: OfficeNetwork) -> String {
        var fields = [rule.id.uuidString, rule.condition.rawValue, rule.value] + rule.groups.map(\.uuidString).sorted()
        if rule.condition == .other { fields += [net.primary ?? "", net.gateway ?? ""] + net.ssids.sorted() }
        return digest(Data(fields.joined(separator: "\0").utf8))
    }
}
