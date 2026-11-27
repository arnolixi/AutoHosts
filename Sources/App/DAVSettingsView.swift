import SwiftUI

struct DAVSettingsView: View {
    @ObservedObject var sync: DAVSyncController
    @ViewState private var address: String
    @ViewState private var username: String
    @ViewState private var password = ""
    @ViewState private var automatic: Bool
    @ViewState private var formError = ""

    init(sync: DAVSyncController) {
        self.sync = sync
        _address = ViewState(initialValue: sync.settings?.directory.absoluteString ?? "")
        _username = ViewState(initialValue: sync.settings?.username ?? "")
        _automatic = ViewState(initialValue: sync.settings?.automatic ?? false)
    }

    var body: some View {
        ScrollViewReader { proxy in
            form.onChange(of: sync.pendingCertificate, initial: true) { _, certificate in
                if certificate != nil && !dirty {
                    DispatchQueue.main.async { proxy.scrollTo("certificateReview", anchor: .bottom) }
                }
            }.onChange(of: sync.settings?.directory) { old, new in
                if address == old?.absoluteString, let new { address = new.absoluteString }
            }
        }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("WebDAV").font(.headline)
                    Text("同步分组和草稿").font(.callout).foregroundStyle(.secondary)
                }
                Grid(alignment: .leading, horizontalSpacing: 9, verticalSpacing: 6) {
                    GridRow { Text("目录地址"); TextField("https://dav.example.com/webdav/", text: $address) }
                    GridRow { Text("用户名"); TextField("匿名访问可留空", text: $username) }
                    GridRow { Text("密码"); SecureField(sync.settings?.directory.absoluteString == address && sync.settings?.username == username ? "留空沿用已保存的密码" : "应用专用密码", text: $password).help("密码保存在本机钥匙串。") }
                }.textFieldStyle(.roundedBorder)
                Text("路径为空、/ 或 /webdav 时，首次同步会在该处创建 autohosts 文件夹。只填服务器和端口时使用 HTTPS。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if address.lowercased().hasPrefix("http://") {
                    Text("HTTP 将以明文传输分组内容和登录凭据。").font(.caption).foregroundStyle(.orange)
                }
                Toggle("打开主窗口和修改分组后自动同步", isOn: $automatic)
                Divider()
                HStack {
                    if sync.settings != nil {
                        Button("断开连接") {
                            do {
                                try sync.disconnect()
                                address = ""; username = ""; password = ""; automatic = false; formError = ""
                            } catch { formError = error.localizedDescription }
                        }
                    }
                    Spacer()
                    if sync.working { ProgressView().controlSize(.small) }
                    Button(sync.settings == nil || dirty ? "保存并同步" : "立即同步") {
                        formError = ""
                        do {
                            try sync.configure(address: address, username: username, password: password, automatic: automatic)
                            address = sync.settings?.directory.absoluteString ?? address
                            username = sync.settings?.username ?? username
                            password = ""
                            Task { await sync.synchronize() }
                        } catch { formError = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !formError.isEmpty || !sync.feedback.isEmpty {
                    Text(formError.isEmpty ? sync.feedback : formError)
                        .foregroundStyle(!formError.isEmpty || sync.failed ? Color.orange : .secondary)
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if !dirty, let cert = sync.pendingCertificate {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(cert.server).fontWeight(.medium)
                        Text("SHA-256  " + cert.displayFingerprint)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("信任此证书并同步") {
                            Task {
                                do { try await sync.trustAndSync(cert) }
                                catch { formError = error.localizedDescription }
                            }
                        }
                    }.id("certificateReview")
                }
                if !dirty, let cert = sync.settings?.certificate {
                    HStack {
                        Label(sync.pendingCertificate == nil ? "已信任此服务器证书" : "此前保存的证书", systemImage: "lock").font(.caption)
                            .help(cert.server + "\nSHA-256  " + cert.sha256.uppercased())
                        Spacer()
                        Button("移除信任") {
                            do { try sync.forgetCertificate() }
                            catch { formError = error.localizedDescription }
                        }.controlSize(.small)
                    }
                }
                if let conflict = sync.conflict, !dirty {
                    Text(conflict.names.joined(separator: "、")).fontWeight(.medium)
                    HStack {
                        Button("冲突分组采用本机版本") { Task { await sync.synchronize(prefer: .local) } }
                        Button("冲突分组采用远端版本") { Task { await sync.synchronize(prefer: .remote) } }
                    }.controlSize(.small)
                }
                if let date = sync.lastSync {
                    Text("上次成功同步　\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(14).disabled(sync.working)
        }
    }

    private var dirty: Bool {
        guard let settings = sync.settings else { return true }
        return settings.directory.absoluteString != address || username != settings.username ||
            automatic != settings.automatic || !password.isEmpty
    }
}
