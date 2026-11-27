import Foundation
import Darwin
import Darwin.membership

private final class Handler: NSObject, HostWriting, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "AutoHosts.serial-writes")
    let transaction = FileTransaction(hosts: Service.hosts, backups: URL(fileURLWithPath: "/private/var/db/local.autohosts.backups"))
    var idle: DispatchWorkItem?
    func armIdleExit() {
        idle?.cancel()
        let work = DispatchWorkItem { exit(EXIT_SUCCESS) }
        idle = work
        queue.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        var user = UUID().uuid, group = UUID().uuid, member: Int32 = 0
        guard let admin = getgrnam("admin"), mbr_uid_to_uuid(connection.effectiveUserIdentifier, &user) == 0,
              mbr_gid_to_uuid(admin.pointee.gr_gid, &group) == 0,
              mbr_check_membership(&user, &group, &member) == 0, member == 1 else { return false }
        connection.exportedInterface = NSXPCInterface(with: HostWriting.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func apply(_ payload: Data, reply: @escaping (Data?, String?) -> Void) {
        queue.async {
            defer { self.armIdleExit() }
            do {
                guard payload.count <= 24 * 1024 * 1024 else { throw HostsError("分组数据过大。") }
                let request = try JSONDecoder().decode(ApplyRequest.self, from: payload)
                reply(try self.transaction.apply(request), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }
    func restore(_ expected: String, validUntil: Date, reply: @escaping (Data?, String?) -> Void) {
        queue.async {
            defer { self.armIdleExit() }
            do { reply(try self.transaction.restore(expected: expected, validUntil: validUntil), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }
}

private let handler = Handler()
guard CommandLine.arguments.count == 2 else { exit(EX_CONFIG) }
let name = CommandLine.arguments[1]
let prefix = Service.helperID + ".r"
let suffix = name.dropFirst(prefix.count)
guard name.hasPrefix(prefix), suffix.count == 40, suffix.allSatisfy(\.isHexDigit) else { exit(EX_CONFIG) }
let listener = NSXPCListener(machServiceName: name)
do { listener.setConnectionCodeSigningRequirement(try Service.peerRequirement(identifier: Service.appID)) }
catch { exit(EXIT_FAILURE) }
listener.delegate = handler
handler.queue.async { handler.armIdleExit() }
listener.resume()
RunLoop.current.run()
