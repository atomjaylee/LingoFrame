import AppKit
import DesignSystem
import MediaServerKit
import PlaybackKit
import SwiftUI
import TMDBKit

extension EnvironmentValues {
    @Entry var embyClient: EmbyClient?
    @Entry var embyServerID: String?
    @Entry var contentLeadingInset: Double = 24
}

struct MainShell: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browse = LibraryBrowser()
    @State private var studyState = StudyPageState()
    @State private var window: NSWindow?
    @AppStorage("sidebar.collapsed") private var collapsed = false

    var body: some View {
        @Bindable var browse = browse
        GeometryReader { geo in
            let layout = LibraryLayout(size: geo.size, collapsed: collapsed)
            ZStack {
                if model.servers.isEmpty && !browse.showExamples && browse.section == .home {
                    WelcomeView(window: window)
                } else {
                    HStack(spacing: 0) {
                        Sidebar(window: window, collapsed: $collapsed, reduceMotion: reduceMotion)
                            .frame(width: layout.rail)
                            .clipped()
                        NavigationStack(path: $browse.path) {
                            content
                                .navigationDestination(for: Route.self) { route in
                                    destination(route)
                                        .navigationBarBackButtonHidden()
                                        .toolbar(.hidden, for: .windowToolbar)
                                }
                                .toolbar(.hidden, for: .windowToolbar)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: collapsed)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Pixon.base)
            .environment(\.libraryLayout, layout)
            .environment(\.contentLeadingInset, layout.pad)
        }
        .ignoresSafeArea()
        .background(WindowAccessor { window = $0 })
        .overlay(alignment: .bottom) {
            if let last = browse.removedTitles.last {
                let message = "已从稍后看移除《" + last.title.item.displayName + "》"
                HStack(spacing: 16) {
                    Text(message).lineLimit(1).truncationMode(.middle)
                    Button("撤销") { browse.undoRemoval() }
                        .buttonStyle(ClickablePlainButtonStyle()).foregroundStyle(Pixon.accent)
                }
                .padding(.horizontal, 18).frame(height: 43).background(.regularMaterial, in: Capsule())
                .frame(maxWidth: 510).padding(.bottom, 20)
                .task(id: last.title.key) {
                    AccessibilityNotification.Announcement(message + "，可撤销").post()
                    do { try await Task.sleep(for: .seconds(7)) } catch { return }
                    browse.dismissRemovals()
                }
            }
        }
        .disabled(browse.showAdd)
        .accessibilityHidden(browse.showAdd)
        .overlay {
            if browse.showAdd { AddServerDialog(isPresented: $browse.showAdd) }
        }
        .alert("服务器暂时离线", isPresented: Binding(get: { browse.showUnavailable != nil },
              set: { if !$0 { browse.showUnavailable = nil } })) {
            if let server = model.server(browse.showUnavailable) {
                Button("重新连接") { Task { await server.refresh() } }
            }
            Button("返回", role: .cancel) {}
        } message: { Text("已保留收藏和观看位置，连接成功后可继续观看。") }
        .environment(browse)
        .onExitCommand { browse.back() }
        .task { await model.refreshAll() }
        .task(id: model.libraryRevision) { await browse.rebuild(model.servers) }
        .task(id: model.browseRevision) { await browse.refreshResume(in: model) }
        .task(id: model.tmdb.map(ObjectIdentifier.init)) {
            if let tmdb = model.tmdb { await model.recommendations.load(using: tmdb) }
        }
        .onChange(of: model.servers.map(\.id)) { old, new in
            if old.isEmpty && !new.isEmpty { browse.select(.home); browse.showExamples = false }
            if new.isEmpty { browse.select(.home); browse.showExamples = false }
            if let current = browse.scope, !new.contains(current) { browse.select(.home) }
        }
        .task { await openDebugRoute() }
    }

    @ViewBuilder private var content: some View {
        switch browse.section {
        case .home: HomeView()
        case .library: LibraryPage()
        case .later: PersonalPage(history: false)
        case .history: PersonalPage(history: true)
        case .server(let id): ServerLibrariesView(serverID: id).id(id)
        case .servers: ServerManager()
        case .settings: SettingsView(embedded: true)
        case .study(let page):
            StudyPage(page: page, state: studyState, searchLibrary: { browse.search() },
                      show: { browse.select(.study($0)) })
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .detail(let target): ItemDetailView(target: target).id(target)
        case .search: SearchView()
        case .review: DailyReview()
        case .library(let serverID, let library):
            LibraryGridView(library: library)
                .environment(\.embyClient, model.server(serverID)?.client)
                .environment(\.embyServerID, serverID)
        }
    }

    /// 开发版：启动参数 -debugRoute 直接打开某个页面，方便在没有界面操作的环境里截图检查。
    /// 例如 -debugRoute detail:<条目ID>、tmdb:tv:2316、library、server、grid、library:add、library:emby、settings、series[:序号]、movie[:序号]、play:<条目ID>。
    private func openDebugRoute() async {
        #if DEBUG
        guard let route = UserDefaults.standard.string(forKey: "debugRoute") else { return }
        let parts = route.split(separator: ":").map(String.init)
        let server = model.servers.first
        switch parts.first {
        case "library":
            browse.select(.library)
            if parts.count > 1 { browse.showAdd = true }
        case "server":
            if let server { browse.select(.server(server.id)) }
        case "history": browse.select(.history)
        case "later": browse.select(.later)
        case "manage": browse.select(.servers)
        case "search": browse.search()
        case "study": browse.select(.study(.courses))
        case "grid":
            // 打开第一台服务器的第一个媒体库海报墙。
            browse.select(.library)
            for _ in 0..<60 where server?.libraries.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            if let server, let library = server.libraries.first {
                browse.push(Route.library(serverID: server.id, library: library))
            }
        case "settings":
            browse.select(.settings)
        case "detail":
            if let server, parts.count > 1, let item = try? await server.client.item(parts[1]) {
                browse.push(Route.detail(DetailTarget(tmdb: item.tmdbRef, serverID: server.id, item: item)))
            }
        case "series", "movie":
            // 等资源库片目读完，打开第 N 部（默认第一部）有 TMDB 编号的剧集或电影。
            let kind: EmbyItem.Kind = parts[0] == "series" ? .series : .movie
            for _ in 0..<60 where server?.catalog.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            let items = (server?.catalog ?? []).filter { $0.kind == kind && $0.tmdbRef != nil }
            let index = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            if let server, items.indices.contains(index) {
                let item = items[index]
                browse.push(Route.detail(DetailTarget(tmdb: item.tmdbRef, serverID: server.id, item: item)))
            }
        case "playtest", "resumetest":
            if let server {
                await PlaybackProbe.run(server: server, limit: parts.count > 1 ? Int(parts[1]) ?? 8 : 8, resumeOnly: parts[0] == "resumetest")
            }
        case "playtitle":
            // 打开播放窗口播放片名包含指定文字的第一部作品（剧集取第一集）。
            for _ in 0..<60 where server?.catalog.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            if let server, parts.count > 1, let match = server.catalog.first(where: { $0.cardTitle.contains(parts[1]) }) {
                var id = match.id
                if match.kind == .series, let first = try? await server.client.episodes(of: match.id, season: nil).first { id = first.id }
                model.showPlayer(.emby(serverID: server.id, itemID: id, resume: false), using: openWindow)
            }
        case "isotest":
            // 原盘起播、跳转、切音轨的耗时：isotest:片名
            for _ in 0..<60 where server?.catalog.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            if let server, parts.count > 1, let match = server.catalog.first(where: { $0.cardTitle.contains(parts[1]) }) {
                let session = PlaybackSession(client: server.client, serverID: server.id, engine: try! NativePlayerEngine())
                let engine = session.engine
                func waitPlaying(from target: Double?) async -> Bool {
                    for _ in 0..<120 {
                        if case .failed = engine.state { return false }
                        if engine.state == .playing, target.map({ engine.currentTime >= $0 }) ?? true { return true }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    return false
                }
                // isotest:片名:warm 模拟进详情页预热后再点播放。
                var prepared: PreparedPlayback?
                if parts.count > 2, parts[2] == "warm" {
                    await model.preparePlayback(serverID: server.id, itemID: match.id)
                    try? await Task.sleep(for: .seconds(6))
                    prepared = model.takePreparedPlayback(serverID: server.id, itemID: match.id)
                    NSLog("原盘 预热 %@", prepared?.isPrewarmed == true ? "命中" : "未完成")
                }
                var started = ContinuousClock.now
                await session.start(.emby(serverID: server.id, itemID: match.id, resume: false), prepared: prepared)
                var ok = await waitPlaying(from: nil)
                NSLog("原盘 起播 %@ %@ 时长 %.0f 音轨 %d", ok ? "成功" : "失败", "\(started.duration(to: .now))",
                      engine.duration, engine.audioOptions.count)
                try? await Task.sleep(for: .seconds(8))
                for target in [engine.duration * 0.5, engine.duration * 0.1] where engine.duration > 0 {
                    started = .now
                    await engine.seek(to: target, exact: false)
                    ok = await waitPlaying(from: target - 10)
                    NSLog("原盘 跳转到 %.0f %@ %@ 当前 %.1f", target, ok ? "成功" : "失败", "\(started.duration(to: .now))", engine.currentTime)
                    let landed = engine.currentTime
                    try? await Task.sleep(for: .seconds(10))
                    NSLog("原盘 跳转后 10 秒前进 %.1f 状态 %@", engine.currentTime - landed, "\(engine.state)")
                }
                if let audio = engine.audioOptions.last, engine.audioOptions.count > 1 {
                    started = .now
                    engine.selectAudio(audio.id)
                    try? await Task.sleep(for: .seconds(1))
                    ok = await waitPlaying(from: nil)
                    NSLog("原盘 切音轨 %@ %@ %@", audio.title, ok ? "成功" : "失败", "\(started.duration(to: .now))")
                }
                NSLog("原盘 结束 状态 %@ 解码 %@ 错误 %@", "\(engine.state)", engine.diagnostics().playbackType ?? "-", session.errorMessage ?? "-")
                session.close()
            }
            try? await Task.sleep(for: .seconds(1))
            NSLog("playtest done")
        case "soaktest":
            // 连续播放一段时间，检查长时间播放是否卡顿或中断：soaktest:片名:秒数
            for _ in 0..<60 where server?.catalog.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            if let server, parts.count > 1, let match = server.catalog.first(where: { $0.cardTitle.contains(parts[1]) }) {
                var id = match.id
                if match.kind == .series, let first = try? await server.client.episodes(of: match.id, season: nil).first { id = first.id }
                let session = PlaybackSession(client: server.client, serverID: server.id, engine: try! NativePlayerEngine())
                await session.play(itemID: id, resume: false)
                let seconds = parts.count > 2 ? Int(parts[2]) ?? 120 : 120
                var last = ""
                for tick in 0..<(seconds * 2) {
                    let state = "\(session.engine.state)"
                    if state != last { NSLog("耐久 %.1fs 状态 %@ 位置 %.1f", Double(tick) / 2, state, session.engine.currentTime); last = state }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                NSLog("耐久 结束 位置 %.1f 解码 %@ 字幕 %@ 错误 %@", session.engine.currentTime,
                      session.engine.diagnostics().playbackType ?? "-", session.engine.nativeSubtitleDescription ?? "-",
                      session.errorMessage ?? "-")
                session.close()
            }
            NSLog("playtest done")
        case "titletest":
            if let server, parts.count > 1 { await PlaybackProbe.run(server: server, limit: 1, title: parts[1]) }
        case "switchtest":
            for _ in 0..<60 where !model.servers.contains(where: { $0.catalog.contains { $0.kind == .series } }) {
                try? await Task.sleep(for: .seconds(1))
            }
            let target = model.servers.first { $0.catalog.contains { $0.kind == .series } } ?? server
            if let target { await PlaybackProbe.runSwitchTest(server: target) }
        case "tmdb":
            if parts.count > 2, let type = TMDBMediaType(rawValue: parts[1]), let id = Int(parts[2]) {
                let ref = TMDBRef(type: type, id: id)
                let match = model.match(ref)
                browse.push(Route.detail(DetailTarget(tmdb: ref, serverID: match?.serverID, item: match?.item)))
            }
        case "play":
            if let server, parts.count > 1 {
                model.showPlayer(.emby(serverID: server.id, itemID: parts[1], resume: true), using: openWindow)
            }
        default:
            break
        }
        #endif
    }
}

/// 隐藏系统标题栏后，把窗口控制按钮嵌入侧边栏顶部，保持内容全窗口铺开。
private struct WindowTrafficLights: View {
    let window: NSWindow?
    var compact = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: compact ? 4 : 8) {
            light(color: Color(red: 1, green: 0.37, blue: 0.34), symbol: "xmark", label: "关闭") {
                window?.performClose(nil)
            }
            light(color: Color(red: 1, green: 0.74, blue: 0.18), symbol: "minus", label: "最小化") {
                window?.miniaturize(nil)
            }
            light(color: Color(red: 0.16, green: 0.78, blue: 0.25), symbol: "plus", label: "缩放") {
                window?.zoom(nil)
            }
        }
        .onHover { hovering = $0 }
        .hoverTransition(value: hovering)
    }

    private func light(color: Color, symbol: String, label: String,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: 12, height: 12)
                .overlay {
                    if hovering {
                        Image(systemName: symbol)
                            .font(.system(size: 6.5, weight: .black))
                            .foregroundStyle(.black.opacity(0.58))
                    }
                }
                .shadow(color: .black.opacity(0.2), radius: 0.5, y: 0.5)
                .contentShape(Circle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct Sidebar: View {
    let window: NSWindow?
    @Binding var collapsed: Bool
    let reduceMotion: Bool
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout

    private var rowHeight: CGFloat { condensed ? 32 : 36 }
    private var condensed: Bool { layout.height < 756 }

    // 收窄之前先淡出文字，展开时等图标旁边有足够空间再显示。
    private var labelTransition: AnyTransition {
        if reduceMotion { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.10).delay(0.12)),
                           removal: .opacity.animation(.easeOut(duration: 0.08)))
    }

    var body: some View {
        let servers = browse.sorted(model.servers).filter { !browse.hidden.contains($0.storageID) }
        let headerHeight: CGFloat = condensed ? 44 : 48
        VStack(alignment: .leading, spacing: 0) {
            WindowTrafficLights(window: window, compact: collapsed)
                .padding(.leading, collapsed ? 0 : 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: headerHeight)
                .padding(.bottom, collapsed ? 34 : 0)
                .overlay(alignment: .top) {
                    sidebarToggle
                        .frame(maxWidth: .infinity, alignment: collapsed ? .center : .trailing)
                        .padding(.top, collapsed ? headerHeight : (headerHeight - 30) / 2)
                }
            Button { browse.select(.home) } label: {
                HStack(spacing: 4) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().scaledToFit().frame(width: 32, height: 32)
                    if !collapsed {
                        Text("Pixon").font(Pixon.titleFont(19)).tracking(-0.45)
                            .transition(labelTransition)
                    }
                }
            }.buttonStyle(ClickablePlainButtonStyle())
                .accessibilityLabel("Pixon 首页")
                .frame(maxWidth: collapsed ? .infinity : nil)
                .padding(.leading, collapsed ? 0 : 4)
                .padding(.top, condensed ? 2 : 4).padding(.bottom, condensed ? 10 : 16)

            let searchLabel = browse.scope.flatMap { model.server($0)?.name }.map { "搜索 " + $0 } ?? "搜索全部"
            Button { browse.search() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 14)).frame(width: 20)
                    if !collapsed {
                        Text(searchLabel).font(.system(size: 14)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(labelTransition)
                        Text("⌘K").font(.system(size: 11, weight: .medium)).transition(labelTransition)
                    }
                }
                .foregroundStyle(browse.path.contains(.search) ? Pixon.text : Pixon.muted)
                .padding(.horizontal, collapsed ? 0 : 10)
                .frame(maxWidth: .infinity).frame(height: rowHeight)
                .background(browse.path.contains(.search) ? Pixon.hover : Pixon.control, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(browse.path.contains(.search) ? Pixon.muted : .clear))
                .contentShape(Rectangle())
            }.buttonStyle(ClickablePlainButtonStyle())
                .keyboardShortcut("k", modifiers: .command)
                .accessibilityLabel(searchLabel).help(searchLabel + "  ⌘K")
                .padding(.bottom, condensed ? 8 : 12)

            ScrollView {
                VStack(spacing: 2) {
                    row("首页", "house", .home)
                    row("全部媒体库", "square.grid.2x2", .library)
                    group("Emby", canAdd: true)
                    ForEach(servers) { server in
                        Button { browse.select(.server(server.id)) } label: {
                            rowContent(server.name, selected: browse.scope == server.id, server: server)
                        }.contextMenu {
                            Button("刷新") { Task { await server.refresh() } }
                            Button("在侧栏隐藏") { browse.toggleVisibility(server) }
                            Button("管理服务器") { browse.select(.servers) }
                        }
                        .accessibilityLabel(server.name)
                        .accessibilityValue(server.statusLabel)
                        .accessibilityAddTraits(browse.scope == server.id ? .isSelected : [])
                        .help(server.name + " · " + server.statusLabel)
                    }
                    if servers.isEmpty && !model.servers.isEmpty { row("显示服务器", "eye.slash", .servers) }
                    group("我的")
                    row("稍后看", "bookmark", .later, count: browse.saved.count)
                    row("观看记录", "clock.arrow.circlepath", .history)
                    row("学习空间", "text.bubble", .study(.courses))
                }
            }
            .scrollIndicators(.never)
            Rectangle().fill(Pixon.line).frame(height: 1).padding(.top, 8).padding(.bottom, condensed ? 6 : 10)
            row("管理服务器", "server.rack", .servers)
            row("设置", "gearshape", .settings)
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .padding(.horizontal, collapsed ? 8 : 12).padding(.bottom, 12)
        .background(Pixon.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(Pixon.line).frame(width: 1) }
        .frame(maxHeight: .infinity)
    }

    private var sidebarToggle: some View {
        IconAction("sidebar.left", collapsed ? "展开侧边栏" : "收起侧边栏", diameter: 30, size: 15) {
            collapsed.toggle()
        }
    }

    @ViewBuilder private func group(_ title: String, canAdd: Bool = false) -> some View {
        if collapsed && !canAdd {
            Rectangle().fill(Pixon.line).frame(height: 1).padding(8)
        } else {
            HStack {
                if !collapsed {
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Pixon.muted)
                        .accessibilityAddTraits(.isHeader)
                        .transition(labelTransition)
                }
                Spacer(minLength: 0)
                if canAdd {
                    IconAction("plus", "添加 Emby 服务器", diameter: collapsed ? 30 : 25, size: 14) { browse.showAdd = true }
                }
                if collapsed { Spacer(minLength: 0) }
            }
            .padding(.leading, collapsed ? 0 : 10).padding(.trailing, collapsed ? 0 : 4)
            .frame(height: collapsed ? 30 : condensed ? 19 : 24)
            .padding(.top, collapsed ? 0 : layout.height <= 680 ? 8 : condensed ? 12 : 16)
            .padding(.bottom, collapsed ? 0 : 4)
            .transition(labelTransition)
        }
    }

    private func row(_ name: String, _ icon: String, _ section: ShellSection, count: Int = 0) -> some View {
        let isStudy: Bool = { if case .study = browse.section, case .study = section { return true }; return false }()
        let selected = (browse.section == section || isStudy) && !browse.path.contains(.search)
        return Button { browse.select(section) } label: {
            rowContent(name, icon: icon, selected: selected, count: count)
        }
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func connectionMark(_ server: ServerConnection) -> some View {
        switch server.state {
        case .online: Circle().fill(Pixon.online).frame(width: 6, height: 6)
        case .idle: Circle().strokeBorder(Pixon.muted, lineWidth: 1.5).frame(width: 8, height: 8)
        case .offline: Image(systemName: "minus.circle.fill").font(.system(size: 10)).foregroundStyle(Pixon.muted)
        }
    }

    private func rowContent(_ title: String, icon: String = "", selected: Bool, count: Int = 0,
                            server: ServerConnection? = nil) -> some View {
        HStack(spacing: 10) {
            if let server {
                ServerIcon(server: server, size: 20)
                    .overlay(alignment: .bottomTrailing) {
                        if collapsed { connectionMark(server).padding(2).background(Pixon.sidebar, in: Circle()).offset(x: 4, y: 4) }
                    }
                    .scaleEffect(collapsed ? 1.15 : 1)
            } else {
                Image(systemName: icon)
                    .symbolVariant(selected ? .fill : .none)
                    .font(.system(size: collapsed ? 16 : 15, weight: selected ? .medium : .regular)).frame(width: 20)
                    .foregroundStyle(selected ? Pixon.text : Pixon.muted)
            }
            if !collapsed {
                HStack(spacing: 9) {
                    Text(title).font(.system(size: 14, weight: selected ? .semibold : .regular)).lineLimit(1)
                        .foregroundStyle(Pixon.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if count > 0 { Text("\(count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(Pixon.muted) }
                    if let server {
                        if server.state == .offline {
                            Text("离线").font(.caption).foregroundStyle(Pixon.muted)
                        } else {
                            connectionMark(server)
                        }
                    }
                }.transition(labelTransition)
            }
        }
        .padding(.horizontal, collapsed ? 12 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: rowHeight)
        .contentShape(Rectangle())
        .modifier(SidebarHover(selected: selected))
    }
}

private struct SidebarHover: ViewModifier {
    let selected: Bool
    @State private var over = false
    func body(content: Content) -> some View {
        content.background(selected ? Pixon.hover : over ? Pixon.control : .clear, in: RoundedRectangle(cornerRadius: 8))
            .onHover { over = $0 }
            .hoverTransition(value: over)
    }
}

struct ServerIcon: View {
    let server: ServerConnection
    var size: CGFloat = 25
    @Environment(AppModel.self) private var model
    var body: some View {
        let index = model.servers.firstIndex(where: { $0.id == server.id }) ?? 0
        let colors = ["#554940", "#394953", "#4e4658", "#3c504b"]
        Text(String(server.name.prefix(1)).uppercased())
            .font(.system(size: size * 0.53, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(ColorToken(colors[index % colors.count]).color, in: RoundedRectangle(cornerRadius: size * 0.27))
            .overlay(RoundedRectangle(cornerRadius: size * 0.27).strokeBorder(.white.opacity(0.13)))
            .accessibilityHidden(true)
    }
}

private struct WelcomeView: View {
    let window: NSWindow?
    @Environment(LibraryBrowser.self) private var browse

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Pixon.black.overlay { Image("Welcome").resizable().scaledToFill() }.clipped()
            LinearGradient(colors: [.black.opacity(0.76), .clear], startPoint: .bottom, endPoint: .top)
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 91, height: 91)
                    Text("Pixon").font(.system(size: 62, weight: .bold))
                }
                Text("接着看电影，逐句听原声。").font(.system(size: 23)).foregroundStyle(.white.opacity(0.86))
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        Button("连接 Emby") { browse.showAdd = true }
                            .buttonStyle(PixonButton(.primary, height: 46, padding: 23, size: 15, radius: 23))
                            .keyboardShortcut(.defaultAction)
                        Button("按难度选片  →") {
                            browse.showExamples = true
                            browse.select(.study(.discover))
                        }.buttonStyle(PixonButton(.glass, height: 46, padding: 23, size: 15, radius: 23))
                    }
                    Text("连接前请准备好服务器地址和 Emby 账号。")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.76))
                }
            }.padding(.leading, 112).padding(.bottom, 74)
        }
        .foregroundStyle(.white).environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
        .overlay(alignment: .topLeading) { WindowTrafficLights(window: window).padding(20) }
    }
}

// MARK: - 通用小组件

struct ErrorBanner: View {
    @Environment(\.theme) private var theme
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: theme.metrics.space(3)) {
            StatusDot(.offline)
            Text(message).themedFont(.subhead).lineLimit(2)
            Spacer()
            Button("关闭", action: dismiss).buttonStyle(RexTextButtonStyle())
        }
        .padding(.leading, theme.metrics.space(4))
        .padding(.vertical, theme.metrics.space(2))
        .background(theme.colors.popoverFill.color, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.colors.glassStroke.color, lineWidth: 1))
        .padding(theme.metrics.space(6))
        .frame(maxWidth: 640)
    }
}

/// 打开播放窗口。
@MainActor
struct PlayAction {
    let openWindow: OpenWindowAction
    let model: AppModel
    let serverID: String?

    func callAsFunction(_ item: EmbyItem, resume: Bool = true) {
        guard let serverID else { return }
        model.showPlayer(.emby(serverID: serverID, itemID: item.id, resume: resume), using: openWindow)
    }
}

extension EmbyItem {
    var tmdbRef: TMDBRef? {
        guard let id = tmdbID, kind == .movie || kind == .series else { return nil }
        return TMDBRef(type: kind == .series ? .tv : .movie, id: id)
    }

    var cardTitle: String {
        kind == .episode ? (seriesName ?? displayName) : displayName
    }

    var cardSubtitle: String? {
        switch kind {
        case .episode: [episodeCode, name].compactMap { $0 }.joined(separator: " · ")
        case .series:
            [productionYear.map(String.init), (userData?.unplayedItemCount).flatMap { $0 > 0 ? "\($0) 集未看" : nil }]
                .compactMap { $0 }.joined(separator: " · ")
        default: productionYear.map(String.init)
        }
    }

    var runtimeText: String? {
        guard let ticks = runTimeTicks, ticks > 0 else { return nil }
        // 和剩余时长一样向上取整，避免短片的剩余分钟数比总时长还长。
        let minutes = Int(ceil(Ticks.seconds(ticks) / 60))
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟"
    }

    var remainingMinutes: Int? {
        guard let total = runTimeTicks, total > 0, let pos = userData?.playbackPositionTicks, pos > 0 else { return nil }
        return max(1, Int(ceil(Ticks.seconds(total - pos) / 60)))
    }

    /// 剩余时长，比如「剩余 9 分钟」。
    var remainingText: String? { remainingMinutes.map { "剩余 \($0) 分钟" } }

    var kindLabel: String {
        switch kind {
        case .movie: "电影"
        case .series, .season, .episode: "剧集"
        default: "视频"
        }
    }
}

enum TimeFormat {
    /// 秒数 → "1:02:03" 或 "2:03"。
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}
