import AppKit
import CoreLocation
import CoreWLAN
import SystemConfiguration

@MainActor protocol OfficeNetworkMonitoring: AnyObject {
    var changed: (() -> Void)? { get set }
    var locationStatus: CLAuthorizationStatus { get }
    func start() throws
    func stop()
    func read(includeWiFi: Bool) throws -> OfficeNetwork
    func requestWiFiAccess()
}

private final class NetworkChangeRelay {
    weak var monitor: OfficeNetworkMonitor?
    init(_ monitor: OfficeNetworkMonitor) { self.monitor = monitor }
}

@MainActor final class OfficeNetworkMonitor: NSObject, OfficeNetworkMonitoring, CLLocationManagerDelegate {
    var changed: (() -> Void)?
    private var store: SCDynamicStore?
    private var wake: NSObjectProtocol?
    private var location: CLLocationManager?
    private let ipv4 = "State:/Network/Global/IPv4"
    private let ipv6 = "State:/Network/Global/IPv6"

    private func locationManager() -> CLLocationManager {
        if let location { return location }
        let manager = CLLocationManager()
        location = manager
        manager.delegate = self
        return manager
    }
    var locationStatus: CLAuthorizationStatus { locationManager().authorizationStatus }
    func requestWiFiAccess() { locationManager().requestWhenInUseAuthorization() }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.changed?() }
    }

    func start() throws {
        guard store == nil else { return }
        let relay = NetworkChangeRelay(self)
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(relay).toOpaque(),
            retain: { raw in
                _ = Unmanaged<NetworkChangeRelay>.fromOpaque(raw).retain()
                return raw
            }, release: { raw in
                Unmanaged<NetworkChangeRelay>.fromOpaque(raw).release()
            }, copyDescription: nil)
        defer { withExtendedLifetime(relay) {} }
        // The store calls back on the main queue. Only the event keys are observed;
        // SSIDs are read through CoreWLAN after macOS grants location access.
        guard let db = SCDynamicStoreCreate(nil, "AutoHosts network changes" as CFString, { _, _, info in
            guard let info else { return }
            let relay = Unmanaged<NetworkChangeRelay>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { relay.monitor?.changed?() }
        }, &context),
              SCDynamicStoreSetNotificationKeys(db, [ipv4, ipv6] as CFArray,
                  ["State:/Network/Interface/[^/]+/(AirPort|Link|IPv4|IPv6)"] as CFArray),
              SCDynamicStoreSetDispatchQueue(db, .main) else { throw HostsError("无法订阅 macOS 网络变化，请点击重新匹配。") }
        store = db
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                    object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed?() }
        }
    }

    func stop() {
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
        store = nil
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        wake = nil
        location?.delegate = nil
        location = nil
    }

    func read(includeWiFi: Bool) throws -> OfficeNetwork {
        guard let store, let globals = SCDynamicStoreCopyMultiple(store, [ipv4, ipv6] as CFArray, nil) as? [String: Any] else {
            throw HostsError("无法读取当前网络状态。")
        }
        let v4 = globals[ipv4] as? [String: Any], v6 = globals[ipv6] as? [String: Any]
        let primary = (v4?["PrimaryInterface"] ?? v6?["PrimaryInterface"]) as? String
        var net = OfficeNetwork(primary: primary, gateway: v4?["Router"] as? String)
        guard includeWiFi else { return net }
        let authorized = locationStatus == .authorizedAlways
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            net.unknownWiFi = true
            return net
        }
        for interface in interfaces where SCNetworkInterfaceGetInterfaceType(interface) as String? == kSCNetworkInterfaceTypeIEEE80211 as String {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any]
            if authorized, let ssid = CWWiFiClient.shared().interface(withName: name)?.ssid(), !ssid.isEmpty {
                net.ssids.append(ssid)
            } else if primary == name || link?["Active"] as? Bool == true {
                net.unknownWiFi = true
            }
        }
        net.ssids.sort()
        return net
    }
}
