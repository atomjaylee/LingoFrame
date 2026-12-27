import AppKit
import DesignSystem
import MediaServerKit
import SwiftUI

/// 当前唯一连接类型是 Emby，直接进入登录表单。保留原先的线路粘贴识别和完整地址拆分。
struct AddServerDialog: View {
    @Binding var isPresented: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.46).ignoresSafeArea()
            EmbyConnectForm { isPresented = false }
                .frame(width: 516)
                .background(Pixon.panel, in: RoundedRectangle(cornerRadius: 19))
                .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Pixon.line))
                .shadow(color: .black.opacity(0.45), radius: 31, y: 14)
        }
        .accessibilityAddTraits(.isModal)
    }
}

private struct EmbyConnectForm: View {
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse

    @State private var pasted = ""
    @State private var host = ""
    @State private var port = ""
    @State private var path = ""
    @State private var https = false
    @State private var username = ""
    @State private var password = ""
    @State private var showsPassword = false
    @State private var probed: (url: URL, info: ServerInfo)?
    @State private var probedAddress: String?
    @State private var isBusy = false
    @State private var message: (text: String, isError: Bool, address: String)?
    @FocusState private var focus: Field?

    private enum Field { case pasted, source, host, port, path, username, password }

    private var address: String {
        var a = (https ? "https://" : "http://") + host.trimmingCharacters(in: .whitespaces)
        if !port.isEmpty { a += ":" + port.trimmingCharacters(in: .whitespaces) }
        let p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if !p.isEmpty { a += "/" + p }
        return a
    }

    @State private var sourceName = ""
    @State private var smart = false
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 39, height: 39)
                Text(browse.reconnectingID == nil ? "连接 Emby" : "重新登录 Emby").font(.system(size: 21, weight: .semibold))
                Spacer()
                IconAction("xmark", "关闭", size: 14, action: cancel)
            }
            DisclosureGroup("粘贴线路信息自动识别", isExpanded: $smart) {
                ZStack(alignment: .bottomTrailing) {
                    TextEditor(text: $pasted)
                        .font(.system(size: 14))
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .focused($focus, equals: .pasted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 8)
                        .overlay(alignment: .topLeading) {
                            if pasted.isEmpty {
                                Text("粘贴包含链接、用户名和密码的线路信息").font(.system(size: 14)).foregroundStyle(.tertiary)
                                    .padding(.horizontal, 11).padding(.vertical, 8).allowsHitTesting(false)
                            }
                        }
                    Button(pasted.isEmpty ? "粘贴并识别" : "识别") {
                        if pasted.isEmpty { pasted = NSPasteboard.general.string(forType: .string) ?? "" }
                        recognize()
                    }
                    .buttonStyle(ClickablePlainButtonStyle())
                    .font(.system(size: 13, weight: .bold))
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(Pixon.hover, in: Capsule())
                    .padding(10)
                }
                .frame(height: 65)
                .fieldChrome()
                .overlay { if focus == .pasted { RoundedRectangle(cornerRadius: 7).strokeBorder(Pixon.accent) } }
            }.foregroundStyle(Pixon.muted).disabled(isBusy)
            VStack(spacing: 0) {
                field("来源名称", active: focus == .source) {
                    TextField(probed?.info.serverName ?? "使用服务器名称", text: $sourceName).focused($focus, equals: .source)
                }
                Divider()
                field("服务器地址", active: focus == .host || focus == .port) {
                    TextField("域名或 IP，粘贴完整网址可自动拆分", text: $host).focused($focus, equals: .host)
                        .onChange(of: host) { splitIfURL() }
                    Text(":").foregroundStyle(Pixon.muted)
                    TextField("端口", text: $port).focused($focus, equals: .port).frame(width: 50)
                }
                Divider()
                field("连接方式", active: focus == .path) {
                    Toggle("HTTPS", isOn: $https).toggleStyle(.switch).tint(Pixon.accent).controlSize(.small)
                    Spacer()
                    Text("/").foregroundStyle(Pixon.muted)
                    TextField("路径（可选）", text: $path).focused($focus, equals: .path).frame(width: 124)
                }
                Divider()
                field("账号", active: focus == .username) {
                    TextField("用户名", text: $username).textContentType(.username)
                        .focused($focus, equals: .username).onSubmit { focus = .password }
                }
                Divider()
                field("密码", active: focus == .password) {
                    Group {
                        if showsPassword { TextField("密码（可以为空）", text: $password) }
                        else { SecureField("密码（可以为空）", text: $password) }
                    }.textContentType(.password).focused($focus, equals: .password)
                        .onSubmit { if ready { save() } else { test() } }
                    IconAction(showsPassword ? "eye.slash" : "eye", showsPassword ? "隐藏密码" : "显示密码",
                               diameter: 25, size: 14) { showsPassword.toggle() }
                }
            }
            .padding(.horizontal, 15)
            .background(Pixon.control, in: RoundedRectangle(cornerRadius: 12))
            .disabled(isBusy)
            HStack(spacing: 7) {
                if isBusy {
                    ProgressView().controlSize(.small)
                    Text(ready ? "正在连接…" : "正在检查服务器…")
                } else if let message {
                    Image(systemName: message.isError ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(message.isError ? Color.red : Pixon.online)
                    Text(ready && username.isEmpty && !message.isError
                         ? "已连上服务器，请填写账号后登录。" : message.text)
                        .lineLimit(2)
                } else { Text("检查连接后，使用 Emby 账号登录。") }
            }.font(.system(size: 13)).foregroundStyle(Pixon.muted).frame(minHeight: 24)
            HStack(spacing: 11) {
                Spacer()
                Button("取消", action: cancel).buttonStyle(PixonButton()).keyboardShortcut(.cancelAction)
                let submit = browse.reconnectingID == nil ? "登录并添加" : "重新登录"
                Button {
                    if ready { save() } else { test() }
                } label: {
                    Text(ready ? submit : (message?.isError == true ? "重试" : "检查连接"))
                        .frame(minWidth: 70)
                }
                .buttonStyle(PixonButton(.selected))
                .keyboardShortcut(.defaultAction)
                .disabled(host.isEmpty || isBusy || (ready && username.isEmpty))
            }
        }
        .padding(23)
        .onAppear {
            // 新增始终从空表单开始，只有明确选择重新登录时才回填对应服务器。
            if let account = model.server(browse.reconnectingID)?.account {
                let url = account.serverURL
                host = url.host() ?? ""
                port = url.port.map(String.init) ?? ""
                path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                https = url.scheme == "https"
                username = account.userName
                sourceName = account.serverName ?? ""
            }
        }
        .task(id: ready) {
            // 窗口启用输入框后再定位，不能在检查中的禁用状态下移动焦点。
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            guard focus == nil || ready else { return }
            focus = host.isEmpty ? .host : (username.isEmpty ? .username : .password)
        }
        .onChange(of: address) { if message?.address != address { message = nil } }
        .onDisappear { operation?.cancel() }
    }

    private var ready: Bool { probed != nil && probedAddress == address }

    private func cancel() {
        operation?.cancel()
        close()
    }

    private func field<Content: View>(_ name: String, active: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(name).foregroundStyle(Pixon.muted).frame(width: 91, alignment: .leading)
            content()
        }
        .textFieldStyle(.plain).font(.system(size: 14)).frame(height: 48)
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Pixon.accent)
                        .padding(.horizontal, -10).padding(.vertical, 3).allowsHitTesting(false)
                }
            }
    }

    // MARK: 识别

    /// 从一段文字里找出地址、用户名和密码，比如：
    /// 「地址：https://emby.example.com:8920 用户名：atom 密码：123」。
    private func recognize() {
        guard !isBusy else { return }
        let text = pasted
        func first(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            let r = m.numberOfRanges > 1 ? m.range(at: 1) : m.range
            return Range(r, in: text).map { String(text[$0]) }
        }
        if let url = first(#"(https?://[^\s，,；;"'<>]+)"#) {
            host = url
        } else if let hostPort = first(#"\b((?:\d{1,3}\.){3}\d{1,3}(?::\d{2,5})?|[a-z0-9.-]+\.[a-z]{2,}(?::\d{2,5})?)\b"#) {
            host = hostPort
            if !hostPort.contains(":") { port = ""; path = "" }
        } else {
            probed = nil
            message = ("未找到服务器地址，请粘贴完整网址。", true, address)
            return
        }
        splitIfURL()
        if let user = first(#"(?:用户名|账号|用户|user(?:name)?)\s*[:：=]\s*([^\s，,；;]+)"#) { username = user }
        if let pw = first(#"(?:密码|pass(?:word)?|pwd)\s*[:：=]\s*([^\s，,；;]+)"#) { password = pw }
        pasted = ""
        smart = false
        focus = .host
        message = ("已填入线路，请核对后检查连接。", false, address)
    }

    /// 地址框里粘贴了完整链接时，拆成协议、主机、端口和路径。
    private func splitIfURL() {
        let raw = host.trimmingCharacters(in: .whitespaces)
        let candidate = raw.contains("://") ? raw : (raw.contains(":") || raw.contains("/") ? "http://" + raw : nil)
        guard let candidate, let url = URLComponents(string: candidate), let h = url.host, !h.isEmpty else { return }
        if raw.contains("://") { https = url.scheme == "https" }
        port = url.port.map(String.init) ?? ""
        let p = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        path = p
        if host != h { host = h }
    }

    // MARK: 连接

    private func test() {
        guard !host.isEmpty, !isBusy else { return }
        guard port.isEmpty || (UInt16(port) ?? 0) > 0 else {
            message = ("端口请填 1 到 65535 之间的整数，也可以留空。", true, address)
            focus = .port
            return
        }
        let checked = address
        run {
            let result = try await model.connector.probe(checked)
            guard !Task.isCancelled, checked == address else { return }
            probed = result
            probedAddress = checked
            let name = result.info.serverName ?? "Emby"
            message = ("连接成功 · \(name)" + (result.info.version.map { " v\($0)" } ?? ""), false, checked)
        }
    }

    private func save() {
        guard !host.isEmpty, !username.isEmpty, !isBusy else { return }
        run {
            let server: (url: URL, info: ServerInfo)
            if probedAddress == address, let probed {
                server = probed
            } else {
                server = try await model.connector.probe(address)
            }
            var account = try await model.connector.login(serverURL: server.url, info: server.info,
                                                          username: username, password: password)
            guard !Task.isCancelled else { return }
            let name = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { account.serverName = name }
            password = ""
            pasted = ""
            model.addServer(account)
            close()
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        isBusy = true
        message = nil
        operation = Task {
            defer { isBusy = false }
            do { try await work() } catch { message = (error.localizedDescription, true, address) }
        }
    }
}

private extension View {
    /// 输入框外观：圆角 7，细描边，极淡的底色。
    func fieldChrome() -> some View {
        background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 1))
    }
}
