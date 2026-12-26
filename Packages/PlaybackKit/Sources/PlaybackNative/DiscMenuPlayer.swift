import AetherEngine
import Combine
import CoreGraphics
import Foundation
import Metal
import Observation

/// 菜单和花絮使用独立播放器。原播放器保留正片、字幕和进度上报会话。
@MainActor @Observable
public final class DiscMenuPlayer {
    public enum Key: UInt32 { case popup = 11, up, down, left, right, enter }
    public private(set) var overlay: CGImage?
    public private(set) var background: CGImage?
    public private(set) var video: NativePlayerEngine?
    /// 上一段画面。新片段显示首帧前留在上层，循环和翻页时不会闪黑。
    public private(set) var outgoing: NativePlayerEngine?
    public private(set) var loading = true
    public private(set) var interactive = false
    public private(set) var showingDVDStill = false
    public var playingIntro: Bool { !hadMenu && video != nil }
    private let primary: NativePlayerEngine
    public private(set) var atStartup: Bool
    private var wasPlaying: Bool
    private var returnPosition: Double
    private let region = DiscRegion.current
    public var suspended: Bool { preparing || transport?.suspended == true }
    private var preparing = false
    private var lastIntro: UInt32 = 0
    @ObservationIgnored private var pendingVideo: (MenuStream, Double)?
    @ObservationIgnored private var reconnect: (() -> Void)?
    private var returning = false
    private let finished: (String?) -> Void
    @ObservationIgnored private var menuSource: RemoteDiscSource?
    @ObservationIgnored private var transport: DiscMenuTransport?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var handover: AnyCancellable?
    @ObservationIgnored private var trackChange: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private var audio = 0
    private var subtitle: Int?
    private(set) var changedAudio: Int?
    private(set) var changedSubtitle: Int?
    private var hadMenu = false
    private var still = false
    private var hold = 0
    private var serial: UInt32 = 0
    /// 打开菜单或切换内容时，连续多少秒没有任何播放进展就放弃。
    var stallLimit = 55

    public init(primary: NativePlayerEngine, atStartup: Bool = false, finished: @escaping (String?) -> Void) {
        self.primary = primary
        self.atStartup = atStartup
        self.wasPlaying = atStartup || primary.state == .playing
        self.returnPosition = primary.resumePosition
        self.finished = finished
    }

    isolated deinit {
        if suspended { stop() }
    }

    public func start(url: URL, headers: [String: String]) {
        open(url: url, headers: headers, contents: Bundle.main.bundleURL.appendingPathComponent("Contents"))
    }

    func open(url: URL, headers: [String: String], contents: URL) {
        if primary.state == .playing { primary.pause() }
        reconnect = { [weak self] in
            guard let self else { return }
            let channel = DiscMenuTransport(contents: contents, region: region) { [weak self] message in self?.handle(message) }
            transport = channel
            menuSource = primary.shareDiscSource()
            if !preparing { menuSource?.setMenuActive(true) }
            channel.start(url: url, headers: headers, shared: menuSource)
            armTimeout()
        }
        reconnect?()
    }

    /// 重新进入时沿用菜单或接手后台读取，以当前正片的进度、播放状态和音量为准。
    public func reopen() -> Bool {
        guard suspended, region == .current, primary.state.isActive, let transport,
              !transport.suspended || transport.resume() else { return false }
        preparing = false
        hadMenu = overlay != nil || background != nil
        atStartup = false
        returning = false
        changedAudio = nil
        changedSubtitle = nil
        wasPlaying = primary.state == .playing
        returnPosition = primary.resumePosition
        if wasPlaying { primary.pause() }
        menuSource?.setMenuActive(true)
        loading = !hadMenu && video == nil
        if let (stream, duration) = pendingVideo {
            pendingVideo = nil
            startVideo(stream, duration: duration)
        } else if let video {
            video.volume = primary.volume
            video.isMuted = primary.isMuted
            if video.state == .paused {
                video.play()
                watchVideo(video, serial: serial)
            }
        }
        if loading || !interactive { armTimeout() }
        return true
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            var idle = 0, last = -1.0
            while true {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                // 停在可操作的菜单或原盘指定的静止画面时，用户可以一直等待。
                if hadMenu && !loading && (interactive || still || showingDVDStill) { return }
                // 片头可能长达几分钟，只要画面还在走就继续等。
                if let video = self.video, video.state == .playing, video.currentTime != last {
                    last = video.currentTime
                    idle = 0
                    continue
                }
                idle += 1
                if idle >= self.stallLimit {
                    if preparing { stop(); return }
                    self.finish("原盘菜单没有响应，已返回正片")
                    return
                }
            }
        }
    }

    /// 跳过当前片头。盘内程序照常收到播放结束的通知，不会漏掉初始化。
    public func skipIntro() {
        guard playingIntro else { return }
        lastIntro = serial
        playback?.cancel()
        dropVideo()
        loading = true
        transport?.send(7, serial)
        armTimeout()
    }

    public func key(_ key: Key) {
        transport?.send(5, key.rawValue)
        if key == .enter { scheduleLabels() }
    }
    public func topMenu() { transport?.send(6) }
    public func pointer(x: Double, y: Double, click: Bool) {
        guard let overlay, x >= 0, y >= 0, x < 1, y < 1 else { return }
        transport?.send(click ? 4 : 3, UInt32(x * Double(overlay.width)), UInt32(y * Double(overlay.height)))
        if click { scheduleLabels() }
    }

    // 等菜单翻页动画结束再读一次，不在方向键移动或画面刷新时识别。
    @ObservationIgnored private var labelTask: Task<Void, Never>?
    private func scheduleLabels() {
        labelTask?.cancel()
        labelTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, let overlay else { return }
            primary.readMenuLabels(overlay)
        }
    }

    /// 盘内 PLAY 会离开菜单。后台只准备按钮和视频首包，不启动第二路解码，也不接管正片。
    private func handleBackground(_ message: DiscMessage) {
        switch message {
        case .playlist(let stream, let duration, _, let title):
            guard Self.feature(title: title, duration: duration, in: primary.discTitles,
                               selected: primary.selectedDiscTitleID, current: primary.duration) == nil else {
                releaseMenu()
                return
            }
            serial = stream.serial
            if preparing && serial <= lastIntro {
                transport?.send(7, serial)
                return
            }
            pendingVideo = (stream, duration)
        case .image(let bg, let image):
            if !preparing {
                if !bg && image == nil { releaseMenu() }
                return
            }
            guard serial >= lastIntro else { return }
            if bg { background = image } else { overlay = image }
        case .menu(let value):
            if !preparing && !value { releaseMenu(); return }
            interactive = value
        case .end(let freeze, let seconds): still = freeze; hold = seconds
        case .failure, .dvdStill: releaseMenu(); return
        case .tracks, .selection: return
        }
        if preparing, interactive, overlay != nil, lastIntro == 0 || serial > lastIntro,
           transport?.suspend() == true {
            timeout?.cancel()
            preparing = false
            hadMenu = true
            loading = false
        }
    }

    func handle(_ message: DiscMessage) {
        if suspended { handleBackground(message); return }
        switch message {
        case .dvdStill(let serial, let seconds, let bytes):
            showStill(bytes, serial: serial, seconds: seconds)
        case .image(let bg, let image):
            if bg { background = image } else { overlay = image }
            if image != nil { loading = false; hadMenu = true }
            // 有些盘清空图层后没有发出关闭菜单事件。无画面时重新计时，空帧不能反复续期。
            if !loading, overlay == nil, background == nil, video == nil {
                loading = true
                armTimeout()
            }
        case .menu(let value):
            interactive = value
            if !value { armTimeout() }
        case .selection(let audio, let subtitle):
            if let audio { changedAudio = audio }
            if let subtitle { changedSubtitle = subtitle }
        case .tracks(let audio, let subtitle): self.audio = audio; self.subtitle = subtitle
        case .playlist(let stream, let duration, let start, let title):
            let firstVideo = serial == 0
            serial = stream.serial
            if showingDVDStill { background = nil; showingDVDStill = false }
            armTimeout()
            still = false
            hold = 0
            // 选择正片或章节时交还原播放管线，保留原有音轨、字幕、快进和 Emby 上报。
            if let feature = Self.feature(title: title, duration: duration, in: primary.discTitles,
                                          selected: primary.selectedDiscTitleID, current: primary.duration) {
                if !hadMenu { finish("此原盘没有可用菜单，已返回正片"); return }
                // 从菜单续播或确认设置后，盘内 PLAY 可能给出零秒。切章节或版本仍按盘内目标定位。
                if start < 1, primary.selectedDiscTitleID == feature, primary.isPlayingFeature,
                   (atStartup && returnPosition > 0) || changedAudio != nil || changedSubtitle != nil {
                    returnToFeature(play: true)
                    return
                }
                let target = start < 1 ? 0 : start
                stop()
                loading = true
                interactive = false
                overlay = nil
                background = nil
                armTimeout()
                playback = Task { [weak self] in
                    guard let self else { return }
                    if primary.discTitles.contains(where: { $0.id == feature }) {
                        guard await primary.selectDiscTitle(feature) else {
                            if !Task.isCancelled { finish("无法打开所选版本") }
                            return
                        }
                    }
                    guard !Task.isCancelled else { return }
                    if abs(primary.currentTime - target) > 0.1 {
                        await primary.seek(to: target, exact: true)
                    }
                    guard !Task.isCancelled else { return }
                    timeout?.cancel()
                    primary.play()
                    applyTracks(audio: audio, subtitle: subtitle ?? 0)
                    finishFeature()
                }
            } else {
                if firstVideo, background == nil, overlay == nil { hadMenu = false }
                startVideo(stream, duration: duration)
            }
        case .end(let freeze, let seconds):
            if playingIntro { lastIntro = serial }
            still = freeze; hold = seconds
        case .failure(let reason): finish(reason)
        }
    }

    /// 盘内选择的播放列表对应哪个影片标题。花絮和菜单背景返回 nil，留在菜单播放器里。
    static func feature(title: Int?, duration: Double, in titles: [DiscTitleOption],
                        selected: Int?, current: Double) -> Int? {
        guard duration > 0, title != -1 else { return nil }
        func matches(_ value: Double) -> Bool { abs(value - duration) < 0.5 }
        guard let main = titles.first(where: { $0.id == 0 }) else { return matches(current) ? 0 : nil }
        let found = titles.first { $0.id == title && matches($0.duration) }
            ?? titles.first { $0.id == selected && matches(current) }
            ?? titles.first { matches($0.duration) }
        guard let found, found.id == 0 || found.duration >= main.duration * 0.6 else { return nil }
        return found.id
    }

    private func showStill(_ bytes: Data, serial: UInt32, seconds: Int) {
        playback?.cancel()
        dropVideo()
        showingDVDStill = true
        loading = true
        playback = Task { [weak self] in
            let extractor = FrameExtractor(reader: DVDMenuFrameReader(bytes), formatHint: "mpeg")
            let image = await extractor.snapshot(at: 0)
            guard !Task.isCancelled else { return }
            guard let image else { self?.finish("无法读取 DVD 菜单画面，已返回正片"); return }
            self?.background = image
            self?.loading = false
            if seconds > 0 && seconds < 255 {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                self?.transport?.send(2, serial)
            }
        }
    }

    // RX 560 能打开 4K HEVC 硬解，但实播 24 帧菜单只能送出约 12 帧。
    // 只对已验证有足够 CPU 余量的配置改用多线程解码。
    nonisolated static func prefersHardwareDecode(uhdHEVC: Bool, gpu: String?, processors: Int) -> Bool {
        !(uhdHEVC && gpu == "AMD Radeon RX 560" && processors >= 12)
    }

    private func startVideo(_ stream: MenuStream, duration: Double) {
        playback?.cancel()
        guard let player = try? NativePlayerEngine() else { finish("无法播放原盘菜单"); return }
        replaceVideo(with: player)
        player.volume = primary.volume
        player.isMuted = primary.isMuted
        let audioBridgeMode = primary.audioOutputMode.bridgeMode
        loading = overlay == nil && outgoing == nil
        playback = Task { [weak self] in
            do {
                var options = LoadOptions(audioBridgeMode: audioBridgeMode,
                                           declaredDurationSeconds: duration > 0 ? duration : nil,
                                           autoplay: true, preferredDecodePath: .software)
                options.softwarePathHardwareDecode = Self.prefersHardwareDecode(
                    uhdHEVC: stream.uhdHEVC, gpu: stream.uhdHEVC ? MTLCreateSystemDefaultDevice()?.name : nil,
                    processors: ProcessInfo.processInfo.activeProcessorCount)
                // 菜单流常声明没有数据的轨道，默认会为它们读满 50 MB 才开始播放。
                options.probesize = 4 << 20
                options.maxAnalyzeDuration = 2_000_000
                try await player.backend.load(source: .custom(stream), startPosition: nil, options: options)
                guard !Task.isCancelled else { return }
                if self?.suspended == true {
                    player.pause()
                    return
                }
                self?.loading = false
                self?.watchVideo(player, serial: stream.serial)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loading = false
                if self.overlay == nil { self.finish("菜单视频不可用，已返回正片") }
            }
        }
    }

    private func replaceVideo(with player: NativePlayerEngine) {
        handover = nil
        // 连续翻页时，中间那段可能还没出画面，继续保留更早的一段。
        if let video, video.backend.hasFirstFrameReadyForDisplay {
            outgoing?.stop()
            outgoing = video
            video.isMuted = true
            if video.state == .playing { video.pause() }
        } else {
            video?.stop()
        }
        video = player
        guard outgoing != nil else { return }
        // 慢网下首帧可能很晚才到。读盘超时由菜单统一处理，不能提前撤掉旧画面。
        handover = player.backend.$hasFirstFrameReadyForDisplay
            .first(where: { $0 })
            .sink { [weak self] _ in self?.dropOutgoing() }
    }

    private func dropOutgoing() {
        handover = nil
        outgoing?.stop()
        outgoing = nil
    }

    private func dropVideo() {
        dropOutgoing()
        video?.stop()
        video = nil
    }

    private func watchVideo(_ player: NativePlayerEngine, serial: UInt32) {
        playback = Task { [weak self] in
            while !Task.isCancelled {
                if player.state.isFailed {
                    if self?.overlay == nil { self?.finish("菜单视频不可用，已返回正片") }
                    return
                }
                if player.state == .ended {
                    if self?.still == true {
                        guard let seconds = self?.hold, seconds > 0 else { return }
                        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    }
                    self?.transport?.send(2, serial)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
        }
    }

    /// 蓝光菜单按播放列表编号，解码器还会把 TrueHD 的 AC-3 兼容音轨单列出来。
    /// 先排除多出来的兼容轨，再按格式、语言和同类轨道的顺序匹配。DVD 没有这张表。
    static func trackID(number: Int, streams: [DiscStreamInfo], tracks: [TrackInfo]) -> Int? {
        guard number > 0 else { return nil }
        // 媒体库外挂字幕不占盘内的编号。
        let tracks = tracks.filter { !$0.isExternal }
        if streams.isEmpty { return number <= tracks.count ? tracks[number - 1].id : nil }
        guard number <= streams.count else { return nil }
        let stream = streams[number - 1]
        var candidates = tracks
        if stream.kind == .audio && tracks.count > streams.count {
            candidates = tracks.enumerated().compactMap { i, track in
                if i > 0, track.codec == "ac3", tracks[i - 1].codec == "truehd",
                   tracks[i - 1].language == track.language { return nil }
                return track
            }
        }
        func matches(_ track: TrackInfo) -> Bool {
            let codec = ["dca": "dts", "pgssub": "hdmv_pgs_subtitle"][track.codec] ?? track.codec
            return (stream.codec == nil || stream.codec == codec) &&
                (stream.language == nil || stream.language == track.language)
        }
        if candidates.count == streams.count && matches(candidates[number - 1]) {
            return candidates[number - 1].id
        }
        let equivalent = streams.filter { $0.codec == stream.codec && $0.language == stream.language }
        let matching = candidates.filter(matches)
        guard matching.count == equivalent.count else { return nil }
        return matching[equivalent.filter { $0.pid < stream.pid }.count].id
    }

    @discardableResult
    private func applyTracks(audio: Int?, subtitle: Int?) -> Int? {
        let backend = primary.backend
        let streams = backend.selectedDiscTitle?.streams ?? []
        if let subtitle {
            if subtitle == 0 { primary.selectSubtitle(nil, remember: changedSubtitle == subtitle) }
            else if let id = Self.trackID(number: subtitle, streams: streams.filter { $0.kind == .subtitle },
                                          tracks: backend.subtitleTracks), primary.selectedSubtitleID != id {
                primary.selectSubtitle(id, remember: changedSubtitle == subtitle)
            }
        }
        // 换音轨会重建播放会话，必须在定位和字幕选择之后执行。
        if let audio, let id = Self.trackID(number: audio, streams: streams.filter { $0.kind == .audio },
                                            tracks: backend.audioTracks), primary.selectedAudioID != id {
            primary.selectAudio(id, remember: changedAudio == audio)
            return id
        }
        return nil
    }

    public func dismiss() {
        if let overlay { primary.readMenuLabels(overlay) }
        returnToFeature(play: wasPlaying, keepMenu: true)
    }

    private func returnToFeature(play: Bool, keepMenu: Bool = false) {
        guard !returning else { return }
        returning = true
        let canResume = interactive && !loading && overlay != nil || playingIntro && video?.state == .playing
        if keepMenu, canResume, !showingDVDStill,
           primary.isBluRay, video?.state.isFailed != true,
           video?.state != .ended || (still && hold == 0),
           transport?.suspend() == true {
            timeout?.cancel()
            labelTask?.cancel()
            // 有的盘先画按钮再加载背景。保留正在打开的流，就绪后仍需保持静音和暂停。
            video?.isMuted = true
            if video?.state == .playing {
                playback?.cancel()
                video?.pause()
            }
            menuSource?.setMenuActive(false)
        } else {
            stop()
        }
        guard let audioID = applyTracks(audio: changedAudio, subtitle: changedSubtitle) else {
            if play { primary.play() }
            finishFeature()
            return
        }
        // audioOptions 的选择会先变，但换轨重载完成时才有可靠的播放位置。
        loading = true
        interactive = false
        trackChange = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<400 {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                if primary.state.isFailed || primary.state == .idle { break }
                guard !primary.isChangingAudio, primary.state.isActive, primary.backend.activeAudioTrackIndex == audioID else { continue }
                if abs(primary.currentTime - returnPosition) > 0.5 {
                    await primary.seek(to: returnPosition, exact: true)
                }
                guard !Task.isCancelled else { return }
                if play { primary.play() }
                finishFeature()
                return
            }
            finish("无法切换到所选音轨")
        }
    }

    private func finishFeature() {
        if primary.isBluRay, hadMenu, !suspended, let reconnect {
            serial = 0
            still = false
            hold = 0
            overlay = nil
            background = nil
            interactive = false
            hadMenu = false
            loading = true
            preparing = true
            reconnect()
        } else if suspended && hadMenu {
            interactive = true
            loading = false
        }
        finished(nil)
    }

    private func finish(_ message: String?) {
        stop()
        if wasPlaying { primary.play() }
        finished(message)
    }

    public func stop() {
        labelTask?.cancel()
        timeout?.cancel()
        trackChange?.cancel()
        releaseMenu()
    }

    private func releaseMenu() {
        if preparing { timeout?.cancel() }
        preparing = false
        pendingVideo = nil
        playback?.cancel()
        transport?.stop()
        transport = nil
        menuSource?.setMenuActive(false)
        menuSource = nil
        dropVideo()
    }
}
