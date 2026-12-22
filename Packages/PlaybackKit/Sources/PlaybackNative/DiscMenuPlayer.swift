import AetherEngine
import CoreGraphics
import Foundation
import Observation

/// 菜单和花絮使用独立播放器。原播放器保留正片、字幕和进度上报会话。
@MainActor @Observable
public final class DiscMenuPlayer {
    public enum Key: UInt32 { case popup = 11, up, down, left, right, enter }
    public private(set) var overlay: CGImage?
    public private(set) var background: CGImage?
    public private(set) var video: NativePlayerEngine?
    public private(set) var loading = true
    public private(set) var interactive = false
    public private(set) var showingDVDStill = false
    public var playingIntro: Bool { !hadMenu && video != nil }
    private let primary: NativePlayerEngine
    private let wasPlaying: Bool
    private let finished: (String?) -> Void
    @ObservationIgnored private var transport: DiscMenuTransport?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private var audio = 0
    private var subtitle: Int?
    private var changedAudio: Int?
    private var changedSubtitle: Int?
    private var hadMenu = false
    private var still = false
    private var hold = 0
    private var serial: UInt32 = 0
    /// 打开菜单或切换内容时，连续多少秒没有任何播放进展就放弃。
    var stallLimit = 55

    public init(primary: NativePlayerEngine, finished: @escaping (String?) -> Void) {
        self.primary = primary
        self.wasPlaying = primary.state == .playing
        self.finished = finished
    }

    public func start(url: URL, headers: [String: String]) {
        open(url: url, headers: headers, contents: Bundle.main.bundleURL.appendingPathComponent("Contents"))
    }

    func open(url: URL, headers: [String: String], contents: URL) {
        if wasPlaying { primary.pause() }
        let channel = DiscMenuTransport(contents: contents, region: .current) { [weak self] message in self?.handle(message) }
        transport = channel
        channel.start(url: url, headers: headers, shared: primary.shareDiscSource())
        armTimeout()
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
                    self.finish("原盘菜单没有响应，已返回正片")
                    return
                }
            }
        }
    }

    /// 跳过当前片头。盘内程序照常收到播放结束的通知，不会漏掉初始化。
    public func skipIntro() {
        guard playingIntro else { return }
        playback?.cancel()
        video?.stop()
        video = nil
        loading = true
        transport?.send(7, serial)
        armTimeout()
    }

    public func key(_ key: Key) { transport?.send(5, key.rawValue) }
    public func topMenu() { transport?.send(6) }
    public func pointer(x: Double, y: Double, click: Bool) {
        guard let overlay, x >= 0, y >= 0, x < 1, y < 1 else { return }
        transport?.send(click ? 4 : 3, UInt32(x * Double(overlay.width)), UInt32(y * Double(overlay.height)))
    }

    func handle(_ message: DiscMessage) {
        switch message {
        case .dvdStill(let serial, let seconds, let bytes):
            showStill(bytes, serial: serial, seconds: seconds)
        case .image(let w, let h, let bg, let bytes):
            var image: CGImage?
            if w > 0, h > 0, let provider = CGDataProvider(data: bytes as CFData) {
                image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w*4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
            if bg { background = image } else { overlay = image }
            if image != nil { loading = false; hadMenu = true }
        case .menu(let value):
            interactive = value
            if !value { armTimeout() }
        case .selection(let audio, let subtitle):
            if let audio { changedAudio = audio }
            if let subtitle { changedSubtitle = subtitle }
        case .tracks(let audio, let subtitle): self.audio = audio; self.subtitle = subtitle
        case .playlist(let stream, let duration, let start, let title):
            serial = stream.serial
            if showingDVDStill { background = nil; showingDVDStill = false }
            armTimeout()
            still = false
            hold = 0
            // 选择正片或章节时交还原播放管线，保留原有音轨、字幕、快进和 Emby 上报。
            if let feature = Self.feature(title: title, duration: duration, in: primary.discTitles,
                                          selected: primary.selectedDiscTitleID, current: primary.duration) {
                if !hadMenu { finish("此原盘没有可用菜单，已返回正片"); return }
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
                    finished(nil)
                }
            } else {
                startVideo(stream, duration: duration)
            }
        case .end(let freeze, let seconds): still = freeze; hold = seconds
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
        video?.stop()
        video = nil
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

    private func startVideo(_ stream: MenuStream, duration: Double) {
        playback?.cancel()
        video?.stop()
        guard let player = try? NativePlayerEngine() else { finish("无法播放原盘菜单"); return }
        video = player
        player.volume = primary.volume
        player.isMuted = primary.isMuted
        loading = overlay == nil
        playback = Task { [weak self] in
            do {
                let options = LoadOptions(declaredDurationSeconds: duration > 0 ? duration : nil,
                                          autoplay: true, preferredDecodePath: .software)
                try await player.backend.load(source: .custom(stream), startPosition: nil, options: options)
                guard !Task.isCancelled else { return }
                self?.loading = false
                while !Task.isCancelled {
                    if case .failed = player.state { throw DiscRangeError.unavailable }
                    if player.state == .ended {
                        if self?.still == true {
                            guard let seconds = self?.hold, seconds > 0 else { return }
                            try await Task.sleep(for: .seconds(seconds))
                        }
                        self?.transport?.send(2, stream.serial)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loading = false
                if self.overlay == nil { self.finish("菜单视频不可用，已返回正片") }
            }
        }
    }

    /// 盘内轨道从 1 开始编号。换音轨会异步重建播放会话，必须在定位和字幕选择之后执行。
    private func applyTracks(audio: Int?, subtitle: Int?) {
        if let subtitle {
            if subtitle == 0 { primary.selectSubtitle(nil) }
            else if primary.subtitleOptions.indices.contains(subtitle - 1) {
                let id = primary.subtitleOptions[subtitle - 1].id
                if primary.selectedSubtitleID != id { primary.selectSubtitle(id) }
            }
        }
        if let audio, primary.audioOptions.indices.contains(audio - 1) {
            let id = primary.audioOptions[audio - 1].id
            if primary.selectedAudioID != id { primary.selectAudio(id) }
        }
    }

    public func dismiss() {
        stop()
        if wasPlaying { primary.play() }
        applyTracks(audio: changedAudio, subtitle: changedSubtitle)
        finished(nil)
    }
    private func finish(_ message: String?) {
        stop()
        if wasPlaying { primary.play() }
        finished(message)
    }

    public func stop() {
        transport?.stop()
        transport = nil
        timeout?.cancel()
        playback?.cancel()
        video?.stop()
        video = nil
    }
}
