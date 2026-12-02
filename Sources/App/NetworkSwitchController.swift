import Foundation
import Combine
import CoreLocation

@MainActor final class NetworkSwitchController: ObservableObject {
    private static let handledKey = "networkSwitch.handled.v1"
    private let model: AppModel
    private let defaults: UserDefaults
    private let monitor: OfficeNetworkMonitoring
    private var observing = false
    private var previewing = false
    private var timer: Task<Void, Never>?
    private var busyObserver: AnyCancellable?
    private var queued = false
    private var forceNext = false
    private var lastAttempt: String?
    private var applying = false
    var whenIdle: (() -> Void)?
    var hasPendingWork: Bool { applying || queued || timer != nil }

    @Published private(set) var preferences: NetworkPreferences
    @Published private(set) var network = OfficeNetwork()
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var status = "自动切换已关闭"
    @Published private(set) var failed = false

    static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: NetworkPreferences.defaultsKey).flatMap { try? JSONDecoder().decode(NetworkPreferences.self, from: $0) }?.enabled == true
    }

    init(model: AppModel, defaults: UserDefaults = .standard, monitor: OfficeNetworkMonitoring, resumeMenu: Bool = false) {
        self.model = model
        self.defaults = defaults
        self.monitor = monitor
        preferences = defaults.data(forKey: NetworkPreferences.defaultsKey).flatMap { try? JSONDecoder().decode(NetworkPreferences.self, from: $0) } ?? NetworkPreferences()
        if resumeMenu { lastAttempt = defaults.string(forKey: Self.handledKey) }
        monitor.changed = { [weak self] in self?.schedule() }
        busyObserver = model.$busy.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] busy in
            guard !busy, let self, self.queued else { return }
            Task { await self.drain() }
        }
    }

    func reloadRules() {
        guard let data = defaults.data(forKey: NetworkPreferences.defaultsKey),
              let saved = try? JSONDecoder().decode(NetworkPreferences.self, from: data),
              saved.rules != preferences.rules else { return }
        preferences = saved
        forgetAttempt()
        updateObservation()
    }

    func start() { updateObservation() }

    func stop() {
        timer?.cancel()
        timer = nil
        queued = false
        forceNext = false
        if observing { monitor.stop(); observing = false }
        whenIdle = nil
    }

    func preview(_ visible: Bool) {
        previewing = visible
        updateObservation()
    }
    func requestWiFiAccess() { monitor.requestWiFiAccess() }

    func enable(_ value: Bool) throws {
        var next = preferences
        next.enabled = value
        try save(next)
    }
    func upsert(_ rule: NetworkRule) throws {
        let valid = try rule.validated(alongside: preferences.rules, available: Set(model.groups.map(\.id)))
        var next = preferences
        if let index = next.rules.firstIndex(where: { $0.id == rule.id }) { next.rules[index] = valid }
        else { next.rules.append(valid) }
        try save(next)
    }
    func remove(_ id: UUID) throws {
        var next = preferences
        next.rules.removeAll { $0.id == id }
        try save(next)
    }

    private func save(_ next: NetworkPreferences) throws {
        defaults.set(try JSONEncoder().encode(next), forKey: NetworkPreferences.defaultsKey)
        preferences = next
        forgetAttempt()
        updateObservation()
    }

    private func updateObservation() {
        let needed = previewing || (preferences.enabled && !preferences.rules.isEmpty)
        if needed {
            do {
                if !observing { try monitor.start(); observing = true }
                schedule()
            } catch { showError(error) }
        } else {
            stop()
            failed = false
            status = preferences.enabled ? "请添加网络规则" : "自动切换已关闭"
        }
    }

    private func schedule() {
        guard observing else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 900_000_000) } catch { return }
            guard let self else { return }
            self.timer = nil
            self.queued = true
            await self.drain()
        }
    }

    func matchNow() async {
        if !observing { updateObservation() }
        guard observing else { return }
        timer?.cancel(); timer = nil
        queued = true; forceNext = true
        await drain()
    }

    private func forgetAttempt() {
        lastAttempt = nil
        defaults.removeObject(forKey: Self.handledKey)
    }

    private func drain() async {
        guard observing, !applying, !model.busy else { return }
        applying = true
        defer {
            applying = false
            if !hasPendingWork {
                let callback = whenIdle
                whenIdle = nil
                callback?()
            }
        }
        while queued && observing && !model.busy {
            queued = false
            let force = forceNext
            forceNext = false
            do {
                let needWiFi = previewing || preferences.rules.contains { $0.condition == .wifi }
                network = try monitor.read(includeWiFi: needWiFi)
                if previewing { authorization = monitor.locationStatus }
                guard preferences.enabled, !preferences.rules.isEmpty else {
                    status = preferences.enabled ? "请添加网络规则" : "自动切换已关闭"
                    failed = false
                    continue
                }
                switch NetworkMatch.choose(network, rules: preferences.rules) {
                case .offline: idle("当前未连接网络，保留现有分组")
                case .unidentified: idle("无法识别 Wi-Fi 名称，保留现有分组")
                case .unmatched: idle("当前网络未匹配，保留现有分组")
                case .matched(let rule):
                    var identity = network
                    if !preferences.rules.contains(where: { $0.condition == .wifi }) { identity.ssids = [] }
                    let signature = NetworkMatch.signature(rule, on: identity)
                    if lastAttempt == signature && !force {
                        if !failed {
                            status = Set(model.active.keys) == rule.groups ? "已匹配「\(rule.label)」" : "已保留此网络上的手动选择"
                        }
                        continue
                    }
                    lastAttempt = signature
                    status = "正在应用「\(rule.label)」…"
                    failed = false
                    try await model.applyNetworkGroups(rule.groups)
                    if preferences.enabled && lastAttempt == signature {
                        defaults.set(signature, forKey: Self.handledKey)
                        status = "已匹配「\(rule.label)」"
                    }
                }
            } catch { showError(error) }
        }
    }

    private func idle(_ message: String) {
        if lastAttempt != nil { forgetAttempt() }
        status = message
        failed = false
    }
    private func showError(_ error: Error) {
        status = error.localizedDescription
        failed = true
    }
}
