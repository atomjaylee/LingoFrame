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
    private var hadMenu = false
    private var still = false
    private var hold = 0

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
        let channel = DiscMenuTransport(contents: contents) { [weak self] message in self?.handle(message) }
        transport = channel
        channel.start(url: url, headers: headers)
        armTimeout()
    }

    private func armTimeout() {
        timeout?.cancel()
        guard !hadMenu else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            guard let self, !self.hadMenu else { return }
            self.finish("原盘菜单没有响应，已返回正片")
        }
    }

    public func key(_ key: Key) { transport?.send(5, key.rawValue) }
    public func topMenu() { transport?.send(6) }
    public func pointer(x: Double, y: Double, click: Bool) {
        guard let overlay, x >= 0, y >= 0, x < 1, y < 1 else { return }
        transport?.send(click ? 4 : 3, UInt32(x * Double(overlay.width)), UInt32(y * Double(overlay.height)))
    }

    private func handle(_ message: DiscMessage) {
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
        case .menu(let value): interactive = value
        case .tracks(let audio, let subtitle): self.audio = audio; self.subtitle = subtitle
        case .playlist(let stream, let duration, let start):
            if showingDVDStill { background = nil; showingDVDStill = false }
            armTimeout()
            still = false
            hold = 0
            // 选择正片或章节时交还原播放管线，保留原有音轨、字幕、快进和 Emby 上报。
            if duration > 0, abs(primary.duration - duration) < 0.5 {
                if !hadMenu { finish("此原盘没有可用菜单，已返回正片"); return }
                let target = start < 1 ? 0 : start
                stop()
                if primary.audioOptions.indices.contains(audio-1) {
                    let id = primary.audioOptions[audio-1].id
                    if primary.selectedAudioID != id { primary.selectAudio(id) }
                }
                if let subtitle, primary.subtitleOptions.indices.contains(subtitle-1) {
                    primary.selectSubtitle(primary.subtitleOptions[subtitle-1].id)
                }
                playback = Task { [weak self] in
                    guard let self else { return }
                    await primary.seek(to: target, exact: true)
                    guard !Task.isCancelled else { return }
                    primary.play()
                    finished(nil)
                }
            } else {
                startVideo(stream, duration: duration)
            }
        case .end(let freeze, let seconds): still = freeze; hold = seconds
        case .failure(let reason): finish(reason)
        }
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

    public func dismiss() { finish(nil) }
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
