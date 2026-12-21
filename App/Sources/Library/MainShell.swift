import AppKit
import DesignSystem
import MediaServerKit
import PlaybackKit
import SwiftUI
import TMDBKit

extension EnvironmentValues {
    /// 当前页面所属的 Emby 服务器（资源库页、详情页、播放时用）。
    @Entry var embyClient: EmbyClient?
    @Entry var embyServerID: String?
    /// 内容区左侧要让出的宽度（浮动侧边栏占的位置）。背景和大图仍然铺满整个窗口。
    @Entry var contentLeadingInset: Double = 24
}

/// 详情页的目标：可以只有 TMDB（推荐里资源库还没有的作品），也可以只有 Emby（没有 TMDB 编号的视频），通常两者都有。
struct DetailTarget: Hashable {
    var tmdb: TMDBRef?
    var serverID: String?
    var item: EmbyItem?
}

enum Route: Hashable {
    case detail(DetailTarget)
    case library(serverID: String, library: EmbyItem)
    case server(String)
}

enum ShellSection: Hashable {
    case home
    case library
    case search
    case comingSoon(String)
}

/// 主窗口：内容铺满整个窗口，左侧浮着一块 Rex 风格的半透明侧边栏，离窗口边缘 10 点。
struct MainShell: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var section: ShellSection = .home
    @State private var path: [Route] = []
    @State private var window: NSWindow?
    @State private var viewport = CGSize(width: 1440, height: 900)
    @AppStorage("sidebar.collapsed") private var collapsed = false

    #if DEBUG
    /// 详情页调试默认条目，启动时不再重复填写 Emby 条目编号。
    private static let defaultDebugDetailItemID = "3fa4cef89973d108eeea1dc27833fc7d"
    #endif

    private var inset: Double {
        (collapsed ? 128 : RexChrome.contentLeading - 12) * chromeScale
    }

    private var chromeScale: Double { min(1, max(0.8, viewport.width / 1440)) }
    private var cinematicHome: Bool { section == .home && path.isEmpty && model.tmdb != nil }
    private var sidebarAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.12) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            NavigationStack(path: pushOnce) {
                content
                    .navigationDestination(for: Route.self) { route in
                        destination(route).toolbar(.hidden, for: .windowToolbar)
                    }
                    .toolbar(.hidden, for: .windowToolbar)
            }
            .environment(\.contentLeadingInset, inset)

            Sidebar(section: section, select: select)
                .environment(\.colorScheme, cinematicHome ? .dark : colorScheme)
                .foregroundStyle(cinematicHome ? .white : theme.colors.ink.color)
                .frame(width: RexChrome.sidebarWidth, height: max(viewport.height / chromeScale - RexChrome.sidebarInset * 2, 0))
                .scaleEffect(chromeScale, anchor: .topLeading)
                .frame(width: RexChrome.sidebarWidth * chromeScale,
                       height: max(viewport.height - RexChrome.sidebarInset * 2 * chromeScale, 0), alignment: .topLeading)
                .padding(RexChrome.sidebarInset * chromeScale)
                .ignoresSafeArea(edges: .top)
                .offset(x: collapsed ? -(RexChrome.sidebarWidth + RexChrome.sidebarInset * 2) * chromeScale : 0)
                .opacity(collapsed ? 0 : 1)
                .allowsHitTesting(!collapsed)
                .accessibilityHidden(collapsed)
                .animation(sidebarAnimation, value: collapsed)

            WindowChromeControls(window: window, collapsed: collapsed) {
                collapsed.toggle()
            }
            .environment(\.colorScheme, cinematicHome ? .dark : colorScheme)
            .scaleEffect(chromeScale, anchor: .topLeading)
            .padding(.leading, 20 * chromeScale)
            .padding(.top, 10 * chromeScale)
            .ignoresSafeArea(edges: .top)
            .animation(sidebarAnimation, value: collapsed)

            if !path.isEmpty {
                Button {
                    if !path.isEmpty { path.removeLast() }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(RexBackButtonStyle())
                .accessibilityLabel("返回")
                .scaleEffect(chromeScale)
                // 展开时放在内容区左上角；折叠时避开固定的窗口控制区。
                .padding(.leading, collapsed ? 148 * chromeScale : inset - 12 * chromeScale)
                .padding(.top, 10 * chromeScale)
                .ignoresSafeArea(edges: .top)
                .animation(sidebarAnimation, value: collapsed)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGSize.self) {
            CGSize(width: $0.size.width, height: $0.size.height + $0.safeAreaInsets.top)
        } action: { viewport = $0 }
        .background(WindowAccessor { window = $0 })
        .task { await model.refreshAll() }
        // 调试路由不等资源库刷新完：服务器慢的时候也能马上打开要检查的页面。
        .task { await openDebugRoute() }
    }

    /// 切到某个分区并回到它的根页面；已在这个分区的子页面时，再点一次也要回到根页面。
    private func select(_ newSection: ShellSection) {
        section = newSection
        path = []
    }

    /// 连点卡片时系统会把同一页压入多次，用户要按好几次返回。相邻的相同页面只留一个。
    private var pushOnce: Binding<[Route]> {
        Binding(get: { path }, set: { new in
            path = new.enumerated().filter { $0.offset == 0 || new[$0.offset - 1] != $0.element }.map(\.element)
        })
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .home: HomeView(openLibraryPage: { select(.library) }, windowHeight: viewport.height)
        case .library: LibraryPage()
        case .search: SearchView()
        case .comingSoon(let title): ComingSoonView(title: title)
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .detail(let target):
            ItemDetailView(target: target)
        case .server(let serverID):
            ServerLibrariesView(serverID: serverID)
        case .library(let serverID, let library):
            LibraryGridView(library: library)
                .environment(\.embyClient, model.server(serverID)?.client)
                .environment(\.embyServerID, serverID)
        }
    }

    /// 开发版：启动参数 -debugRoute 直接打开某个页面，方便在没有界面操作的环境里截图检查。
    /// 例如 -debugRoute detail[:条目ID]、tmdb:tv:2316、library、server、grid、library:add、library:emby、settings、series[:序号]、movie[:序号]、play:<条目ID>。详情页省略编号时使用默认调试条目。
    private func openDebugRoute() async {
        #if DEBUG
        let route = UserDefaults.standard.string(forKey: "debugRoute") ?? "detail"
        let parts = route.split(separator: ":").map(String.init)
        let server = model.servers.first
        switch parts.first {
        case "library":
            select(.library)
        case "server":
            if let server { path.append(Route.server(server.id)) }
        case "grid":
            // 打开第一台服务器的第一个媒体库海报墙。
            select(.library)
            for _ in 0..<60 where server?.libraries.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            if let server, let library = server.libraries.first {
                path.append(Route.library(serverID: server.id, library: library))
            }
        case "settings":
            try? await Task.sleep(for: .seconds(1))
            openSettings()
        case "detail":
            let itemID = parts.dropFirst().first ?? Self.defaultDebugDetailItemID
            if let server, let item = try? await server.client.item(itemID) {
                path.append(Route.detail(DetailTarget(tmdb: item.tmdbRef, serverID: server.id, item: item)))
            }
        case "series", "movie":
            // 等资源库片目读完，打开第 N 部（默认第一部）有 TMDB 编号的剧集或电影。
            let kind: EmbyItem.Kind = parts[0] == "series" ? .series : .movie
            for _ in 0..<60 where server?.catalog.isEmpty ?? true { try? await Task.sleep(for: .seconds(1)) }
            let items = (server?.catalog ?? []).filter { $0.kind == kind && $0.tmdbRef != nil }
            let index = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            if let server, items.indices.contains(index) {
                let item = items[index]
                path.append(Route.detail(DetailTarget(tmdb: item.tmdbRef, serverID: server.id, item: item)))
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
                    prepared = model.takePreparedPlayback(serverID: server.id, itemID: match.id, resume: false)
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
                path.append(Route.detail(DetailTarget(tmdb: ref, serverID: match?.serverID, item: match?.item)))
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
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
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

/// 窗口控制区保持固定，侧边栏在它下方滑入滑出，避免收起时按钮跟着跳位。
private struct WindowChromeControls: View {
    let window: NSWindow?
    let collapsed: Bool
    let toggleSidebar: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            WindowTrafficLights(window: window)

            Button(action: toggleSidebar) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 50, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ClickablePlainButtonStyle())
            .accessibilityLabel(collapsed ? "展开侧边栏" : "收起侧边栏")

        }
        .frame(height: 32)
    }
}

// MARK: - 侧边栏

/// 照抄 Rex：搜索 / 发现 / 学习三组，每行 40 高、15 号半粗字，选中行浅白底；设置固定在最底下。
private struct Sidebar: View {
    let section: ShellSection
    let select: (ShellSection) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Color.clear
                .frame(height: 32)
                .padding(.bottom, 10)

            row("搜索", icon: "magnifyingglass", isSelected: section == .search) { select(.search) }
                .keyboardShortcut("k", modifiers: .command)
            divider

            groupLabel("发现")
            row("首页", icon: "house", isSelected: section == .home) { select(.home) }
            row("资源库", icon: "externaldrive", isSelected: section == .library,
                trailing: model.servers.isEmpty ? nil : "\(model.servers.count)") { select(.library) }
            divider

            groupLabel("学习")
            row("在学", icon: "play.rectangle", isSelected: section == .comingSoon("在学")) { select(.comingSoon("在学")) }
            row("生词本", icon: "book.closed", isSelected: section == .comingSoon("生词本")) { select(.comingSoon("生词本")) }
            row("收藏的句子", icon: "text.quote", isSelected: section == .comingSoon("收藏的句子")) { select(.comingSoon("收藏的句子")) }
            row("学习日历", icon: "calendar", isSelected: section == .comingSoon("学习日历")) { select(.comingSoon("学习日历")) }

            Spacer(minLength: 16)
            SettingsLink { rowLabel("设置", icon: "gearshape", isSelected: false, trailing: nil) }
                .buttonStyle(ClickablePlainButtonStyle())
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 18)
        .frame(maxHeight: .infinity, alignment: .top)
        .rexSidebarPanel()
    }

    private var divider: some View {
        Rectangle().fill(RexChrome.separator.color).frame(height: 1)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(RexChrome.inkTertiary.color)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 6)
    }

    private func row(_ title: String, icon: String, isSelected: Bool, trailing: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(title, icon: icon, isSelected: isSelected, trailing: trailing) }
            .buttonStyle(ClickablePlainButtonStyle())
    }

    private func rowLabel(_ title: String, icon: String, isSelected: Bool, trailing: String?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 17)).frame(width: 22)
            Text(title)
            Spacer()
            if let trailing {
                Text(trailing).font(.system(size: 12, weight: .medium)).foregroundStyle(RexChrome.inkTertiary.color)
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(isSelected ? RexChrome.rowSelected.color : .clear,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
    }
}

// MARK: - 通用小组件

struct ComingSoonView: View {
    let title: String
    @Environment(\.contentLeadingInset) private var inset

    var body: some View {
        ContentUnavailableView(title, systemImage: "sparkles", description: Text("学习功能正在开发中，接入字幕剧本后开放。"))
            .padding(.leading, inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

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
        let minutes = Int(Ticks.seconds(ticks) / 60)
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟"
    }

    var remainingMinutes: Int? {
        guard let total = runTimeTicks, total > 0, let pos = userData?.playbackPositionTicks, pos > 0 else { return nil }
        return max(1, Int(Ticks.seconds(total - pos) / 60))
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

/// 资源库里的一张卡片：单集和「继续观看」直接播，剧集和电影进详情。所属服务器从环境里取。
struct ItemCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.embyClient) private var client
    @Environment(\.embyServerID) private var serverID
    @Environment(\.openWindow) private var openWindow
    let item: EmbyItem
    var landscape = false

    private var play: PlayAction { PlayAction(openWindow: openWindow, model: model, serverID: serverID) }

    var body: some View {
        Group {
            if landscape || item.kind == .episode {
                Button { play(item) } label: { card }
            } else {
                NavigationLink(value: Route.detail(DetailTarget(tmdb: item.tmdbRef, serverID: serverID, item: item))) { card }
            }
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .contextMenu {
            if item.isPlayable {
                Button("播放") { play(item) }
                Button("从头播放") { play(item, resume: false) }
            }
        }
    }

    /// 横版卡片和首页「继续观看」一致：先取横版背景图，没有再退到缩略图，避免单集的竖版主图。
    private var landscapeImageURL: URL? {
        guard landscape else { return nil }
        return client?.imageURL(for: item, type: .backdrop, maxWidth: 640)
            ?? client?.imageURL(for: item, type: .thumb, maxWidth: 640)
    }

    private var card: some View {
        MediaCard(title: item.cardTitle,
                  code: item.kind == .episode ? item.episodeCode : nil,
                  subtitle: landscape ? [item.remainingText ?? (item.progress == nil ? "下一集" : nil),
                                      item.kind == .movie ? "电影" : nil].compactMap { $0 }.joined(separator: " · ")
                      : (item.kind == .episode ? item.name : item.productionYear.map(String.init)),
                  imageURL: landscapeImageURL ?? client?.imageURL(for: item, type: .primary, maxWidth: 360),
                  progress: item.progress, isPlayed: item.isPlayed)
    }
}
