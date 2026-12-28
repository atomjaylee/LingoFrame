import DesignSystem
import LearningCore
import MediaServerKit
import PlaybackKit
import SwiftUI
import TMDBKit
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

    var windowTitle: String {
        guard let item else { return title }
        if let stream, let name = PlayerVideoInfo.fileName(for: item, source: stream.mediaSource) { return name }
        return item.displayName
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
    @State private var overHeader = false
    @State private var barFrame = CGRect.zero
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
                GeometryReader { geometry in
                    stage(windowWidth: geometry.size.width)
                }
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
            window.acceptsMouseMovedEvents = true
            keyMonitor.start(window: window, mouseMoved: pointerMoved) { chord in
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
        .onDisappear {
            hideTask?.cancel()
            keyMonitor.stop()
        }
        .onChange(of: session.discMenu != nil) { _, active in
            showsEpisodes = false
            if !active { poke() }
        }
        .onChange(of: showsEpisodes) { _, _ in poke() }
        .onChange(of: isScrubbing) { _, dragging in
            if !dragging { scheduleHide(after: mouseInside ? 1.1 : 0.04) }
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
            if controlsVisible { poke() }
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

    private func stage(windowWidth: CGFloat) -> some View {
        let drawerWidth = min(360, windowWidth / 2)
        let drawerInset = showsEpisodes ? drawerWidth : 0
        let showControls = controlsVisible && !showsEpisodes
        let showTitle = !showsEpisodes && (controlsVisible || session.adjustment != nil)
        let fade: Animation = showControls ? .easeOut(duration: 0.09) : .easeInOut(duration: 0.14)
        return ZStack {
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
            if let hud = session.hud {
                Text(hud)
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .playerSurface()
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.trailing, drawerInset)
                    .padding(.top, PlayerInfoBar.height + 8)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.28)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 160)
                .animation(fade) { $0.opacity(showControls ? 1 : 0) }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            LinearGradient(colors: [.black.opacity(0.64), .black.opacity(0.36), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 124)
                .animation(fade) { $0.opacity(showTitle ? 1 : 0) }
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
            episodesDrawer(width: drawerWidth)
            // 打开选集只给文字字幕让出侧栏宽度，原画、位图字幕和文字基线保持不变。
            PlaybackSubtitleOverlay(engine: session.engine)
                .transaction { $0.animation = nil }
                .padding(.horizontal, showsEpisodes ? 16 : 64)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.trailing, drawerInset)
                .padding(.bottom, ControlBar.reservedHeight)
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                PlayerInfoBar(session: session, window: window, width: windowWidth, visible: showTitle)
                    .animation(fade) { $0.opacity(showTitle ? 1 : 0) }
                Spacer(minLength: 0)
                ControlBar(session: session, isScrubbing: $isScrubbing, showsEpisodes: $showsEpisodes,
                           window: window, windowWidth: windowWidth)
                    .animation(fade) { $0.opacity(showControls ? 1 : 0) }
                    .onHover(perform: hoverControls)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barFrame = $0 }
                    .padding(.bottom, 10)
            }
            .allowsHitTesting(showControls)
            .accessibilityHidden(showsEpisodes)
            // 倒计时放在选集遮罩上方，打开选集时仍能直接取消接播。
            if let next = session.nextItem, session.errorMessage == nil {
                NextEpisodePrompt(session: session, next: next, isScrubbing: isScrubbing)
                    .id(next.id)
                    .onHover { inside in
                        overNextEpisode = inside
                        if inside { hideTask?.cancel() } else if mouseInside { scheduleHide(after: 0.45) }
                    }
                    .onDisappear { overNextEpisode = false }
                    // 避开底部字幕和时间预览，取消后留下的手动接播按钮也在同一位置。
                    .padding(.trailing, drawerInset + 24)
                    .padding(.top, PlayerInfoBar.height + 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .foregroundStyle(.white)
        .animation(.easeOut(duration: 0.15), value: session.hud)
        .contentShape(Rectangle())
        .onHover { inside in
            // 拖动边缘时鼠标反复跨过窗口边界，保持控制栏和上下渐变的可见状态。
            guard window?.inLiveResize != true else { return }
            mouseInside = inside
            if inside {
                pointerMoved()
            } else {
                // 鼠标移出画面：控制条淡出（正在拖进度条时保留）。
                overControls = false
                overHeader = false
                scheduleHide(after: 0.04)
            }
        }
    }

    private func pointerMoved() {
        // 离窗后 AppKit 还会送来最后一次移动，不能让它取消收起。
        guard let window, !window.inLiveResize, mouseInside, session.discMenu == nil,
              !session.openingDiscMenu, !overNextEpisode, !showsEpisodes else { return }
        poke()
    }

    private func episodesDrawer(width: CGFloat) -> some View {
        ZStack(alignment: .trailing) {
            if showsEpisodes, session.item?.kind == .episode {
                Color.black.opacity(0.28)
                    .onTapGesture { showsEpisodes = false }
                    .transition(.opacity)
                EpisodesPanel(onClose: { showsEpisodes = false })
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(Pixon.base)
                    .overlay(alignment: .leading) { Rectangle().fill(Pixon.line).frame(width: 1) }
                    .shadow(color: .black.opacity(0.20), radius: 12, x: -4)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .clipped()
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.92), value: showsEpisodes)
        .allowsHitTesting(showsEpisodes && session.item?.kind == .episode)
    }

    private func hoverControls(_ inside: Bool) {
        overControls = inside
        if inside { hideTask?.cancel() }
        else if mouseInside { scheduleHide(after: 0.45) }
    }

    private func poke() {
        if let window, mouseInside, !showsEpisodes {
            let y = window.frame.height - window.mouseLocationOutsideOfEventStream.y
            overHeader = (0..<PlayerInfoBar.height).contains(y)
        } else {
            overHeader = false
        }
        if !controlsVisible { controlsVisible = true }
        guard !overControls, !overHeader, !menuTracking, !isScrubbing, !showsEpisodes else { return }
        scheduleHide(after: session.engine.state == .paused ? 2.5 : 1.1)
    }

    private func scheduleHide(after seconds: Double) {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, window?.inLiveResize != true, !isScrubbing, !menuTracking, !showsEpisodes else { return }
            if mouseInside {
                guard session.engine.state == .playing, !overControls, !overHeader, !overNextEpisode else { return }
                // 直接移到隐藏的按钮上后停住，SwiftUI 不一定再发悬停事件。
                if let window {
                    let point = window.mouseLocationOutsideOfEventStream
                    if barFrame.contains(CGPoint(x: point.x, y: window.frame.height - point.y)) { return }
                }
                controlsVisible = false
                NSCursor.setHiddenUntilMouseMoves(true)
            } else {
                controlsVisible = false
            }
        }
    }
}

private extension View {
    /// 只给控件铺底，亮场下仍可辨读，描边不拦截进度条拖动。
    func playerSurface(radius: CGFloat = 8) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return foregroundStyle(Pixon.text)
            .background {
                shape.fill(Pixon.base.opacity(0.90)).strokeBorder(Pixon.line).allowsHitTesting(false)
            }
    }
}

/// 片源规格随标题一起显隐，快进、调音量等操作提示临时占用第二行。
private struct PlayerInfoBar: View {
    static let height: CGFloat = 70

    let session: PlaybackSession
    let window: NSWindow?
    let width: CGFloat
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var compact: Bool { width < 960 }

    var body: some View {
        let engine = session.engine
        let adjustment = session.adjustment
        let transition: AnyTransition = reduceMotion ? .opacity : .push(from: .bottom)
        VStack(spacing: 2) {
            HStack(spacing: 12) {
                CloseButton(window: window)
                PlayerMark(session: session, visible: visible)
                    .id(artworkID)
                Spacer(minLength: 0)
                if session.stream != nil, let speed = PlayerVideoInfo.readSpeed(engine.sourceBytesPerSecond) {
                    Text(speed).monospacedDigit()
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .fixedSize()
                        .accessibilityLabel("片源读取速度，" + speed)
                }
            }
            .frame(height: 34)
            .overlay {
                // 文件名相对整个窗口居中，不随贴纸或速度的宽度移动。
                let name = session.windowTitle
                Text(verbatim: name)
                    .font(.system(size: compact ? 13 : 14, weight: .semibold))
                    .truncationMode(.middle)
                    .help(name)
                    .frame(maxWidth: min(640, width * 0.54))
            }
            ZStack {
                if let adjustment {
                    feedback(adjustment)
                        .foregroundStyle(Pixon.progress)
                        .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .padding(.leading, 42)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(transition)
                } else if engine.state.isActive {
                    let info = PlayerVideoInfo(session: session)
                    if !info.description.isEmpty {
                        videoInfo(info)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("片源规格，" + info.description)
                            .transition(transition)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 16).clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: adjustment)
        }
        .padding(.top, 12)
        .frame(height: Self.height, alignment: .top)
        .padding(.horizontal, compact ? 16 : 22)
        .lineLimit(1)
        .shadow(color: .black.opacity(0.72), radius: 3, y: 1)
    }

    // 连播会先放入精简的分集记录，等本集片源就绪后再取标识。换片、切服立即丢弃旧图。
    private var artworkID: String? {
        guard session.stream != nil, let server = session.serverID, let item = session.item else { return nil }
        return LibraryMatch.location(server, item.id)
    }

    private func videoInfo(_ info: PlayerVideoInfo) -> some View {
        HStack(spacing: compact ? 8 : 11) {
            let video = info.videoLine
            if !video.isEmpty { Text(video).monospacedDigit() }
            if let range = info.range { RangeMark(range: range) }
            if let audio = info.audio { audioMark(audio) }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.82))
    }

    @ViewBuilder private func audioMark(_ audio: PlayerVideoInfo.Audio) -> some View {
        switch audio.format {
        case .atmos:
            Image("DolbyAtmos").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 85, height: 12)
        case .digital, .digitalPlus, .trueHD:
            HStack(spacing: 3) {
                Image("DolbySymbol").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 13, height: 9)
                Text(audio.format.rawValue).font(.system(size: 10.5, weight: .medium))
            }
            if let channels = audio.channels { Text(channels).monospacedDigit() }
        case .dts, .dtsX:
            Text(audio.title).fontWeight(.semibold)
        }
    }

    @ViewBuilder private func feedback(_ adjustment: PlaybackAdjustment) -> some View {
        switch adjustment {
        case .seek(let seconds, let target):
            HStack(spacing: 8) {
                Text(seconds < 0 ? "后退 \(-seconds) 秒" : "前进 \(seconds) 秒")
                Text(TimeFormat.clock(target)).foregroundStyle(.white.opacity(0.9))
            }
        case .volume(let percent): Text("音量 \(percent)%")
        case .muted: Text("已静音")
        case .rate(let rate): Text("倍速 " + String(format: "%g×", rate))
        }
    }
}

private struct PlayerMark: View {
    let session: PlaybackSession
    let visible: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var logo: CGImage?

    private var adjustment: PlaybackAdjustment? { session.adjustment }

    private var angle: Double {
        if !visible { return -28 }
        switch adjustment {
        case .seek(let seconds, _): return seconds < 0 ? -20 : 20
        case .rate: return 14
        case .volume, .muted: return -10
        case nil: return 0
        }
    }

    var body: some View {
        Group {
            if let logo {
                let width = min(78, max(32, 28 * CGFloat(logo.width) / CGFloat(logo.height)))
                Image(decorative: logo, scale: 1).resizable().scaledToFit()
                    .frame(width: width, height: 28)
                    .shadow(color: .white.opacity(0.35), radius: 0.7)
            } else {
                pixonMark
            }
        }
        .accessibilityHidden(true)
        .task {
            guard let image = await loadLogo(), !Task.isCancelled else { return }
            logo = image
        }
    }

    private var pixonMark: some View {
        let motion: Animation? = reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.12)
        return Color.white
            .frame(width: 32, height: 32)
            .mask {
                Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
                    .scaleEffect(1.45).luminanceToAlpha()
            }
            .rotationEffect(.degrees(reduceMotion ? 0 : angle))
            .scaleEffect(visible || reduceMotion ? 1 : 0.8)
            .animation(motion, value: angle)
            .overlay(alignment: .bottomTrailing) {
                if let adjustment {
                    Image(systemName: adjustment.symbol)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Pixon.black)
                        .frame(width: 18, height: 18)
                        .background(Pixon.progress, in: Circle())
                        .offset(x: 3, y: 2)
                        .transition(reduceMotion ? .identity : .scale.combined(with: .opacity))
                }
            }
            .animation(motion, value: adjustment?.symbol)
    }

    private func loadLogo() async -> CGImage? {
        guard session.stream != nil, let item = session.item, let client = session.client else { return nil }
        let series = item.seriesId.flatMap { id in
            model.server(session.serverID)?.catalog.first { $0.id == id }
        }
        let size = 240
        let url = series.flatMap { client.imageURL(for: $0, type: .logo, maxWidth: size) }
            ?? client.imageURL(for: item, type: .logo, maxWidth: size)
        if let url, let image = try? await ImagePipeline.shared.image(for: url, maxPixelSize: size) {
            return image.cgImage
        }
        // 单集的 TMDB 编号不代表整部剧，不能拿它查剧名图。
        guard !Task.isCancelled, let ref = (series ?? item).tmdbRef, let tmdb = model.tmdb,
              let details = try? await tmdb.details(ref), !Task.isCancelled,
              let url = tmdb.imageURL(details.logoPath, size: .profile) else { return nil }
        return try? await ImagePipeline.shared.image(for: url, maxPixelSize: size).cgImage
    }
}

private extension PlaybackAdjustment {
    var symbol: String {
        switch self {
        case .seek(let seconds, _): seconds < 0 ? "backward.fill" : "forward.fill"
        case .volume(let percent): percent == 0 ? "speaker.fill" : "speaker.wave.2.fill"
        case .muted: "speaker.slash.fill"
        case .rate: "speedometer"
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
                    .buttonStyle(PixonButton(.primary))
                    .padding(.top, theme.metrics.space(2))
                if let next = session.nextItem {
                    Button { Task { await session.play(itemID: next.id, resume: false) } } label: {
                        Label("播放下一集", systemImage: "forward.end.fill").frame(minWidth: 160)
                    }
                    .buttonStyle(PixonButton(.plain))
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
                        Button("重试") { Task { await session.retry() } }.buttonStyle(PixonButton(.primary))
                    }
                } else {
                    let cachedSeek = engine.isSeeking && engine.bufferedRanges.contains {
                        $0.lowerBound <= engine.resumePosition && engine.resumePosition < $0.upperBound
                    }
                    DelayedLoadingOverlay(label: engine.isSeeking ? "正在定位…" : buffering ? "正在缓冲…" : "正在加载…",
                                          cachedSeek: cachedSeek,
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
                Button { Task { await session.replay() } } label: { Label("重新播放", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(PixonButton(.primary))
                    .padding(.top, theme.metrics.space(2))
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: theme.metrics.space(2)) { content() }
            .padding(24)
            .playerSurface(radius: 12)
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
        .playerSurface()
        .clickablePointer()
    }
}

/// 缓存内的瞬时跳转不闪圈；真正等待网络或解码时才显示，并在恢复后立即移除。
private struct DelayedLoadingOverlay: View {
    let label: String
    let cachedSeek: Bool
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
            let delay = bufferingPosition != nil ? 500 : (cachedSeek ? 350 : 120)
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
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
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
                .frame(width: 28, height: 28)
                .background(.black.opacity(hovering ? 0.5 : 0.16), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickablePointer()
        .onHover { hovering = $0 }
        .hoverTransition(value: hovering)
        .keyboardShortcut("w", modifiers: .command)
        .accessibilityLabel("关闭播放窗口")
        .help("关闭播放窗口（⌘W）")
    }
}

// MARK: - 控制面板

/// 经典双行控制器：上排进度，下排音量、居中播放和右侧设置。
private struct ControlBar: View {
    // 两排控件、时间气泡和留白都不参与拖窗，控制栏淡入淡出时边界保持不变。
    static let reservedHeight: CGFloat = 96

    let session: PlaybackSession
    @Binding var isScrubbing: Bool
    @Binding var showsEpisodes: Bool
    let window: NSWindow?
    let windowWidth: CGFloat
    @Environment(\.openWindow) private var openWindow

    private var engine: NativePlayerEngine { session.engine }

    var body: some View {
        let isEpisode = session.item?.kind == .episode
        let width = min(664, max(isEpisode ? 600 : 528, (windowWidth * 0.62).rounded()))
        let compact = width < 640
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TimeText(engine: engine, showsDuration: false)
                Scrubber(session: session, isScrubbing: $isScrubbing)
                TimeText(engine: engine, showsDuration: true)
            }
            ZStack {
                HStack(spacing: 7) {
                    PlayerControlButton(image: Image(systemName: engine.isMuted ? "speaker.slash.fill" : engine.volume == 0 ? "speaker.fill" : "speaker.wave.2.fill"),
                                        size: 14, label: engine.isMuted ? "取消静音" : "静音") {
                        session.toggleMute()
                    }
                    ThinSlider(value: Binding(get: { engine.isMuted ? 0 : Double(engine.volume) },
                                              set: { session.setVolume(Float($0)) }))
                        .frame(width: compact || session.hasDiscMenu ? 60 : 84)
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
                    speedMenu.padding(.leading, 3)
                    if session.hasDiscMenu { discControls }
                    Spacer()
                }
                HStack(spacing: compact ? 4 : 8) {
                    if isEpisode {
                        icon("backward.end.fill", size: 14, label: "上一集") {
                            if let prev = session.previousItem { Task { await session.play(itemID: prev.id, resume: true) } }
                        }
                        .disabled(session.previousItem == nil)
                        .opacity(session.previousItem == nil ? 0.35 : 1)
                    }
                    icon("gobackward.10", size: 17, label: "后退 10 秒（⇧←）") { session.seek(by: -10) }
                    PlayerControlButton(image: Image(systemName: engine.state == .playing ? "pause.fill" : "play.fill"), size: 14,
                                        label: engine.state == .playing ? "暂停（空格）" : "播放（空格）",
                                        prominent: true) { session.togglePlay() }
                    icon("goforward.10", size: 17, label: "前进 10 秒（⇧→）") { session.seek(by: 10) }
                    if isEpisode {
                        icon("forward.end.fill", size: 14, label: "下一集") {
                            if let next = session.nextItem { Task { await session.play(itemID: next.id, resume: true) } }
                        }
                        .disabled(session.nextItem == nil)
                        .opacity(session.nextItem == nil ? 0.35 : 1)
                    }
                }
                HStack(spacing: compact ? 2 : 4) {
                    Spacer()
                    if !engine.audioOptions.isEmpty { audioTrackMenu }
                    if !engine.subtitleOptions.isEmpty { subtitleTrackMenu }
                    if session.hasEnglishSubtitle {
                        Button { openWindow(id: WorkspaceWindows.floatingPanel, value: PanelIDs.transcript) } label: {
                            ControlLabel(title: "学习")
                        }
                        .buttonStyle(ClickablePlainButtonStyle())
                        .help("打开字幕与学习")
                    }
                    if isEpisode, !session.siblings.isEmpty {
                        Button { showsEpisodes.toggle() } label: { ControlLabel(title: "选集") }
                            .buttonStyle(ClickablePlainButtonStyle())
                    }
                    let fullScreen = window?.styleMask.contains(.fullScreen) == true
                    icon(fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", size: 14,
                         label: fullScreen ? "退出全屏（回车）" : "全屏（回车）") {
                        window?.toggleFullScreen(nil)
                    }
                }
            }
            .frame(height: 36)
        }
        .padding(.horizontal, 14)
        .padding(.top, 1)
        .padding(.bottom, 5)
        .frame(maxWidth: width)
        .playerSurface(radius: 14)
        .padding(.horizontal, 16)
    }

    private func icon(_ name: String, size: Double, label: String, action: @escaping () -> Void) -> some View {
        PlayerControlButton(image: Image(systemName: name), size: size, label: label, action: action)
    }

    private var speedMenu: some View {
        Menu { rateOptions } label: {
            ControlLabel(title: String(format: "%g×", engine.rate), width: 44)
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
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
        if engine.discTitles.count > 1 {
            Menu {
                Button("打开原盘菜单") { session.openDiscMenu() }
                Divider()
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
            } label: {
                ControlLabel(title: "原盘")
            }
            .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden).fixedSize()
            .disabled(!engine.state.isActive)
            .help("原盘菜单与标题")
        } else {
            Button { session.openDiscMenu() } label: { ControlLabel(title: "原盘") }
                .buttonStyle(ClickablePlainButtonStyle())
                .disabled(!engine.state.isActive)
                .help("打开原盘菜单")
        }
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
            ControlLabel(title: "音轨")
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
            ControlLabel(title: "字幕")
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
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            image
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(prominent ? Pixon.onPrimaryButton : Pixon.text)
                .frame(width: prominent ? 36 : 30, height: prominent ? 36 : 30)
                .background {
                    if prominent {
                        Circle().fill(Pixon.primaryButton.opacity(hovering ? 0.85 : 1)).padding(2)
                    } else if hovering {
                        RoundedRectangle(cornerRadius: 7).fill(Pixon.hover)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickablePointer()
        .onHover { hovering = $0 && isEnabled }
        .onChange(of: isEnabled) { _, enabled in if !enabled { hovering = false } }
        .hoverTransition(value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct ControlLabel: View {
    let title: String
    var width: CGFloat = 34
    @State private var hovering = false

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium)).monospacedDigit()
            .lineLimit(1)
            .frame(width: width, height: 30)
            .foregroundStyle(Pixon.text)
            .background(hovering ? Pixon.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .hoverTransition(value: hovering)
    }
}

/// 音量滑块的可拖动区域保持 30 点高。
private struct ThinSlider: View {
    @Binding var value: Double

    var body: some View {
        GeometryReader { geo in
            let v = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22)).frame(height: 3)
                Capsule().fill(Pixon.text).frame(width: max(3, geo.size.width * v), height: 3)
                Circle().fill(Pixon.text).frame(width: 10, height: 10)
                    .offset(x: geo.size.width * v - 5)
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
            let expanded = hoverPosition != nil || isScrubbing
            let trackHeight: CGFloat = expanded ? 5 : 3
            let thumbRadius: CGFloat = expanded ? 6 : 4.5
            ZStack(alignment: .leading) {
                // 不透出影片底色，亮场和暗场都能区分已播放、已缓存和未读区域。
                Capsule().fill(Color(white: 0.30)).frame(height: trackHeight)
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
                Circle().fill(Pixon.text).frame(width: thumbRadius * 2, height: thumbRadius * 2)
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
                        .playerSurface(radius: 6)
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
                    // 点按可就近快速起播，拖动普通视频仍按选中的时间精确定位。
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
        .frame(height: 26)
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
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(showsDuration ? Pixon.muted : Pixon.text)
            .frame(width: 56, alignment: showsDuration ? .trailing : .leading)
    }
}
