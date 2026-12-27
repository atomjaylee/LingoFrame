import DesignSystem
import LearningCore
import MediaServerKit
import PlaybackKit
import SwiftUI
import Workspace

@MainActor
final class PlayerWindowController: NSObject, NSWindowDelegate {
    static let shared = PlayerWindowController()
    private(set) var window: NSWindow?
    private let widthKey = "player.windowWidth"
    private var preferredWidth: CGFloat { UserDefaults.standard.double(forKey: widthKey) }
    private var videoSize = CGSize.zero
    private weak var studyPanel: NSWindow?
    private var frameBeforeStudy: CGRect?
    private var resizeDrag: VideoWindowSizing.Drag?
    private weak var model: AppModel?

    func show(model: AppModel) {
        self.model = model
        if window == nil {
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let initial = VideoWindowSizing.frame(for: CGSize(width: 16, height: 9), in: screen, preferredWidth: preferredWidth)
            let window = NSWindow(contentRect: initial,
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.backgroundColor = .black
            window.hasShadow = true
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.isReleasedWhenClosed = false
            window.minSize = VideoWindowSizing.minimum
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.delegate = self
            self.window = window
        }
        if window?.contentViewController == nil {
            layout()
            window?.contentViewController = NSHostingController(
                rootView: AnyView(PlayerWindowHost().ignoresSafeArea().appEnvironment(model))
            )
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func fitVideo(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != videoSize else { return }
        videoSize = size
        layout()
    }

    func resetWidth() {
        UserDefaults.standard.removeObject(forKey: widthKey)
        layout()
    }

    func attachStudyPanel(_ panel: NSWindow) {
        guard studyPanel !== panel else { return }
        frameBeforeStudy = window?.frame
        studyPanel = panel
        layout()
    }

    func detachStudyPanel(_ panel: NSWindow) {
        guard studyPanel === panel else { return }
        studyPanel = nil
        layout(previous: frameBeforeStudy)
        frameBeforeStudy = nil
    }

    private func layout(previous: CGRect? = nil) {
        guard let window, !window.styleMask.contains(.fullScreen), !window.inLiveResize,
              let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let video = videoSize == .zero ? CGSize(width: 16, height: 9) : videoSize
        let frame = VideoWindowSizing.frame(for: video, in: visible, preferredWidth: preferredWidth,
                                            previous: previous ?? window.frame, panelWidth: studyPanel?.frame.width ?? 0)
        if frame != .zero, frame != window.frame { window.setFrame(frame, display: true) }
        if let panel = studyPanel {
            let x = min(frame.maxX + VideoWindowSizing.panelGap, visible.maxX - panel.frame.width)
            let y = max(visible.minY, min(frame.maxY, visible.maxY) - panel.frame.height)
            panel.setFrameOrigin(NSPoint(x: max(visible.minX, x), y: y))
        }
    }

    // 只记录用户拖动的宽度，自动适配、面板让位和全屏切换都不覆盖偏好。
    func windowWillStartLiveResize(_ notification: Notification) {
        guard let window else { return }
        // 拖动开始通知可能晚于鼠标移动，必须使用触发事件的位置，不能重新读取实时指针。
        let down = window.currentEvent
        let pointer = down?.type == .leftMouseDown ? down?.locationInWindow : nil
        resizeDrag = VideoWindowSizing.Drag(start: window.frame.size, pointer: pointer)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let screen = sender.screen, !sender.styleMask.contains(.fullScreen) else { return frameSize }
        return resizeDrag?.size(for: frameSize, video: videoSize, screen: screen.visibleFrame.size) ?? frameSize
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        defer { resizeDrag = nil }
        guard let window, let resizeDrag, abs(window.frame.width - resizeDrag.start.width) > 1,
              !window.styleMask.contains(.fullScreen) else { return }
        if videoSize.width > 0, let screen = window.screen,
           window.minSize.width * videoSize.height / videoSize.width > screen.visibleFrame.height { return }
        UserDefaults.standard.set(window.frame.width, forKey: widthKey)
        frameBeforeStudy = nil
        // 普通窗口松手时直接保留系统给出的尺寸，不再取整后重设一遍。
        if studyPanel != nil { layout() }
    }

    func windowDidExitFullScreen(_ notification: Notification) { layout() }
    func windowDidChangeScreen(_ notification: Notification) {
        if window?.screen != nil { layout() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        // 原生窗口关闭不会销毁托管视图；主动结束会话并移除旧视图，重开时重新执行加载任务。
        model?.activeSession?.close()
        model?.activeSession = nil
        closing.contentViewController = nil
        studyPanel = nil
        frameBeforeStudy = nil
        resizeDrag = nil
        videoSize = .zero
    }
}

private struct PlayerWindowHost: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        PlayerWindow(request: model.playRequest, requestRevision: model.playRequestRevision)
    }
}

extension PlaybackSession {
    var title: String {
        item?.cardTitle ?? localURL?.deletingPathExtension().lastPathComponent ?? ""
    }

    /// 窗口标题，照 Infuse：「黄石 - 第 1 季 · 第 1 集 - 拂晓」，电影就是片名。
    var windowTitle: String {
        guard let item, item.kind == .episode else { return title }
        var parts = [item.seriesName ?? title]
        let numbers = [item.parentIndexNumber.map { "第 \($0) 季" }, item.indexNumber.map { "第 \($0) 集" }].compactMap { $0 }
        if !numbers.isEmpty { parts.append(numbers.joined(separator: " · ")) }
        if let name = item.name, !name.isEmpty { parts.append(name) }
        return parts.joined(separator: " - ")
    }

    var subtitle: String? {
        guard let item else { return nil }
        return item.kind == .episode ? item.cardSubtitle : item.productionYear.map(String.init)
    }

    var summary: MediaSummary? { stream.map { MediaSummary(source: $0.mediaSource) } }
}

struct PlayerWindow: View {
    let request: PlayRequest?
    let requestRevision: UInt64
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var session: PlaybackSession?

    var body: some View {
        ZStack {
            Color.black
            if let session { PlayerScreen(session: session) }
        }
        .frame(minWidth: VideoWindowSizing.minimum.width, minHeight: VideoWindowSizing.minimum.height)
        .task(id: requestRevision) {
            guard !Task.isCancelled, let request else { return }
            let serverID = request.resource?.serverID
            let prepared = request.resource.flatMap {
                model.takePreparedPlayback(serverID: $0.serverID, itemID: $0.itemID)
            }
            let s: PlaybackSession
            if let session, session.serverID == serverID {
                s = session
            } else {
                session?.close()
                s = PlaybackSession(client: model.server(serverID)?.client, serverID: serverID,
                                    engine: model.playbackEngine)
            }
            session = s
            model.activeSession = s
            if case .study = request {
                openWindow(id: WorkspaceWindows.floatingPanel, value: PanelIDs.transcript)
            }
            await s.start(request, prepared: prepared)
        }
        .onDisappear {
            guard let s = session, model.activeSession === s else { return }
            s.close()
            model.activeSession = nil
        }
    }
}

/// 播放窗口只承载视频；字幕与学习内容在独立窗口中显示，不改变主窗口尺寸。
private struct PlayerScreen: View {
    let session: PlaybackSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppModel.self) private var model
    @State private var window: NSWindow?
    @State private var keyMonitor = KeyMonitor()
    @State private var controlsVisible = true
    @State private var isScrubbing = false
    @State private var hideTask: Task<Void, Never>?
    /// 鼠标在画面上 / 在控制面板上。控制条跟着鼠标出现和消失（像 Infuse 一样）。
    @State private var mouseInside = false
    @State private var overControls = false
    @State private var overNextEpisode = false
    @State private var menuTracking = false
    @State private var showsEpisodes = false

    var body: some View {
        ZStack {
            Color.black
            PlayerSurface(engine: session.engine)
            if session.engine.state == .idle
                || (session.engine.state == .loading && session.engine.presentationSize == .zero) {
                Color.black
            }
            if let menu = session.discMenu {
                DiscMenuScreen(menu: menu, window: window)
            } else if session.openingDiscMenu {
                Color.black
                ProgressView("正在读取蓝光菜单").controlSize(.small)
                CloseButton(window: window)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                stage
                episodesDrawer
            }
        }
        .background(Color.black)
        .environment(session)
        .environment(\.colorScheme, .dark)
        .navigationTitle(session.windowTitle)
        .toolbar(.hidden, for: .windowToolbar)
        .background(WindowAccessor { window = $0 })
        .onChange(of: window) { _, window in
            guard let window else { return }
            // 整窗背景拖动会和滑块同时响应。拖窗只交给下方的画面层。
            window.isMovableByWindowBackground = false
            // 标题栏跟播放画面一样用深色。
            window.appearance = NSAppearance(named: .darkAqua)
            keyMonitor.start(window: window) { chord in
                if let menu = session.discMenu {
                    switch chord {
                    case KeyChord("escape"): menu.dismiss()
                    case KeyChord("up"): menu.key(.up)
                    case KeyChord("down"): menu.key(.down)
                    case KeyChord("left"): menu.key(.left)
                    case KeyChord("right"): menu.key(.right)
                    case KeyChord("return"), KeyChord("space"): menu.key(.enter)
                    case KeyChord("delete"): menu.topMenu()
                    case KeyChord("m"): menu.key(.popup)
                    case KeyChord("s") where menu.playingIntro: menu.skipIntro()
                    case KeyChord("w", .command): window.performClose(nil)
                    default: return false
                    }
                    return true
                }
                if session.openingDiscMenu { return false }
                if chord == KeyChord("escape"), showsEpisodes {
                    showsEpisodes = false
                    return true
                }
                guard let command = model.bindings.command(for: chord) else { return false }
                poke()
                return PlayerCommands.perform(command, session: session, study: model.study, window: window)
            }
        }
        .onDisappear { keyMonitor.stop() }
        .onChange(of: session.discMenu != nil) { _, active in
            showsEpisodes = false
            if !active { poke() }
        }
        .onChange(of: showsEpisodes) { _, _ in poke() }
        .onChange(of: isScrubbing) { _, dragging in
            if !dragging && !mouseInside { scheduleHide(after: session.engine.state == .paused ? 3.5 : 0.12) }
        }
        .onChange(of: session.item?.kind == .episode) { _, isEpisode in
            if !isEpisode { showsEpisodes = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window, note.object as? NSWindow === window { model.activeSession = session }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
            guard let window, note.object as? NSWindow === window else { return }
            mouseInside = window.contentLayoutRect.contains(window.mouseLocationOutsideOfEventStream)
            scheduleHide(after: 1.1)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            menuTracking = true
            hideTask?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            menuTracking = false
            poke()
        }
        .onChange(of: session.engine.state) { poke() }
        .onChange(of: session.engine.presentationSize, initial: true) { _, size in
            PlayerWindowController.shared.fitVideo(size)
        }
    }

    private var stage: some View {
        ZStack {
            // 单击只唤出控制栏，双击播放/暂停；按钮自己处理点击。
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture(), isEnabled: !showsEpisodes)
                .allowsWindowActivationEvents()
                .padding(.bottom, ControlBar.reservedHeight)
                .gesture(TapGesture(count: 2).onEnded {
                    poke()
                    if let command = model.bindings.command(for: Gesture(.doubleClick), on: .video) {
                        _ = PlayerCommands.perform(command, session: session, study: model.study, window: window)
                    }
                })
                .simultaneousGesture(TapGesture().onEnded {
                    poke()
                    if let command = model.bindings.command(for: Gesture(.click), on: .video) {
                        _ = PlayerCommands.perform(command, session: session, study: model.study, window: window)
                    }
                })
                .contextMenu {
                    Button("恢复默认窗口大小") { PlayerWindowController.shared.resetWidth() }
                }
            BitmapSubtitleOverlay(engine: session.engine)
                .transaction { $0.animation = nil }
                .allowsHitTesting(false)
            StatusOverlay(session: session)
            if let feedback = session.seekFeedback {
                SeekFeedbackOverlay(feedback: feedback)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .allowsHitTesting(false)
            }
            if let hud = session.hud {
                Text(hud)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .rexGlass(cornerRadius: 20)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 64)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.18), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 220)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(false)
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 96)
                .frame(maxHeight: .infinity, alignment: .top)
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(false)
            // 控制栏只改变透明度。文字字幕保持同一基线，给进度条和时间提示留出空间。
            PlaybackSubtitleOverlay(engine: session.engine)
                .transaction { $0.animation = nil }
                .padding(.horizontal, 64)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, ControlBar.reservedHeight)
            VStack(spacing: 0) {
                HStack {
                    CloseButton(window: window)
                        .onHover { overControls = $0 }
                    Spacer()
                }
                .overlay { PlayerTitle(session: session) }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .opacity(controlsVisible ? 1 : 0)
                Spacer(minLength: 0)
                ControlBar(session: session, isScrubbing: $isScrubbing, showsEpisodes: $showsEpisodes, window: window)
                    .onHover {
                        overControls = $0
                        if $0 { hideTask?.cancel() } else { scheduleHide(after: 0.7) }
                    }
                    .padding(.bottom, 10)
                    .opacity(controlsVisible ? 1 : 0)
            }
            .allowsHitTesting(controlsVisible)
            if let next = session.nextItem, session.errorMessage == nil {
                NextEpisodePrompt(session: session, next: next, isScrubbing: isScrubbing)
                    .id(next.id)
                    .onHover { inside in
                        overNextEpisode = inside
                        if inside { hideTask?.cancel() } else { scheduleHide(after: 0.7) }
                    }
                    .onDisappear { overNextEpisode = false }
                    // 避开底部字幕和时间预览，取消后留下的手动接播按钮也在同一位置。
                    .padding(.trailing, 24)
                    .padding(.top, 58)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .foregroundStyle(.white)
        .animation(.easeOut(duration: 0.16), value: controlsVisible)
        .animation(.easeOut(duration: 0.15), value: session.hud)
        .animation(.easeOut(duration: 0.15), value: session.seekFeedback)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            // 拖动边缘时鼠标反复跨过窗口边界，保持控制栏和上下渐变的可见状态。
            guard window?.inLiveResize != true else { return }
            switch phase {
            case .active:
                mouseInside = true
                if !overNextEpisode { poke() }
            case .ended:
                // 鼠标移出画面：控制条淡出（正在拖进度条时保留）。
                mouseInside = false
                scheduleHide(after: 0.12)
            }
        }
    }

    private var episodesDrawer: some View {
        GeometryReader { geometry in
            ZStack(alignment: .trailing) {
                if showsEpisodes, session.item?.kind == .episode {
                    Color.black.opacity(0.28)
                        .onTapGesture { showsEpisodes = false }
                        .transition(.opacity)
                    EpisodesPanel(onClose: { showsEpisodes = false })
                        .frame(width: min(360, geometry.size.width / 2))
                        .frame(maxHeight: .infinity)
                        .background(Color(white: 0.075).opacity(0.94))
                        .background(.ultraThinMaterial)
                        .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.12)).frame(width: 1) }
                        .shadow(color: .black.opacity(0.3), radius: 20, x: -8)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .trailing)
            .clipped()
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.92), value: showsEpisodes)
        .allowsHitTesting(showsEpisodes && session.item?.kind == .episode)
    }

    /// 暂停时多留一点时间核对落点，播放中仍在 1.1 秒后淡出。
    /// 鼠标停在控制面板上时不隐藏；暂停时只要鼠标还在画面上也不隐藏。字幕一直显示。
    private func poke() {
        if !controlsVisible { controlsVisible = true }
        scheduleHide(after: session.engine.state == .paused ? 3.5 : 1.1)
    }

    private func scheduleHide(after seconds: Double) {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, window?.inLiveResize != true, !isScrubbing, !menuTracking, !showsEpisodes else { return }
            if mouseInside {
                guard session.engine.state == .playing, !overControls else { return }
                controlsVisible = false
                NSCursor.setHiddenUntilMouseMoves(true)
            } else {
                controlsVisible = false
            }
        }
    }
}

/// 片名以整个窗口为中心，右上角的格式信息独立布局，加载完成和切换格式都不会挤动片名。
private struct PlayerTitle: View {
    let session: PlaybackSession
    @AppStorage(PlayerVideoInfo.Display.key) private var display = PlayerVideoInfo.Display.logo

    var body: some View {
        GeometryReader { geo in
            let width = min(228, geo.size.width * 0.24)
            let inset = display == .hidden ? 76 : width + 12
            ZStack(alignment: .trailing) {
                ViewThatFits(in: .horizontal) {
                    Text(session.windowTitle).fixedSize(horizontal: true, vertical: false)
                    if let episode = session.item?.episodeCode {
                        HStack(spacing: 8) {
                            Text(session.title).truncationMode(.tail)
                            Text(episode).monospacedDigit().fixedSize()
                        }
                    } else {
                        Text(session.windowTitle).truncationMode(.middle)
                    }
                }
                .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                .accessibilityLabel(session.windowTitle)
                .help(session.windowTitle)
                .padding(.horizontal, inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if display != .hidden {
                    videoInfo.frame(width: width, alignment: .trailing).allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
        }
    }

    private var videoInfo: some View {
        let info = PlayerVideoInfo(kind: session.item?.kind, source: session.stream?.mediaSource,
                                   disc: session.hasDiscMenu, bluRay: session.hasDiscMenu && session.engine.isBluRay,
                                   fileExtension: session.localURL?.pathExtension, size: session.engine.presentationSize)
        return ViewThatFits(in: .horizontal) {
            label(info, includingCodec: true)
            label(info, includingCodec: false)
        }
        .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.86))
        .lineLimit(1).minimumScaleFactor(0.85)
        .accessibilityElement(children: .combine)
    }

    private func label(_ info: PlayerVideoInfo, includingCodec: Bool) -> some View {
        let parts = [info.kind, info.resolution, includingCodec ? info.codec : nil].compactMap { $0 }
        return HStack(spacing: 10) {
            if !parts.isEmpty { Text(parts.joined(separator: "  ·  ")) }
            if let range = info.range {
                if display == .logo { RangeMark(range: range) }
                else { Text(range.title) }
            }
        }
    }
}

/// 原盘的按钮与背景共用画布，窗口黑边不参与鼠标命中。
private struct DiscMenuScreen: View {
    let menu: DiscMenuPlayer
    let window: NSWindow?
    @State private var showTools = true
    @State private var dismissal: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            DiscMenuVideo(menu: menu)
            DiscMenuGraphics(menu: menu)
            if menu.loading {
                ProgressView("正在读取原盘菜单").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            }
            HStack {
                CloseButton(window: window)
                if menu.playingIntro {
                    Text("正在播放原盘片头，稍后进入菜单")
                        .font(.system(size: 12)).lineLimit(1)
                    Button { menu.skipIntro() } label: { Label("跳过片头", systemImage: "forward.end") }
                        .help("跳过片头（S）")
                }
                if menu.interactive && !menu.playingIntro {
                    // 有些蓝光菜单只响应遥控器，鼠标点盘内图案没有反应。
                    HStack(spacing: 2) {
                        direction(.left, "chevron.left", "向左")
                        direction(.up, "chevron.up", "向上")
                        direction(.down, "chevron.down", "向下")
                        direction(.right, "chevron.right", "向右")
                        Divider().frame(height: 14)
                        Button { menu.key(.enter) } label: {
                            Text("确认").frame(width: 48, height: 28).contentShape(Rectangle())
                        }
                        .help("确认（回车）。选好设置后从盘内开始播放。")
                    }
                    .padding(3)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                }
                Spacer()
                Button { menu.topMenu() } label: { Label("主菜单", systemImage: "opticaldisc") }
                    .help("返回原盘主菜单（删除键）")
                Button { menu.key(.popup) } label: { Image(systemName: "list.bullet.rectangle") }
                    .help("弹出菜单（M）").accessibilityLabel("弹出菜单")
                Button { menu.dismiss() } label: {
                    Label(menu.atStartup ? "播放正片" : "返回正片", systemImage: menu.atStartup ? "play.fill" : "arrow.uturn.backward")
                }
                    .help("退出原盘菜单（Esc）")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 13, weight: .medium))
            .padding(12)
            .background(LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom))
            .opacity(showTools || menu.loading || menu.playingIntro ? 1 : 0)
            .allowsHitTesting(showTools || menu.loading || menu.playingIntro)
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active(let point) = phase { reveal(keep: point.y < 55) }
        }
        .onAppear { reveal(keep: false) }
        .onDisappear { dismissal?.cancel() }
    }

    private func direction(_ key: DiscMenuPlayer.Key, _ symbol: String, _ label: String) -> some View {
        Button { menu.key(key) } label: {
            Image(systemName: symbol).frame(width: 30, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel(label).help(label)
    }

    private func reveal(keep: Bool) {
        showTools = true
        dismissal?.cancel()
        if keep { return }
        dismissal = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            withAnimation(.easeOut(duration: 0.15)) { showTools = false }
        }
    }
}

/// 新片段在下层准备，出画面后才移走上层的旧画面。
private struct DiscMenuVideo: View {
    let menu: DiscMenuPlayer

    var body: some View {
        ForEach([menu.video, menu.outgoing].compactMap { $0 }, id: \.discMenuID) { PlayerSurface(engine: $0) }
    }
}

private extension NativePlayerEngine {
    var discMenuID: ObjectIdentifier { ObjectIdentifier(self) }
}

/// 菜单动画每秒刷新几十次。单独成一个视图，视频层和工具栏不用跟着重算。
private struct DiscMenuGraphics: View {
    let menu: DiscMenuPlayer

    var body: some View {
        ZStack {
            if let background = menu.background {
                Image(decorative: background, scale: 1).resizable()
                    .aspectRatio(menu.showingDVDStill ? menu.overlay.map { CGFloat($0.width) / CGFloat($0.height) } : nil,
                                 contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let overlay = menu.overlay {
                GeometryReader { proxy in
                    Image(decorative: overlay, scale: 1).resizable()
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let point) = phase { pointAt(point, size: proxy.size, click: false) }
                        }
                        .onTapGesture { point in pointAt(point, size: proxy.size, click: true) }
                }
                .aspectRatio(CGFloat(overlay.width) / CGFloat(overlay.height), contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func pointAt(_ point: CGPoint, size: CGSize, click: Bool) {
        menu.pointer(x: point.x / size.width, y: point.y / size.height, click: click)
    }
}

private struct SeekFeedbackOverlay: View {
    let feedback: SeekFeedback

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 7) {
                Image(systemName: symbolName)
                    .font(.system(size: 30, weight: .medium))
                Text(feedback.direction == .forward ? "前进 \(feedback.seconds) 秒" : "后退 \(feedback.seconds) 秒")
                    .font(.system(size: 14, weight: .semibold))
            }
            .frame(width: 128, height: 88)
            .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 12, y: 5)
            .position(x: geometry.size.width * (feedback.direction == .forward ? 0.72 : 0.28),
                      y: geometry.size.height * 0.48)
        }
    }

    private var symbolName: String {
        let prefix = feedback.direction == .forward ? "goforward" : "gobackward"
        return [5, 10, 15, 30, 45, 60, 75, 90].contains(feedback.seconds)
            ? "\(prefix).\(feedback.seconds)" : prefix
    }
}

// MARK: - 状态层：加载中、出错、播放结束

private struct StatusOverlay: View {
    let session: PlaybackSession
    @Environment(\.theme) private var theme
    private enum WaitNotice { case delayed, timedOut }
    @State private var waitNotice: WaitNotice?

    var body: some View {
        let engine = session.engine
        let state = engine.state
        if let message = session.errorMessage ?? state.failureMessage {
            card {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 32))
                Text("无法播放").themedFont(.title2)
                Text(session.failureReason?.suggestion ?? PlaybackSession.playbackErrorText(message))
                    .themedFont(.body).foregroundStyle(theme.colors.inkMuted.color)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
                Button { Task { await session.retry() } } label: { Text("重试").frame(minWidth: 160) }
                    .buttonStyle(RexPrimaryButtonStyle())
                    .padding(.top, theme.metrics.space(2))
                if let next = session.nextItem {
                    Button { Task { await session.play(itemID: next.id, resume: false) } } label: {
                        Label("播放下一集", systemImage: "forward.end.fill").frame(minWidth: 160)
                    }
                    .buttonStyle(RexTextButtonStyle())
                }
            }
        } else if state != .ended && (state == .idle || engine.isWaitingForMedia) {
            let stalled = session.waitingForRemoteMedia
            let buffering = engine.isBuffering && !engine.isSeeking && !engine.isPrerolling
            ZStack {
                if stalled, let waitNotice {
                    card {
                        if waitNotice == .timedOut {
                            Text("等待片源超时，仍在尝试连接…").themedFont(.body)
                        } else {
                            Text(engine.isSeeking ? "跳转时间较长，正在等待片源…" : "播放暂时中断，正在等待片源…")
                                .themedFont(.body)
                        }
                        Button("重试") { Task { await session.retry() } }.buttonStyle(RexPrimaryButtonStyle())
                    }
                } else {
                    DelayedLoadingOverlay(label: engine.isSeeking ? "正在定位…" : buffering ? "正在缓冲…" : "正在加载…",
                                          bufferingPosition: buffering ? engine.currentTime : nil)
                }
            }
            .task(id: stalled ? engine.currentTime : nil) {
                waitNotice = nil
                guard stalled else { return }
                do {
                    try await Task.sleep(for: .seconds(8))
                    waitNotice = .delayed
                    // 不抢先关闭仍在重连的内核，恢复后画面可以直接继续。
                    try await Task.sleep(for: .seconds(22))
                    waitNotice = .timedOut
                } catch { return }
            }
            .onDisappear { waitNotice = nil }
        } else if state == .ended, session.nextItem == nil {
            card {
                Text("播放完毕").themedFont(.title2)
                Button { Task { await session.replay() } } label: { PrimaryButtonLabel("重新播放", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(RexPrimaryButtonStyle())
                    .padding(.top, theme.metrics.space(2))
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: theme.metrics.space(2)) { content() }
            .foregroundStyle(theme.colors.ink.color)
            .padding(theme.metrics.space(8))
            .background(theme.colors.popoverFill.color, in: RoundedRectangle(cornerRadius: theme.metrics.radiusXl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: theme.metrics.radiusXl, style: .continuous)
                .strokeBorder(theme.colors.glassStroke.color, lineWidth: 1))
    }
}

/// 最后十秒跟随播放进度。自动连播只由真正的播放结束触发，不截掉片尾。
private struct NextEpisodePrompt: View {
    let session: PlaybackSession
    let next: EmbyItem
    let isScrubbing: Bool
    @State private var cancelled = false
    @State private var advancing = false
    @State private var showedCountdown = false
    @State private var fallbackSeconds = 10

    var body: some View {
        let engine = session.engine
        let ended = engine.state == .ended
        let left = engine.duration - engine.currentTime
        let inTail = engine.state.isActive && engine.duration > 0 && left >= 0 && left <= 10
        let available = !isScrubbing && !engine.isSeeking && engine.isPlayingFeature
        Group {
            if available && !advancing && (ended || (inTail && !cancelled)) {
                button(seconds: ended ? (showedCountdown ? 1 : fallbackSeconds) : max(1, Int(left.rounded(.up))))
                    .onAppear { if !ended { showedCountdown = true } }
                    .transition(.opacity)
            }
        }
        .task(id: ended && available && !cancelled) {
            guard ended, available, !cancelled else { return }
            // 片长未知或直到播完才查到下一集时，仍给用户十秒取消。
            if !showedCountdown {
                fallbackSeconds = 10
                while fallbackSeconds > 0 {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    fallbackSeconds -= 1
                }
            }
            guard !Task.isCancelled, !cancelled, engine.state == .ended else { return }
            advance()
        }
    }

    private func advance() {
        guard !advancing else { return }
        advancing = true
        let current = session.item?.id
        Task {
            guard session.item?.id == current, session.nextItem?.id == next.id else { return }
            await session.play(itemID: next.id, resume: false)
        }
    }

    private func cancel() {
        guard !cancelled, !advancing else { return }
        cancelled = true
        session.flash("已取消本次连播")
    }

    private func button(seconds: Int) -> some View {
        HStack(spacing: 0) {
            Button(action: advance) {
                HStack(spacing: 7) {
                    Image(systemName: "play.fill").font(.system(size: 11))
                    Text(["下一集", next.episodeCode].compactMap { $0 }.joined(separator: " "))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if !cancelled {
                        Text("\(seconds) 秒")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 32, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 13)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .help(["立即播放", next.episodeCode, next.name].compactMap { $0 }.joined(separator: " "))
            if !cancelled {
                Rectangle().fill(.white.opacity(0.24)).frame(width: 1, height: 14)
                Button(action: cancel) {
                    Text("取消").font(.system(size: 12, weight: .medium))
                        .frame(width: 48, height: 36).contentShape(Rectangle())
                }
                .simultaneousGesture(DragGesture(minimumDistance: 0).onEnded { gesture in
                    if CGRect(x: 0, y: 0, width: 48, height: 36).contains(gesture.location) { cancel() }
                })
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("取消自动连播")
                .help("取消本次连播（Esc）")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 10))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.16), lineWidth: 1).allowsHitTesting(false))
        .clickablePointer()
    }
}

/// 缓存内的瞬时跳转不闪圈；真正等待网络或解码时才显示，并在恢复后立即移除。
private struct DelayedLoadingOverlay: View {
    let label: String
    var bufferingPosition: Double?
    @State private var visible = false

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(.white)
            Text(label).font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 15)
        .frame(height: 42)
        .background(.black.opacity(0.24), in: Capsule())
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        .opacity(visible ? 1 : 0)
        .animation(.easeOut(duration: 0.14), value: visible)
        .task(id: bufferingPosition) {
            // 送显恢复后内核仍可能标记为缓冲。只在画面确实停住时提示，起播和跳转仍及时反馈。
            visible = false
            do { try await Task.sleep(for: .milliseconds(bufferingPosition == nil ? 120 : 500)) } catch { return }
            visible = true
        }
    }
}

private extension PlaybackFailureReason {
    var suggestion: String {
        switch self {
        case .network: "无法连接片源，请检查网络后重试。"
        case .accessDenied: "服务器拒绝访问，请检查登录状态和播放权限。"
        case .missing: "找不到片源，请检查资源库中的文件是否还在。"
        case .busy: "服务器繁忙或限制了请求次数，请稍后重试。"
        case .unsupported: "当前设备无法播放这种格式，请更换片源。"
        case .certificate: "无法验证服务器证书，请检查服务器配置。"
        case .storage: "磁盘空间不足，请释放空间后重试。"
        }
    }
}

extension PlaybackState {
    var failureMessage: String? {
        if case .failed(let message) = self { message } else { nil }
    }
}

// MARK: - 关闭按钮

/// 播放窗口左上角的关闭按钮。
private struct CloseButton: View {
    let window: NSWindow?
    @State private var hovering = false

    var body: some View {
        Button { window?.performClose(nil) } label: {
            HStack(spacing: 6) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                Text("关闭").font(.system(size: 12, weight: .medium))
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(height: 27)
            .background(.black.opacity(hovering ? 0.24 : 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.white.opacity(hovering ? 0.22 : 0.13), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickablePointer()
        .onHover { hovering = $0 }
        .hoverTransition(value: hovering)
        .keyboardShortcut("w", modifiers: .command)
        .help("关闭播放窗口（⌘W）")
    }
}

// MARK: - 控制面板

/// 经典双行控制器：上排进度，下排音量、居中播放和右侧设置。
private struct ControlBar: View {
    // 两排控件、时间气泡和留白都不参与拖窗，控制栏淡入淡出时边界保持不变。
    static let reservedHeight: CGFloat = 114

    let session: PlaybackSession
    @Binding var isScrubbing: Bool
    @Binding var showsEpisodes: Bool
    let window: NSWindow?
    @Environment(\.openWindow) private var openWindow
    @State private var speedHovered = false

    private var engine: NativePlayerEngine { session.engine }

    var body: some View {
        let isEpisode = session.item?.kind == .episode
        VStack(spacing: 6) {
            HStack(spacing: 14) {
                TimeText(engine: engine, showsDuration: false)
                Scrubber(session: session, isScrubbing: $isScrubbing)
                TimeText(engine: engine, showsDuration: true)
            }
            GeometryReader { geometry in
                let compact = geometry.size.width < (isEpisode && session.hasDiscMenu ? 1010 : 860)
                let leadingDiscControls = isEpisode && session.hasDiscMenu && geometry.size.width < 810
                ZStack {
                    HStack(spacing: 6) {
                        PlayerControlButton(image: Image(systemName: engine.isMuted ? "speaker.slash.fill" : engine.volume == 0 ? "speaker.fill" : "speaker.wave.2.fill"),
                                            size: 16, label: engine.isMuted ? "取消静音" : "静音") {
                            session.toggleMute()
                        }
                        ThinSlider(value: Binding(get: { engine.isMuted ? 0 : Double(engine.volume) },
                                                  set: { session.setVolume(Float($0)) }))
                            .frame(width: compact ? 70 : 120)
                            .accessibilityElement()
                            .accessibilityLabel("音量")
                            .accessibilityValue(engine.isMuted ? "已静音" : "\(Int((engine.volume * 100).rounded()))%")
                            .accessibilityAdjustableAction { direction in
                                let volume = engine.isMuted ? 0 : engine.volume
                                switch direction {
                                case .increment: session.setVolume(volume + 0.05)
                                case .decrement: session.setVolume(volume - 0.05)
                                @unknown default: break
                                }
                            }
                        if leadingDiscControls { discControls }
                        Spacer()
                    }
                    HStack(spacing: compact ? 4 : 14) {
                        if isEpisode {
                            icon("backward.end.fill", size: 17, label: "上一集") {
                                if let prev = session.previousItem { Task { await session.play(itemID: prev.id, resume: true) } }
                            }
                            .disabled(session.previousItem == nil)
                            .opacity(session.previousItem == nil ? 0.35 : 1)
                        }
                        icon("gobackward.10", size: 20, label: "后退 10 秒（⇧←）") { session.seek(by: -10) }
                        PlayerControlButton(image: Image(systemName: engine.state == .playing ? "pause.fill" : "play.fill"), size: 22,
                                            label: engine.state == .playing ? "暂停（空格）" : "播放（空格）",
                                            prominent: true) { session.togglePlay() }
                        icon("goforward.10", size: 20, label: "前进 10 秒（⇧→）") { session.seek(by: 10) }
                        if isEpisode {
                            icon("forward.end.fill", size: 17, label: "下一集") {
                                if let next = session.nextItem { Task { await session.play(itemID: next.id, resume: true) } }
                            }
                            .disabled(session.nextItem == nil)
                            .opacity(session.nextItem == nil ? 0.35 : 1)
                        }
                    }
                    HStack(spacing: compact ? 2 : 8) {
                        Spacer()
                        if !leadingDiscControls { discControls }
                        speedMenu(compact: compact)
                        if !compact { separator }
                        if !engine.audioOptions.isEmpty { audioTrackMenu }
                        if !engine.subtitleOptions.isEmpty { subtitleTrackMenu }
                        if !compact { separator }
                        let fullScreen = window?.styleMask.contains(.fullScreen) == true
                        icon(fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", size: 16,
                             label: fullScreen ? "退出全屏（回车）" : "全屏（回车）") {
                            window?.toggleFullScreen(nil)
                        }
                        if session.hasEnglishSubtitle {
                            PlayerControlButton(image: Image(systemName: "translate"), size: 15, label: "打开字幕与学习") {
                                openWindow(id: WorkspaceWindows.floatingPanel, value: PanelIDs.transcript)
                            }
                        }
                        if isEpisode, !session.siblings.isEmpty {
                            PlayerControlButton(image: Image("EpisodePlaylist"), size: 17, label: "选集") {
                                showsEpisodes.toggle()
                            }
                        }
                    }
                }
                .frame(height: 44)
            }
            .frame(height: 44)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 32)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func icon(_ name: String, size: Double, label: String, action: @escaping () -> Void) -> some View {
        PlayerControlButton(image: Image(systemName: name), size: size, label: label, action: action)
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.24)).frame(width: 1, height: 18)
    }

    private func speedMenu(compact: Bool) -> some View {
        Menu { rateOptions } label: {
            HStack(spacing: 5) {
                Text(engine.rate == engine.rate.rounded() ? String(format: "%.1f×", engine.rate)
                     : String(format: "%g×", engine.rate))
                    .monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .frame(width: compact ? 46 : 64, height: 34)
            .background(.white.opacity(speedHovered ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
        .onHover { speedHovered = $0 }
        .hoverTransition(value: speedHovered)
        .help("播放速度（[ 和 ] 调速度）")
        .accessibilityLabel("播放速度")
    }

    private var rateOptions: some View {
        ForEach(PlaybackSession.rateSteps, id: \.self) { rate in
            Button { session.setRate(rate) } label: {
                if abs(rate - engine.rate) < 0.001 { Label(String(format: "%g×", rate), systemImage: "checkmark") }
                else { Text(String(format: "%g×", rate)) }
            }
        }
    }

    @ViewBuilder private var discControls: some View {
        if session.hasDiscMenu {
            if engine.discTitles.count > 1 || engine.discChapters.count > 1 { discTitleMenu }
            icon("opticaldisc", size: 18, label: "原盘菜单") { session.openDiscMenu() }
                .disabled(!engine.state.isActive)
        }
    }

    private var discTitleMenu: some View {
        Menu {
            if engine.discTitles.count > 1 {
                Picker("标题", selection: Binding<Int?>(
                    get: { engine.selectedDiscTitleID },
                    set: { if let id = $0 { session.selectDiscTitle(id) } }
                )) {
                    // 防拷贝原盘可能有上百个标题，只列最长的一批。
                    ForEach(engine.discTitles.prefix(30)) { title in
                        Text("\(title.id == 0 ? "正片" : "标题 \(title.id + 1)")  \(Self.clock(title.duration))")
                            .tag(Optional(title.id))
                    }
                }
                .pickerStyle(.inline)
            }
            if engine.discChapters.count > 1 {
                Menu("章节") {
                    ForEach(engine.discChapters) { chapter in
                        Button("第 \(chapter.id + 1) 章  \(Self.clock(chapter.start))") {
                            engine.selectDiscChapter(chapter.id)
                        }
                    }
                }
            }
        } label: {
            HoverControlIcon(systemName: "list.and.film", size: 16)
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
        .disabled(!engine.state.isActive)
        .help("原盘标题与章节")
        .accessibilityLabel("原盘标题与章节")
    }

    private static func clock(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds < 3600 ? .minuteSecond : .hourMinuteSecond
        return Duration.seconds(max(0, seconds).rounded()).formatted(.time(pattern: pattern))
    }

    private var audioOptions: some View {
        Picker("音轨", selection: Binding<Int?>(
            get: { engine.selectedAudioID },
            set: { if let id = $0 { engine.selectAudio(id) } }
        )) {
            ForEach(engine.audioOptions) { option in
                Text(option.title).tag(Optional(option.id))
            }
        }
        .pickerStyle(.inline)
    }

    private var audioTrackMenu: some View {
        Menu { audioOptions } label: {
            HoverControlIcon(systemName: "waveform", size: 16)
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
        .help("当前音轨：" + (engine.audioOptions.first { $0.id == engine.selectedAudioID }?.title ?? "未选择"))
        .accessibilityLabel("选择音轨")
    }

    private var currentSubtitleID: Int? {
        engine.selectedSubtitleID
    }

    private var subtitleOptions: some View {
        Picker("字幕", selection: Binding<Int?>(
            get: { currentSubtitleID },
            set: { session.selectPlaybackSubtitle($0) }
        )) {
            Text("关闭").tag(nil as Int?)
            ForEach(engine.subtitleOptions) { option in
                Text(option.title).tag(Optional(option.id))
            }
        }
        .pickerStyle(.inline)
    }

    private var subtitleTrackMenu: some View {
        Menu {
            subtitleOptions
            if engine.hasStyledSubtitleTrack {
                Divider()
                Picker("字幕样式", selection: Binding(
                    get: { engine.usesOriginalSubtitleStyle },
                    set: { engine.usesOriginalSubtitleStyle = $0 }
                )) {
                    Text("原字幕样式").tag(true)
                    Text("统一样式").tag(false)
                }
                .pickerStyle(.inline)
            }
        } label: {
            HoverControlIcon(systemName: "captions.bubble.fill", size: 16)
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
        .help("当前字幕：" + (engine.subtitleOptions.first { $0.id == currentSubtitleID }?.title ?? "关闭"))
        .accessibilityLabel("选择字幕")
    }

}

private struct PlayerControlButton: View {
    let image: Image
    let size: Double
    let label: String
    var prominent = false
    var foreground: Color = .white
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            image
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: prominent ? 42 : 34, height: prominent ? 42 : 34)
                .background(.white.opacity(hovering ? 0.2 : prominent ? 0.12 : 0), in: Circle())
                .contentShape(Circle())
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
        }
        .buttonStyle(.plain).clickablePointer()
        .onHover { hovering = $0 && isEnabled }
        .onChange(of: isEnabled) { _, enabled in if !enabled { hovering = false } }
        .hoverTransition(value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct HoverControlIcon: View {
    let systemName: String
    let size: Double
    @State private var hovering = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .semibold))
            .frame(width: 34, height: 34)
            .background(.white.opacity(hovering ? 0.2 : 0), in: Circle())
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .hoverTransition(value: hovering)
    }
}

/// 细滑块：4 点高的轨道 + 16 点白色圆点，用于音量。
private struct ThinSlider: View {
    @Binding var value: Double

    var body: some View {
        GeometryReader { geo in
            let v = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: 4)
                Capsule().fill(.white).frame(width: max(4, geo.size.width * v), height: 4)
                Circle().fill(.white).frame(width: 16, height: 16).shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                    .offset(x: geo.size.width * v - 8)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in value = min(max(g.location.x / geo.size.width, 0), 1) })
            .allowsWindowActivationEvents()
        }
        .frame(height: 30)
    }
}

/// 主字幕、副字幕两个选择菜单，控制条和信息面板共用。
struct SubtitleTrackMenus: View {
    let session: PlaybackSession

    var body: some View {
        Menu("主字幕：\(session.primarySubtitle?.title ?? "无")") {
            Button("无") { session.selectPrimarySubtitle(nil) }
            ForEach(session.subtitleOptions) { option in
                Button(option.title) { session.selectPrimarySubtitle(option) }
            }
        }
        Menu("副字幕：\(session.secondarySubtitle?.title ?? "无")") {
            Button("无") { session.selectSecondarySubtitle(nil) }
            ForEach(session.subtitleOptions) { option in
                Button(option.title) { session.selectSecondarySubtitle(option) }
            }
        }
    }
}

/// 进度条：两端圆的胶囊，悬停时加粗并显示拖动点。播放时间每 0.5 秒变一次，只让这个小视图刷新。
private struct Scrubber: View {
    let session: PlaybackSession
    private var engine: NativePlayerEngine { session.engine }
    @Binding var isScrubbing: Bool
    @State private var dragValue: Double = 0
    @State private var hoverPosition: CGFloat?
    @State private var seekTask: Task<Void, Never>?
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ranges = PlaybackSession.scrubberRanges(engine.bufferedRanges, duration: engine.duration)
        GeometryReader { geo in
            let duration = max(engine.duration, 1)
            let width = max(1, geo.size.width)
            let played = min(max((isScrubbing ? dragValue : engine.currentTime) / duration, 0), 1)
            let playhead = width * CGFloat(played)
            let trackHeight: CGFloat = hoverPosition != nil || isScrubbing ? 6 : 4
            let thumbRadius: CGFloat = 8
            ZStack(alignment: .leading) {
                // 不透出影片底色，亮场和暗场都能区分已播放、已缓存和未读区域。
                Capsule().fill(Color(white: 0.20)).frame(height: trackHeight)
                    .shadow(color: .black.opacity(0.35), radius: 1)
                ForEach(ranges, id: \.lowerBound) { range in
                    let start = width * CGFloat(range.lowerBound / duration)
                    let end = width * CGFloat(range.upperBound / duration)
                    Capsule().fill(Color(white: 0.55))
                        .frame(width: end - start, height: trackHeight)
                        .animation(reduceMotion || isScrubbing || engine.isSeeking ? nil : .linear(duration: 0.2), value: range.upperBound)
                        .offset(x: start)
                }
                if played > 0 {
                    Capsule().fill(theme.colors.accentAmber.color)
                        .frame(width: max(trackHeight, playhead), height: trackHeight)
                }
                Circle().fill(.white).frame(width: thumbRadius * 2, height: thumbRadius * 2)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                    .offset(x: playhead - thumbRadius)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                if let position = isScrubbing ? played : hoverPosition {
                    let time = position * duration
                    let cached = !engine.isSeeking && engine.bufferedRanges.contains { $0.lowerBound <= time && time < $0.upperBound }
                    let tipWidth: CGFloat = cached ? 128 : 78
                    Text(TimeFormat.clock(time) + (cached ? " · 已缓存" : ""))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .frame(width: tipWidth, height: 22)
                        .background(.black.opacity(0.8), in: Capsule())
                        .offset(x: max(0, min(width - tipWidth, position * width - tipWidth / 2)), y: -18)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                if case .active(let point) = phase {
                    hoverPosition = min(max(point.x / width, 0), 1)
                } else {
                    hoverPosition = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    seekTask?.cancel()
                    seekTask = nil
                    isScrubbing = true
                    dragValue = min(max(g.location.x / width, 0), 1) * duration
                }
                .onEnded { gesture in
                    let position = min(max(gesture.location.x / width, 0), 1)
                    let target = position * duration
                    dragValue = target
                    // 按住鼠标时可能没有新的悬停事件，松手后不能再显示拖动起点。
                    hoverPosition = CGRect(origin: .zero, size: geo.size).contains(gesture.location) ? position : nil
                    // 缓存区点按可加速续播，普通视频和蓝光都按选中的时间定位。
                    let dragged = abs(gesture.translation.width) >= 3
                    seekTask = Task {
                        guard !Task.isCancelled else { return }
                        await session.scrub(to: target, dragged: dragged)
                        guard !Task.isCancelled else { return }
                        isScrubbing = false
                        seekTask = nil
                    }
                })
        }
        .frame(height: 30)
        .allowsWindowActivationEvents()
        .onDisappear {
            seekTask?.cancel()
            isScrubbing = false
        }
        .disabled(engine.duration <= 0)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: session.seek(by: 10)
            case .decrement: session.seek(by: -10)
            @unknown default: break
            }
        }
        .accessibilityValue("\(TimeFormat.clock(engine.currentTime)) / \(TimeFormat.clock(engine.duration))，\(cachedRangeDescription(ranges))")
    }

    private func cachedRangeDescription(_ ranges: [BufferedRange]) -> String {
        ranges.isEmpty ? "暂无可快速跳转的缓存" : ranges.map {
            "缓存 \(TimeFormat.clock($0.lowerBound)) 至 \(TimeFormat.clock($0.upperBound))"
        }.joined(separator: "，")
    }
}

private struct TimeText: View {
    let engine: NativePlayerEngine
    let showsDuration: Bool

    var body: some View {
        Text(TimeFormat.clock(showsDuration ? engine.duration : engine.currentTime))
            .font(.system(size: 12, weight: .semibold))
            .monospacedDigit()
            .frame(width: 60, alignment: showsDuration ? .trailing : .leading)
    }
}
