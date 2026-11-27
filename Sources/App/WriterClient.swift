import Foundation
import ServiceManagement

struct ApprovalNeeded: LocalizedError {
    var errorDescription: String? { "请在「系统设置 → 通用 → 登录项与扩展」中允许 AutoHosts 的后台辅助服务，然后返回并重试。" }
}

private final class ReplyGate {
    private let lock = NSLock()
    private var callback: ((Result<Data, Error>) -> Void)?
    private var timeout: DispatchWorkItem?
    init(_ callback: @escaping (Result<Data, Error>) -> Void) { self.callback = callback }
    func armTimeout() {
        let item = DispatchWorkItem { [weak self] in
            self?.finish(.failure(HostsError("系统写入服务响应超时。请检查后台授权后重试。")))
        }
        timeout = item
        DispatchQueue.global().asyncAfter(deadline: .now() + 17, execute: item)
    }
    func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let finish = callback
        callback = nil
        timeout?.cancel()
        timeout = nil
        lock.unlock()
        finish?(result)
    }
}

enum WriterClient {
    static func retire(legacy: Bool = false) throws {
        let service = SMAppService.daemon(plistName: legacy ? Service.helperID + ".plist" : Service.plist)
        if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
    }

    static func call(request: ApplyRequest?, restore expected: String = "") async throws -> Data {
        let requirement = try Service.peerRequirement(identifier: Service.helperID)
        let service = SMAppService.daemon(plistName: Service.plist)
        if service.status == .requiresApproval { throw ApprovalNeeded() }
        if service.status != .enabled {
            let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/" + Service.plist)
            guard FileManager.default.fileExists(atPath: bundled.path) else { throw HostsError("安装包缺少写入服务，请重新安装 AutoHosts。") }
            // On a fresh installation macOS can report notFound before it creates its first BTM record.
            do { try service.register() }
            catch {
                let cause = error as NSError
                if service.status == .requiresApproval ||
                    (cause.domain == "SMAppServiceErrorDomain" && (cause.code == kSMErrorLaunchDeniedByUser || cause.code == EPERM)) {
                    throw ApprovalNeeded()
                }
                if service.status != .enabled {
                    throw HostsError("无法注册系统写入服务。\n\(cause.domain) · \(cause.code) · \(cause.localizedDescription)")
                }
            }
        }
        let status = service.status
        if status == .requiresApproval { throw ApprovalNeeded() }
        guard status == .enabled else { throw HostsError("系统写入服务尚未就绪（状态 \(status.rawValue)）。请在系统设置中查看后台项目后重试。") }
        let deadline = Date().addingTimeInterval(15)
        var operation = request
        operation?.validUntil = deadline
        let payload = try operation.map { try JSONEncoder().encode($0) }
        let connection = NSXPCConnection(machServiceName: Service.machName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HostWriting.self)
        connection.setCodeSigningRequirement(requirement)
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ReplyGate { result in
                connection.invalidate()
                continuation.resume(with: result)
            }
            gate.armTimeout()
            let disconnected = { gate.finish(.failure(HostsError("系统写入服务已断开，请重新载入后重试。"))) }
            connection.interruptionHandler = disconnected
            connection.invalidationHandler = disconnected
            connection.resume()
            guard let writer = connection.remoteObjectProxyWithErrorHandler({ gate.finish(.failure($0)) }) as? HostWriting else {
                disconnected()
                return
            }
            let reply: (Data?, String?) -> Void = { data, error in
                if let data { gate.finish(.success(data)) }
                else { gate.finish(.failure(HostsError(error ?? "系统写入失败。"))) }
            }
            if let payload { writer.apply(payload, reply: reply) }
            else { writer.restore(expected, validUntil: deadline, reply: reply) }
        }
    }
}
