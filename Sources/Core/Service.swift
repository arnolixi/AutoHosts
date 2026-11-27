import Foundation

enum Service {
    static let appID = "local.autohosts.app"
    static let helperID = "local.autohosts.writer"
    static let machName = Bundle.main.object(forInfoDictionaryKey: "AutoHostsMachService") as? String ?? helperID
    static let plist = machName + ".plist"
    static let hosts = URL(fileURLWithPath: "/private/etc/hosts")
    static func peerRequirement(identifier: String) throws -> String {
        #if AUTOHOSTS_SIGNED_BUILD
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(BuildSigner.fingerprint)\""
        #else
        throw HostsError("启用系统写入需要本地代码签名。请使用安装 AutoHosts.command 安装签名版本。")
        #endif
    }
}

@objc(AHHostWriting) protocol HostWriting {
    func apply(_ payload: Data, reply: @escaping (Data?, String?) -> Void)
    func restore(_ expected: String, validUntil: Date, reply: @escaping (Data?, String?) -> Void)
}
