import AppKit
import Sparkle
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

    var feed: String { "https://github.com/" + name + "/releases/latest/download/appcast.xml" }

    func accepts(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host?.lowercased() == "github.com", c.port == nil,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return false }
        let prefix = "/" + name.lowercased() + "/releases/download/"
        guard c.percentEncodedPath.lowercased().hasPrefix(prefix) else { return false }
        let path = c.percentEncodedPath.dropFirst(prefix.count).components(separatedBy: "/")
        guard path.count == 2, path[0].range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return false }
        return path[1] == "AutoHosts-" + path[0].dropFirst() + "-macOS-universal.zip"
    }
}

@MainActor final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    private static let sourceKey = "updates.repository"
    @Published private(set) var source: UpdateRepository
    @Published private(set) var automatic: Bool
    @Published private(set) var error = ""
    private var controller: SPUStandardUpdaterController?
    private var install: (() -> Void)?
    var prepareToInstall: (() throws -> Void)?
    var isBusy: Bool { install != nil || controller?.updater.sessionInProgress == true }

    override init() {
        let defaults = UserDefaults.standard
        source = (try? UpdateRepository(defaults.string(forKey: Self.sourceKey) ?? "")) ?? (try! UpdateRepository(UpdateRepository.official))
        automatic = defaults.bool(forKey: "SUEnableAutomaticChecks")
        super.init()
    }

    private func start() throws -> SPUStandardUpdaterController {
        if let controller { return controller }
        let created = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        try created.updater.start()
        controller = created
        return created
    }

    func startIfEnabled() {
        guard automatic else { return }
        do { _ = try start() } catch { self.error = error.localizedDescription }
    }

    func save(_ text: String, automatic enabled: Bool) throws {
        let next = try UpdateRepository(text)
        guard next == source || !isBusy else { throw HostsError("更新正在进行。请完成或取消后再切换仓库。") }
        let changed = next != source
        source = next
        UserDefaults.standard.set(next.name, forKey: Self.sourceKey)
        let updater = try start().updater
        updater.automaticallyChecksForUpdates = enabled
        automatic = enabled
        if changed { updater.resetUpdateCycleAfterShortDelay() }
        error = ""
    }

    @objc func check() {
        error = ""
        if let resume = install {
            do {
                try prepareToInstall?()
                install = nil
                resume()
            } catch { NSAlert(error: error).runModal() }
            return
        }
        do { try start().checkForUpdates(nil) }
        catch { self.error = error.localizedDescription; NSAlert(error: error).runModal() }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { source.feed }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        let publisher = try UpdateRepository(UpdateRepository.official)
        guard let url = item.fileURL, source.accepts(url) || publisher.accepts(url) else {
            throw HostsError("更新包地址不属于已设置的仓库或官方发布仓库。")
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        install = installHandler
        DispatchQueue.main.async { self.check() }
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { install = nil }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        // The old bundle still contains the plist needed to retire a versioned daemon.
        if let next = item.propertiesDictionary["autohosts:writer"] as? String, next != Service.machName {
            try? WriterClient.retire()
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("更新仓库")
                TextField(UpdateRepository.official, text: $repository)
                Button("恢复默认") { repository = UpdateRepository.official }
            }
            Toggle("每天自动检查更新", isOn: $automatic)
            HStack {
                Text("当前版本 " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("保存") { apply(check: false) }
                Button("检查更新…") { apply(check: true) }.buttonStyle(.borderedProminent)
            }
            if !feedback.isEmpty || !updates.error.isEmpty {
                Text(updates.error.isEmpty ? feedback : updates.error).font(.caption).textSelection(.enabled)
            }
        }.padding(14)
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
