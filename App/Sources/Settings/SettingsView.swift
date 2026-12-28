import AppKit
import DesignSystem
import Foundation
import PlaybackKit
import SwiftUI
import TMDBKit

/// 设置只保留实际可调整的偏好；连接细节默认收起，资源库由主窗口管理。
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.libraryLayout) private var layout
    @Environment(ThemeStore.self) private var store
    @Environment(\.theme) private var theme
    @AppStorage(BluRayStart.defaultsKey) private var bluRayStart = BluRayStart.feature
    @AppStorage(AudioOutputMode.defaultsKey) private var audioOutputMode = AudioOutputMode.compatible
    @AppStorage(PlaybackCacheLimit.defaultsKey) private var playbackCacheLimit = PlaybackCacheLimit.defaultLimit
    @State private var showsAdvanced = false
    @State private var token = ""
    @State private var apiBase = ""
    @State private var imageBase = ""
    @State private var isChecking = false
    @State private var connectionOK: Bool?
    @State private var connectionNote: String?
    @State private var advancedNote: String?
    @State private var advancedNoteIsError = false

    var embedded = false
    @State private var tab = "播放"
    @AppStorage(PlayerVideoInfo.Display.key) private var videoInfo = PlayerVideoInfo.Display.logo
    @AppStorage("learning.subtitleMode") private var subtitleMode = SubtitleMode.bilingual

    var body: some View {
        VStack(spacing: 0) {
            if embedded {
                PageHeading(title: "设置") { EmptyView() }.overlay { tabs }
            } else {
                tabs.padding(.vertical, 16)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Group {
                        if tab == "播放" { playback }
                        else if tab == "字幕与学习" { learning }
                        else { appearance }
                    }
                    .id(tab)
                    HStack(spacing: 7) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
                            .frame(width: 23, height: 23).accessibilityHidden(true)
                        Text("Pixon").fontWeight(.medium)
                        Spacer()
                        Text("版本 \(AppModel.appVersion)")
                    }.font(.system(size: 12)).foregroundStyle(Pixon.muted)
                }
                .padding(.horizontal, embedded ? layout.pad : 24)
                .padding(.bottom, 24)
            }.scrollIndicators(.never)
        }
        .font(.system(size: 13))
        .foregroundStyle(Pixon.text)
        .frame(maxWidth: 1224)
        .frame(width: embedded ? nil : 760, height: embedded ? nil : 525)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Pixon.base)
        .onAppear(perform: loadAddresses)
    }

    private var tabs: some View {
        PixonSegments(values: ["播放", "字幕与学习", "外观与资料"], selection: $tab) { $0 }
    }

    private func section<Content: View>(_ title: String, note: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(Pixon.titleFont(16)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let note { Text(note).font(.system(size: 12)).foregroundStyle(Pixon.muted) }
            }
            VStack(spacing: 0) { content() }
                .padding(.horizontal, 18)
                .background(Pixon.panel, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Pixon.line).allowsHitTesting(false))
        }
    }

    private func row<Control: View>(_ symbol: String, _ title: String, _ note: String,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16)).frame(width: 22).foregroundStyle(Pixon.muted)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .medium))
                Text(note).foregroundStyle(Pixon.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            control().fixedSize(horizontal: true, vertical: false)
        }.padding(.vertical, 15)
    }

    @ViewBuilder private var playback: some View {
        let description = switch videoInfo {
        case .hidden: "只保留片名，隐藏右上角的视频信息。"
        case .text: "用文字显示画质和音轨，旁边显示网络、时间和电量。"
        case .logo: "用 4K、杜比等标识显示片源规格，旁边显示网络、时间和电量。"
        }
        section("画面与播放") {
            row("info.circle", "视频信息", description) {
                PixonSegments(values: PlayerVideoInfo.Display.allCases, selection: $videoInfo) { $0.title }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("播放窗口视频信息")
            }
            Divider()
            row("opticaldisc", "蓝光原盘", "没有可用的蓝光菜单时，直接播放正片。") {
                PixonSegments(values: [BluRayStart.feature, .menu], selection: $bluRayStart) { $0 == .feature ? "正片" : "蓝光菜单" }
            }
            Divider()
            Label("片尾会自动接播下一集，倒计时期间可取消本次接播。", systemImage: "play.rectangle.on.rectangle")
                .font(.system(size: 12)).foregroundStyle(Pixon.muted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
        }
        section("音频与缓存", note: "下次播放生效") {
            row("speaker.wave.2", "音频输出", audioOutputMode == .compatible ?
                "适合电视和回音壁，转换音轨时最高输出 5.1 声道。" : "适合支持多声道 PCM 的音响，最多保留 7.1 声道。") {
                PixonSegments(values: [AudioOutputMode.compatible, .lossless], selection: $audioOutputMode) {
                    $0 == .compatible ? "兼容" : "无损"
                }
            }
            Divider()
            row("internaldrive", "磁盘缓存上限", "视频与原盘共用。灰条显示已缓存的时段，码率越高，能缓存的时间越短。") {
                Picker("磁盘缓存上限", selection: $playbackCacheLimit) {
                    ForEach(PlaybackCacheLimit.allCases, id: \.self) { limit in
                        let size = limit.rawValue < 1024 ? "\(limit.rawValue) MB" : "\(limit.rawValue / 1024) GB"
                        Text(limit == .defaultLimit ? size + "（默认）" : size).tag(limit)
                    }
                }.labelsHidden().frame(width: 163)
            }
        }
    }

    @ViewBuilder private var learning: some View {
        section("默认显示") {
            row("character.book.closed", "学习字幕", "保存为逐句学习的默认显示方式。") {
                PixonSegments(values: SubtitleMode.allCases, selection: $subtitleMode) { $0.short }
                    .onChange(of: subtitleMode) { _, mode in model.activeSession?.subtitleMode = mode }
            }
        }
        section("当前影片") {
            row("captions.bubble", "主副字幕", "在播放时选择当前片源的字幕轨道。") {
                if let session = model.activeSession {
                    Menu("选择字幕") { SubtitleTrackMenus(session: session) }.frame(width: 140)
                } else {
                    Text("播放时可选").foregroundStyle(Pixon.muted)
                }
            }
            Divider()
            row("timer", "句末暂停", "每句结束后暂停，方便跟读。单句循环时不可调。") {
                if let session = model.activeSession {
                    Toggle("句末暂停", isOn: Binding(get: { session.pauseAfterSentence },
                                                   set: { session.pauseAfterSentence = $0 }))
                        .toggleStyle(.switch).labelsHidden().disabled(session.loopEnabled)
                } else { Text("逐句学习中可调").foregroundStyle(Pixon.muted) }
            }
        }
    }

    @ViewBuilder private var appearance: some View {
        @Bindable var store = store
        section("外观与语言") {
            row("circle.lefthalf.filled", "窗口外观", "播放时始终使用深色背景。") {
                PixonSegments(values: ThemeAppearance.allCases, selection: $store.appearance) { $0.title }
            }
            Divider()
            row("globe", "片名与简介语言", "下次更新影视资料时生效。") {
                Picker("片名与简介语言", selection: Binding(
                    get: { model.tmdbConfig.language },
                    set: { language in
                        var config = model.tmdbConfig
                        config.language = language
                        model.tmdbConfig = config
                        resetConnectionStatus()
                    }
                )) {
                    Text("简体中文").tag("zh-CN")
                    Text("繁體中文").tag("zh-TW")
                    Text("English").tag("en-US")
                }
                .labelsHidden()
                .frame(width: 160)
                .disabled(isChecking)
            }
        }
        section("影视资料") {
            HStack(spacing: 12) {
                Image(systemName: "photo.on.rectangle").font(.system(size: 16)).frame(width: 22).foregroundStyle(Pixon.muted)
                connectionRow
            }.padding(.vertical, 15)
            if let connectionNote {
                Text(connectionNote)
                    .font(.system(size: 12))
                    .foregroundStyle(connectionOK == false ? theme.colors.danger.color : theme.colors.inkMuted.color)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
            }
            Divider()
            DisclosureGroup("高级连接设置", isExpanded: $showsAdvanced) {
                advancedSettings.padding(.top, 14)
            }.padding(.vertical, 17)
        }
    }

    private var connectionRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("资料服务").font(.system(size: 14, weight: .medium))
                Text("TMDB · 提供海报、简介和演员资料")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.colors.inkMuted.color)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if isChecking {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(connectionColor).frame(width: 6, height: 6)
                }
                Text(connectionStatus).font(.system(size: 12))
            }
            .foregroundStyle(theme.colors.inkMuted.color)
            Button(model.tmdb == nil ? "配置服务" : "检查连接") {
                if model.tmdb == nil { showsAdvanced = true }
                else { checkConnection() }
            }
            .buttonStyle(PixonButton(height: 32, size: 13))
            .disabled(isChecking)
        }
    }

    private var connectionStatus: String {
        if isChecking { return "检查中" }
        if let connectionOK { return connectionOK ? "连接正常" : "连接失败" }
        return model.tmdb == nil ? "未配置" : "已配置"
    }

    private var connectionColor: Color {
        guard let connectionOK else { return theme.colors.inkMuted.color }
        return connectionOK ? theme.colors.success.color : theme.colors.danger.color
    }

    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("仅在需要更换资料服务密钥或连接地址时调整。")
                .font(.system(size: 12))
                .foregroundStyle(theme.colors.inkMuted.color)
            LabeledContent("访问密钥") {
                HStack(spacing: 8) {
                    SecureField(model.hasCustomTMDBToken ? "已保存密钥" : "填写访问密钥", text: $token)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("访问密钥")
                        .onSubmit(saveToken)
                    Button("保存密钥", action: saveToken)
                        .clickablePointer()
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Text("密钥只保存在这台 Mac。")
                .font(.system(size: 12))
                .foregroundStyle(theme.colors.inkMuted.color)
            LabeledContent("资料接口") {
                TextField("https://api.themoviedb.org/3", text: Binding(
                    get: { apiBase },
                    set: { apiBase = $0; advancedNote = nil }
                ))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("资料接口地址")
                    .onSubmit(saveAddresses)
            }
            LabeledContent("图片地址") {
                TextField("https://image.tmdb.org/t/p", text: Binding(
                    get: { imageBase },
                    set: { imageBase = $0; advancedNote = nil }
                ))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("图片服务地址")
                    .onSubmit(saveAddresses)
            }
            HStack(spacing: 10) {
                if model.hasCustomTMDBToken {
                    Button("移除密钥", role: .destructive) {
                        model.tmdbToken = ""
                        resetConnectionStatus()
                        advancedNote = "已移除访问密钥"
                        advancedNoteIsError = false
                    }
                    .clickablePointer()
                }
                Spacer(minLength: 8)
                Button("恢复默认地址") {
                    model.tmdbConfig = TMDBConfig(language: model.tmdbConfig.language)
                    loadAddresses()
                    resetConnectionStatus()
                    advancedNote = "已恢复默认地址"
                    advancedNoteIsError = false
                }
                .clickablePointer()
                Button("保存地址", action: saveAddresses).clickablePointer()
            }
            .controlSize(.small)
            if let advancedNote {
                Text(advancedNote)
                    .font(.system(size: 12))
                    .foregroundStyle(advancedNoteIsError ? theme.colors.danger.color : theme.colors.inkMuted.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(isChecking)
    }

    private func loadAddresses() {
        apiBase = model.tmdbConfig.apiBase.absoluteString
        imageBase = model.tmdbConfig.imageBase.absoluteString
    }

    private func resetConnectionStatus() {
        connectionOK = nil
        connectionNote = nil
    }

    private func saveToken() {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        model.tmdbToken = trimmed
        token = ""
        resetConnectionStatus()
        advancedNote = "访问密钥已保存"
        advancedNoteIsError = false
    }

    private func saveAddresses() {
        guard let api = URL(string: apiBase.trimmingCharacters(in: .whitespaces)), api.host() != nil,
              let image = URL(string: imageBase.trimmingCharacters(in: .whitespaces)), image.host() != nil else {
            advancedNote = "地址格式不正确，请填写完整网址。"
            advancedNoteIsError = true
            return
        }
        model.tmdbConfig = TMDBConfig(apiBase: api, imageBase: image, language: model.tmdbConfig.language)
        resetConnectionStatus()
        advancedNote = "连接地址已保存"
        advancedNoteIsError = false
    }

    private func checkConnection() {
        let token = model.tmdbToken
        let config = model.tmdbConfig
        isChecking = true
        connectionNote = nil
        Task {
            defer { isChecking = false }
            // 检查连接必须实际请求服务，不能把已有资料缓存当作连接成功。
            let configuration = URLSessionConfiguration.ephemeral
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let client = TMDBClient(token: token, config: config, session: session, cacheDirectory: nil)
            do {
                let hits = try await client.search(.tv, query: "Friends", year: 1994)
                connectionOK = true
                connectionNote = hits.isEmpty ? "连接成功，暂未查到测试资料。" : nil
            } catch {
                connectionOK = false
                connectionNote = error.localizedDescription
            }
        }
    }
}

#Preview("设置") {
    SettingsView()
        .appEnvironment(AppModel())
}
