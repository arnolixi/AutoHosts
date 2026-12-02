import SwiftUI

struct DAVSettingsView: View {
    @ObservedObject var sync: DAVSyncController
    @ViewState private var password = ""
    @ViewState private var formError = ""

    private func binding<T>(_ key: WritableKeyPath<DAVConnectionDraft, T>) -> Binding<T> {
        Binding(get: { sync.connectionForm[keyPath: key] }, set: { value in
            var form = sync.connectionForm
            form[keyPath: key] = value
            do {
                if form.credentialAccount != sync.connectionForm.credentialAccount { password = "" }
                try sync.editConnection(form)
                formError = ""
            } catch { formError = error.localizedDescription }
        })
    }

    private var passwordBinding: Binding<String> {
        Binding(get: { password }, set: { value in
            do {
                try sync.editConnection(sync.connectionForm, password: value)
                password = value
                formError = ""
            } catch { formError = error.localizedDescription }
        })
    }

    var body: some View {
        ScrollViewReader { proxy in
            form.onChange(of: sync.pendingCertificate, initial: true) { _, certificate in
                if certificate != nil && !dirty {
                    DispatchQueue.main.async { proxy.scrollTo("certificateReview", anchor: .bottom) }
                }
            }.onChange(of: sync.connectionDraft == nil) { _, saved in
                if saved { password = "" }
            }
        }
    }

    private var form: some View {
        Form {
            Section {
                TextField("目录地址", text: binding(\.address), prompt: Text("https://dav.example.com/webdav/"))
                TextField("用户名", text: binding(\.username), prompt: Text("匿名访问可留空"))
                SecureField(
                    "密码",
                    text: passwordBinding,
                    prompt: Text(sync.connectionForm.hasPassword || (sync.settings?.directory.absoluteString == sync.connectionForm.address && sync.settings?.username == sync.connectionForm.username)
                                 ? "留空沿用已保存的密码"
                                 : "应用专用密码")
                )
                .help("密码保存在本机钥匙串。")
                if sync.connectionForm.address.lowercased().hasPrefix("http://") {
                    Label("HTTP 将以明文传输分组内容和登录凭据。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("WebDAV 服务器")
            } footer: {
                Text("路径为空、/ 或 /webdav 时，首次同步会自动创建 autohosts 文件夹；仅填服务器与端口时默认使用 HTTPS。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("同步策略") {
                Toggle("打开主窗口和配置更改后自动同步", isOn: binding(\.automatic))
                Toggle(isOn: Binding(get: { sync.includePreferences }, set: sync.setIncludePreferences)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同时同步应用设置")
                        Text("包含菜单栏入口、侧栏显示、搜索快捷键与网络匹配规则。各台 Mac 独立管理自动切换开关。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !dirty, sync.pendingCertificate != nil || sync.settings?.certificate != nil {
                Section("证书信任") {
                    if let cert = sync.pendingCertificate {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(cert.server, systemImage: "exclamationmark.shield")
                                .fontWeight(.medium)
                            Text("SHA-256  " + cert.displayFingerprint)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Spacer()
                                Button("信任此证书并同步") {
                                    Task {
                                        do { try await sync.trustAndSync(cert) }
                                        catch { formError = error.localizedDescription }
                                    }
                                }.controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                        .id("certificateReview")
                    }
                    if let cert = sync.settings?.certificate {
                        HStack {
                            Label(sync.pendingCertificate == nil ? "已信任此服务器证书" : "此前保存的证书", systemImage: "lock.shield")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help(cert.server + "\nSHA-256  " + cert.sha256.uppercased())
                            Spacer()
                            Button("移除信任") {
                                do { try sync.forgetCertificate() }
                                catch { formError = error.localizedDescription }
                            }.controlSize(.small)
                        }
                    }
                }
            }

            if let conflict = sync.conflict, !dirty {
                Section("同步冲突") {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("冲突分组：" + conflict.names.joined(separator: "、"), systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                            .fontWeight(.medium)
                        HStack(spacing: 8) {
                            Button("采用本机版本") { Task { await sync.synchronize(prefer: .local) } }
                            Button("采用远端版本") { Task { await sync.synchronize(prefer: .remote) } }
                        }.controlSize(.small)
                    }
                }
            }

            Section {
                HStack(spacing: 8) {
                    if sync.settings != nil || dirty {
                        Button(sync.settings == nil ? "清除连接草稿" : "断开连接") {
                            do {
                                try sync.disconnect()
                                password = ""; formError = ""
                            } catch { formError = error.localizedDescription }
                        }
                    }
                    Spacer()
                    if sync.working { ProgressView().controlSize(.small) }
                    Button("立即同步") {
                        formError = ""
                        do {
                            try sync.finishConnectionEdits()
                            Task { await sync.synchronize() }
                        } catch { formError = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sync.connectionForm.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if dirty && formError.isEmpty {
                    Text("连接草稿已自动保存，离开此页时启用有效配置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !formError.isEmpty || !sync.feedback.isEmpty {
                    Text(formError.isEmpty ? sync.feedback : formError)
                        .foregroundStyle(!formError.isEmpty || sync.failed ? Color.orange : .secondary)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let date = sync.lastSync {
                    Text("上次成功同步：\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(sync.working)
    }

    private var dirty: Bool { sync.connectionDraft != nil }
}
