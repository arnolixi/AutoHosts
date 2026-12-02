import AppKit
import SwiftUI

struct UpdateRepository: Equatable {
    static let official = "arnolixi/AutoHosts"
    let name: String

    init(_ input: String) throws {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = Self.official }
        if value.hasPrefix("https://github.com/") { value.removeFirst("https://github.com/".count) }
        if value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        let parts = value.components(separatedBy: "/")
        guard parts.count == 2, parts[0].count <= 39, parts[1].count <= 100,
              parts[0].range(of: #"^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$"#, options: .regularExpression) != nil,
              parts[1].range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              parts[1] != ".", parts[1] != "..", !value.contains(where: { $0.isWhitespace }) else {
            throw HostsError("请输入 owner/repo 或完整的 GitHub 仓库 HTTPS 地址。")
        }
        name = value
    }

    var feed: URL { URL(string: "https://github.com/" + name + "/releases/latest/download/update.json")! }
    func archive(_ release: UpdateRelease) -> URL {
        URL(string: "https://github.com/" + name + "/releases/download/v" + release.version + "/" + release.archive)!
    }
}

private final class UpdateTransport: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let limit: Int
    init(limit: Int) { self.limit = limit }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let url = request.url, host = url?.host?.lowercased() ?? ""
        let allowed = host == "github.com" || host.hasSuffix(".githubusercontent.com")
        completionHandler(url?.scheme == "https" && allowed && url?.user == nil && url?.password == nil ? request : nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
    }

    static func file(_ url: URL, limit: Int) async throws -> URL {
        let policy = UpdateTransport(limit: limit)
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: policy, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (temp, response) = try await session.download(from: url, delegate: policy)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw HostsError("无法读取更新仓库（HTTP " + String(status) + "）。请确认仓库公开且已发布更新文件。")
        }
        guard let bytes = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes <= limit else {
            throw HostsError("更新文件超过大小限制。")
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: temp, to: copy)
        return copy
    }
}

@MainActor final class AppUpdates: NSObject, ObservableObject {
    @Published private(set) var source: UpdateRepository
    @Published private(set) var automatic: Bool
    @Published private(set) var status = ""
    @Published private(set) var isBusy = false
    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var prepared: UUID?
    private var exitSignal: FileHandle?
    var prepareToInstall: (() throws -> Void)?

    override init() {
        source = (try? UpdateRepository(UserDefaults.standard.string(forKey: "updates.repository") ?? "")) ?? (try! UpdateRepository(""))
        automatic = UserDefaults.standard.bool(forKey: "updates.automatic")
        super.init()
        status = defaults.string(forKey: "updates.lastError") ?? ""
    }

    func startIfEnabled() {
        timer?.invalidate()
        timer = nil
        guard automatic else { return }
        let last = defaults.object(forKey: "updates.lastCheck") as? Date ?? .distantPast
        timer = Timer.scheduledTimer(withTimeInterval: max(1, min(86400, last.timeIntervalSinceNow + 86400)), repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.automatic else { return }
                self.defaults.set(Date(), forKey: "updates.lastCheck")
                await self.inspect(manual: false)
                self.startIfEnabled()
            }
        }
    }

    func save(_ text: String, automatic enabled: Bool) throws {
        let next = try UpdateRepository(text)
        guard next == source || !isBusy else { throw HostsError("请在本次更新完成后切换仓库。") }
        if next != source {
            discardPrepared()
            status = ""
            defaults.removeObject(forKey: "updates.lastCheck")
        }
        source = next
        automatic = enabled
        defaults.set(next.name, forKey: "updates.repository")
        defaults.set(enabled, forKey: "updates.automatic")
        startIfEnabled()
    }

    @objc func check() {
        Task { await inspect(manual: true) }
    }

    private func inspect(manual: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { if exitSignal == nil { isBusy = false } }
        do {
            if let prepared { if manual { try handOff(prepared) }; return }
            status = "正在检查更新…"
            let file = try await UpdateTransport.file(source.feed, limit: 32_768)
            defer { try? FileManager.default.removeItem(at: file) }
            let manifest = try Data(contentsOf: file)
            let info = Bundle.main.infoDictionary ?? [:]
            let release = try UpdateRelease.verify(manifest, info: info)
            defaults.set(Date(), forKey: "updates.lastCheck")
            defaults.removeObject(forKey: "updates.lastError")
            guard try release.isNewer(than: info) else {
                status = "当前已是最新版本"
                if manual { let alert = NSAlert(); alert.messageText = status; alert.runModal() }
                return
            }
            try release.checkOS()
            status = "发现 AutoHosts " + release.version
            let alert = NSAlert()
            alert.messageText = status
            alert.informativeText = "从 " + source.name + " 下载并校验更新。安装时会保存当前草稿并重新打开 AutoHosts。"
            alert.addButton(withTitle: "下载并安装"); alert.addButton(withTitle: "稍后")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            status = "正在下载 " + release.version + "…"
            let zip = try await UpdateTransport.file(source.archive(release), limit: release.bytes)
            defer { try? FileManager.default.removeItem(at: zip) }
            let id = UUID(), target = Bundle.main.bundleURL
            status = "正在校验并准备安装…"
            try await Task.detached(priority: .utility) {
                try UpdatePackage.prepare(zip: zip, manifest: manifest, id: id, app: target, info: info)
            }.value
            prepared = id
            try handOff(id)
        } catch {
            status = error.localizedDescription
            if manual || prepared != nil { NSAlert(error: error).runModal() }
        }
    }

    private func handOff(_ id: UUID) throws {
        try prepareToInstall?()
        guard let executable = Bundle.main.executableURL else { throw HostsError("找不到当前应用。") }
        let process = Process(), signal = Pipe()
        process.executableURL = executable
        process.arguments = ["--finish-update", id.uuidString, String(getpid())]
        process.standardInput = signal
        try process.run()
        try? signal.fileHandleForReading.close()
        exitSignal = signal.fileHandleForWriting
        NSApp.terminate(nil)
    }

    func cancelledQuit() {
        guard let exitSignal else { return }
        try? exitSignal.close()
        self.exitSignal = nil
        isBusy = false
        status = "更新已准备好，完成编辑后点“检查更新…”继续安装。"
    }

    func willQuit() {
        if let exitSignal {
            try? exitSignal.write(contentsOf: Data([1]))
            try? exitSignal.close()
        } else { discardPrepared() }
    }

    private func discardPrepared() {
        if let prepared { try? FileManager.default.removeItem(at: UpdatePackage.stage(prepared, for: Bundle.main.bundleURL)) }
        prepared = nil
    }
}

struct UpdateSettingsView: View {
    @ObservedObject var updates: AppUpdates
    @ViewState private var repository: String
    @ViewState private var automatic: Bool
    @ViewState private var feedback = ""

    init(updates: AppUpdates) {
        self.updates = updates
        _repository = ViewState(initialValue: updates.source.name)
        _automatic = ViewState(initialValue: updates.automatic)
    }

    private var currentVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    private var hasUnsavedChanges: Bool {
        repository.trimmingCharacters(in: .whitespacesAndNewlines) != updates.source.name || automatic != updates.automatic
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AutoHosts")
                            .fontWeight(.semibold)
                        Text("当前版本 " + currentVersion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if updates.isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Button("检查更新…") { apply(check: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(updates.isBusy)
                }
                if !feedback.isEmpty || !updates.status.isEmpty {
                    Text(feedback.isEmpty ? updates.status : feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("更新源设置") {
                Toggle("每天自动检查更新", isOn: $automatic)
                LabeledContent("更新仓库") {
                    HStack(spacing: 6) {
                        TextField(UpdateRepository.official, text: $repository)
                            .labelsHidden()
                        if repository != UpdateRepository.official {
                            Button("默认") { repository = UpdateRepository.official }
                                .controlSize(.small)
                        }
                        Button("保存") { apply(check: false) }
                            .controlSize(.small)
                            .disabled(!hasUnsavedChanges || updates.isBusy)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    private func apply(check: Bool) {
        do {
            try updates.save(repository, automatic: automatic)
            repository = updates.source.name
            feedback = check ? "" : "更新设置已保存"
            if check { updates.check() }
        } catch { feedback = error.localizedDescription }
    }
}
