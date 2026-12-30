import AetherEngine
import AppKit
import AVFoundation
import IOKit.pwr_mgt
import Network
import SwiftUI
import Synchronization
import Testing
@testable import PlaybackKit
@testable import PlaybackNative

private let audioDisc = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../../build/DiscMenu/test/audio.iso").standardizedFileURL
private let ffmpeg = ProcessInfo.processInfo.environment["PIXON_TEST_FFMPEG"] ?? "/usr/local/bin/ffmpeg"

private func makeTestMKV(duration: Int = 4, videoCodec: String = "h264_videotoolbox") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("elenglish-native-\(UUID().uuidString).mkv")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ffmpeg)
    // 构建机可能没有硬件编码器。仅生成测试片时使用软件编码，播放器仍按正式路径解码。
    let useSoftwareEncoder = ProcessInfo.processInfo.environment["PIXON_TEST_FFMPEG"] != nil
    let encoder = useSoftwareEncoder ? (videoCodec == "hevc_videotoolbox" ? "libx265" : "libx264") : videoCodec
    var arguments = [
        "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
        "-t", "\(duration)", "-c:v", encoder, "-b:v", "1M", "-g", "12",
    ]
    if useSoftwareEncoder { arguments += ["-preset", "ultrafast"] }
    if videoCodec == "hevc_videotoolbox" { arguments += ["-tag:v", "hvc1"] }
    arguments += ["-c:a", "aac", "-shortest", url.path]
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    return url
}

@MainActor
private func waitUntil(timeout: Double = 20, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(50))
    }
}

// 软件解码直接读取本地文件，不建立网络缓存。只在回环地址提供这一段测试片，支持按字节读取。
private func serveVideo(_ file: URL, requestedHead: @Sendable @escaping (Int) -> Void = { _ in }) throws -> NWListener {
    let video = try Data(contentsOf: file)
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let server = try NWListener(using: parameters)
    server.newConnectionHandler = { connection in
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let range = request.lowercased().components(separatedBy: "\r\n")
                .first { $0.hasPrefix("range: bytes=") }?.dropFirst("range: bytes=".count)
                .split(separator: "-", omittingEmptySubsequences: false)
            let last = range?.last.flatMap { Int($0) }
            let suffix = range?.first?.isEmpty == true
            let start = suffix ? max(0, video.count - (last ?? 0)) : range?.first.flatMap { Int($0) } ?? 0
            if start == 0, let last, !request.hasPrefix("HEAD ") { requestedHead(last + 1) }
            let end = suffix ? video.count - 1 : min(last ?? video.count - 1, video.count - 1)
            guard start >= 0, start <= end else { connection.cancel(); return }
            var headers = ["HTTP/1.1 " + (range == nil ? "200 OK" : "206 Partial Content"),
                           "Accept-Ranges: bytes", "Content-Type: video/x-matroska",
                           "Content-Length: \(end - start + 1)", "Connection: close"]
            if range != nil { headers.append("Content-Range: bytes \(start)-\(end)/\(video.count)") }
            var response = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            if !request.hasPrefix("HEAD ") { response.append(video[start...end]) }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    server.start(queue: .global())
    return server
}

@MainActor
@Suite(.serialized)
struct NativePlayerEngineTests {
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), arguments: [true, false])
    func preventsIdleSleepOnlyWhilePlaying(direct: Bool) async throws {
        // 只检查当前进程为播放申请的保护，避免其他应用或系统播放器影响结果。
        func sleepAssertions() throws -> [String] {
            var raw: Unmanaged<CFDictionary>?
            try #require(IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess)
            let processes = try #require(raw?.takeRetainedValue() as? [Int32: [[String: Any]]])
            return (processes[getpid()] ?? []).compactMap { entry in
                guard entry[kIOPMAssertionNameKey] as? String == "Pixon playback" else { return nil }
                return entry[kIOPMAssertionTypeKey] as? String
            }.sorted()
        }

        let awake = [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypePreventUserIdleSystemSleep]
        let video = try makeTestMKV()
        defer { try? FileManager.default.removeItem(at: video) }
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        engine.isMuted = true
        try await engine.load(url: video, preferDirectVideo: direct)
        try await waitUntil { engine.state == .playing && engine.currentTime > 0.1 }
        #expect(try sleepAssertions() == awake)
        engine.pause()
        try await waitUntil { engine.state == .paused }
        #expect(try sleepAssertions().isEmpty)
        engine.play()
        try await waitUntil { engine.state == .playing }
        #expect(try sleepAssertions() == awake)
        engine.stop()
        #expect(try sleepAssertions().isEmpty)

        try await engine.load(url: video, preferDirectVideo: direct)
        try await waitUntil { engine.state == .playing }
        #expect(try sleepAssertions() == awake)
        try await waitUntil { engine.state == .ended }
        #expect(try sleepAssertions().isEmpty)
    }

    @Test func cachedClicksLandOnKeyframesOnlyWhenExactDecodingIsSlow() {
        var frames = KeyframeLanding()
        for time in [250.0, 234.12, 243.2, 243.202, 226] { frames.record(time, epoch: 1) }
        #expect(frames.times == [226, 234.12, 243.2, 250])
        let uhd = 3840.0 * 1634 * 60
        func landing(_ target: Double, from: Double = 168, duration: Double = 2703, rate: Double? = nil,
                     cached: ClosedRange<Double> = 0...400) -> Double? {
            frames.landing(at: target, from: from, duration: duration, pixelRate: rate ?? uhd, cached: cached)
                .map { ($0 * 100).rounded() / 100 }
        }
        #expect(landing(242.6) == 243.21)
        #expect(landing(237) == 234.13)
        #expect(landing(234.9) == 234.13)
        #expect(landing(234.2) == nil) // 紧跟关键帧，精确定位已经够快。
        #expect(landing(237, from: 237) == nil)
        #expect(landing(255, duration: 255) == nil)
        #expect(landing(261, duration: 7200) == nil) // 长片也不应偏离十几秒。
        #expect(landing(242.6, rate: 1280 * 720 * 24) == nil)
        #expect(landing(237, duration: 600) == nil) // 短片中的偏移会很明显。
        #expect(landing(237, from: 235) == nil) // 往前点不能后退。
        #expect(landing(242.6, from: 243) == nil) // 往回点不能前进。
        #expect(landing(242.6, cached: 240...400) == nil)
        #expect(landing(237.5, cached: 230...240) == 234.13)
        #expect(landing(100) == nil)
        frames.reset()
        frames.record(20, epoch: 1)
        #expect(frames.times.isEmpty)
        frames.record(20, epoch: 2)
        #expect(frames.times == [20])
        frames.record(21, epoch: 3)
        frames.record(22, epoch: 2)
        #expect(frames.times == [21])
    }

    @Test func sourceReadRateUsesActualIntervalsAndResetsWithTheSource() {
        var meter = SourceReadMeter()
        #expect(meter.sample(bytes: 0, now: 1) == nil)
        #expect(meter.sample(bytes: 0, now: 2) == nil)
        #expect(meter.sample(bytes: 5_300_000, now: 2.5) == 10_600_000)
        #expect(meter.sample(bytes: 5_300_000, now: 3.5) == 0)
        #expect(meter.sample(bytes: 100, now: 4) == nil)
        #expect(meter.sample(bytes: 300, now: 6) == 100)
        #expect(meter.sample(bytes: nil, now: 7) == nil)
        #expect(meter.sample(bytes: 2_000, now: 8) == nil)
        #expect(meter.sample(bytes: 2_001, now: 8) == nil)
    }

    @Test func audioOutputDefaultsToCompatibilityForMissingOrInvalidSettings() throws {
        let suite = "AudioOutputTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AudioOutputMode.current(in: defaults).bridgeMode == .surroundCompat)
        defaults.set("unknown", forKey: AudioOutputMode.defaultsKey)
        #expect(AudioOutputMode.current(in: defaults).bridgeMode == .surroundCompat)
        defaults.set(AudioOutputMode.lossless.rawValue, forKey: AudioOutputMode.defaultsKey)
        #expect(AudioOutputMode.current(in: defaults).bridgeMode == .lossless)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func audioOutputChangesOnlyWhenLoadingAnotherVideo() async throws {
        let key = AudioOutputMode.defaultsKey
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let video = try makeTestMKV(duration: 8)
        let surround = video.appendingPathExtension("surround.mkv")
        defer { for file in [video, surround] { try? FileManager.default.removeItem(at: file) } }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-v", "error", "-i", video.path, "-f", "lavfi", "-i", "anullsrc=r=48000:cl=7.1",
                             "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s24le", "-shortest", surround.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)

        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        engine.isMuted = true
        defaults.removeObject(forKey: key)
        try await engine.load(url: surround)
        try await waitUntil { engine.state == .playing && engine.currentTime > 0.1 }
        #expect(engine.backend.audioDelivery == .bridged)
        #expect(engine.backend.activeAudioDecoder?.contains("EAC3") == true)
        defaults.set(AudioOutputMode.lossless.rawValue, forKey: key)
        await engine.seek(to: 3, exact: true)
        try await waitUntil { engine.state == .playing && engine.currentTime >= 3 && !engine.isSeeking }
        #expect(engine.backend.activeAudioDecoder?.contains("EAC3") == true)

        try await engine.load(url: surround)
        try await waitUntil { engine.state == .playing && engine.currentTime > 0.1 }
        #expect(engine.backend.audioDelivery == .bridged)
        #expect(engine.backend.activeAudioDecoder?.contains("FLAC") == true)
        try await engine.load(url: video)
        #expect(engine.backend.audioDelivery == .streamCopy)
        defaults.set(AudioOutputMode.compatible.rawValue, forKey: key)
        try await engine.load(url: surround)
        #expect(engine.backend.activeAudioDecoder?.contains("EAC3") == true)
    }

    @Test func errorReasonsUseEngineCodesInsteadOfLocalizedText() {
        func reason(_ kind: PlaybackErrorKind, code: Int? = nil) -> PlaybackFailureReason? {
            PlaybackFailureReason(PlaybackErrorInfo(kind: kind, message: "同一条提示", underlyingCode: code))
        }
        #expect(reason(.sourceRefused, code: 403) == .accessDenied)
        #expect(reason(.sourceRefused, code: 404) == .missing)
        #expect(reason(.sourceRateLimited) == .busy)
        #expect(reason(.hlsFormatUnsupported) == .unsupported)
        #expect(reason(.sourceOpenFailed) == nil)
        #expect(PlaybackFailureReason(PlaybackErrorInfo(kind: .sourceOpenFailed, message: "超时",
                underlyingDomain: NSURLErrorDomain, underlyingCode: URLError.timedOut.rawValue)) == .network)
    }

    @Test func externalSubtitlesDoNotAdvanceBeyondTheLastVisibleInstant() {
        #expect(NativePlayerEngine.externalSubtitleTime(24.958, duration: 25) == 24.958)
        #expect(NativePlayerEngine.externalSubtitleTime(25, duration: 25) < 25)
        #expect(NativePlayerEngine.externalSubtitleTime(25.02, duration: 25) == 24.999)
        #expect(NativePlayerEngine.externalSubtitleTime(25, duration: 0) == 25)
        #expect(NativePlayerEngine.externalSubtitleTime(25, duration: .infinity) == 25)
    }

    @Test func directVideoProgressDoesNotRunAheadWhileSourceIsSilent() {
        var frames = DirectVideoFrames()
        #expect(frames.sample(clock: 156, now: 0).position == 156)
        let first = frames.record(158.792, generation: 1, now: 1)
        #expect(first)
        #expect(frames.sample(clock: 158.5, now: 1.1).position == 158.5)
        #expect(!frames.sample(clock: 159, now: 1.2).waiting)
        let stalled = frames.sample(clock: 171.765, now: 14)
        #expect(stalled.position == 158.792)
        #expect(stalled.waiting)
        let sameQueue = frames.record(159.75, generation: 1, now: 15)
        #expect(!sameQueue)
        let catchingUp = frames.sample(clock: 171.765, now: 15.1)
        #expect(catchingUp.position == 159.75)
        #expect(!catchingUp.waiting)
        _ = frames.record(172, generation: 1, now: 16)
        #expect(frames.sample(clock: 171.765, now: 16.1).position == 171.765)
    }

    @Test func newDirectVideoIgnoresLateFramesFromPriorSeek() {
        var frames = DirectVideoFrames()
        _ = frames.record(430, generation: 3, now: 1)
        frames.invalidate()
        _ = frames.record(431, generation: 3, now: 2)
        #expect(frames.sample(clock: 800, now: 3).position == 800)
        let newQueue = frames.record(12, generation: 4, now: 4)
        #expect(newQueue)
        _ = frames.record(814, generation: 3, now: 4.1)
        #expect(frames.sample(clock: 22, now: 9).position == 12)
        _ = frames.record(900, generation: 5, now: 10)
        #expect(frames.sample(clock: 899, now: 10.1).position == 899)
        _ = frames.record(.nan, generation: 5, now: 10.2)
        #expect(frames.sample(clock: 910, now: 11).position == 900)
    }

    @Test func directDecoderDoesNotClaimSoftwareWhenHardwareMayBeActive() {
        let direct = NativePlayerEngine.decoderDescription(path: .software, codec: "h264",
                                                          decoder: "libavcodec H264 (SW)", hardwarePreferred: true)
        #expect(direct.contains("硬解优先"))
        #expect(!direct.contains("(SW)"))
        #expect(NativePlayerEngine.decoderDescription(path: .native, codec: "h264", decoder: "VideoToolbox H264 (HW)",
                                                      hardwarePreferred: false).contains("(HW)"))
        #expect(NativePlayerEngine.decoderDescription(path: .software, codec: "vc1", decoder: "libavcodec VC1 (SW)",
                                                      hardwarePreferred: false).contains("(SW)"))
    }

    private func playbackWindow(for engine: NativePlayerEngine) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerSurface(engine: engine))
        window.orderFront(nil)
        return window
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), .timeLimit(.minutes(2)))
    func styledASSKeepsAuthoredAppearanceAndPlainLearningText() async throws {
        let video = try makeTestMKV(duration: 8)
        let subtitle = video.deletingPathExtension().appendingPathExtension("ass")
        let muxed = video.deletingPathExtension().appendingPathExtension("styled.mkv")
        defer {
            for url in [video, subtitle, muxed] { try? FileManager.default.removeItem(at: url) }
        }
        try (ASSSubtitleRendererTests.header + "\nDialogue: 0,0:00:00.20,0:00:03.50,Default,,0,0,0,,{\\pos(80,60)}Styled dialogue\nDialogue: 1,0:00:00.20,0:00:03.50,Default,,0,0,0,,{\\pos(320,180)}Second line\n")
            .write(to: subtitle, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-v", "error", "-i", video.path, "-i", subtitle.path,
                             "-map", "0", "-map", "1", "-c", "copy", "-metadata:s:s:0", "language=eng",
                             "-disposition:s:0", "default", muxed.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        engine.setBitmapSubtitleRecognitionEnabled(true, language: "eng")
        try await engine.load(url: muxed)
        try await waitUntil {
            (0.5...3).contains(engine.backend.sourceTime)
                && !engine.currentSubtitleImages.isEmpty && engine.recognizedSubtitleCues.count >= 2
        }
        #expect(engine.currentSubtitleText == nil)
        #expect(engine.recognizedSubtitleCues.contains { $0.text == "Styled dialogue" })
        #expect(engine.recognizedSubtitleCues.contains { $0.text == "Second line" })
        let image = try #require(engine.currentSubtitleImages.first)
        #expect(image.position.minY < 0.3)
        #expect(image.position.minX < 0.2)
        #expect(engine.hasStyledSubtitleTrack)
        engine.usesOriginalSubtitleStyle = false
        #expect(engine.currentSubtitleImages.isEmpty)
        #expect(engine.currentSubtitleText?.contains("Styled dialogue") == true)
        #expect(engine.currentSubtitleText?.contains("Second line") == true)
        engine.usesOriginalSubtitleStyle = true
        #expect(engine.currentSubtitleText == nil)
        try await waitUntil { !engine.currentSubtitleImages.isEmpty }
        engine.selectSubtitle(nil)
        #expect(engine.currentSubtitleImages.isEmpty)
        #expect(engine.currentSubtitleText == nil)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), .timeLimit(.minutes(2)))
    func learningSubtitleTrackSurvivesVideoTrackChangesAndPause() async throws {
        let video = try makeTestMKV(duration: 8)
        let english = video.deletingPathExtension().appendingPathExtension("en.srt")
        let chinese = video.deletingPathExtension().appendingPathExtension("zh.srt")
        let muxed = video.deletingPathExtension().appendingPathExtension("dual.mkv")
        defer {
            for url in [video, english, chinese, muxed] { try? FileManager.default.removeItem(at: url) }
        }
        try "1\n00:00:00,200 --> 00:00:07,500\nHello, welcome back.\n".write(to: english, atomically: true, encoding: .utf8)
        try "1\n00:00:00,200 --> 00:00:07,500\n你好，欢迎回来。\n".write(to: chinese, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-v", "error", "-i", video.path, "-i", english.path, "-i", chinese.path,
                             "-map", "0", "-map", "1", "-map", "2", "-c", "copy",
                             "-metadata:s:s:0", "language=eng", "-disposition:s:0", "default",
                             "-metadata:s:s:1", "language=zho", muxed.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        try await engine.load(url: muxed, startAt: 1, autoplay: false)
        try await waitUntil { engine.state == .paused && engine.subtitleOptions.count == 2 }
        let englishID = try #require(engine.subtitleOptions.first { $0.language == "eng" }?.id)
        let chineseID = try #require(engine.subtitleOptions.first { $0.language == "zho" }?.id)
        #expect(engine.selectedSubtitleID == chineseID)
        engine.setBitmapSubtitleRecognitionEnabled(true, language: "eng", trackID: englishID)
        engine.selectSubtitle(chineseID)
        try await waitUntil {
            engine.currentSubtitleText?.contains("你好") == true && !engine.recognizedSubtitleCues.isEmpty
        }
        #expect(engine.recognizedSubtitleCues.allSatisfy { $0.text == "Hello, welcome back." })
        engine.setLearningCompanionSubtitle(chineseID, language: "zho")
        try await waitUntil { !engine.recognizedCompanionSubtitleCues.isEmpty }
        #expect(engine.recognizedCompanionSubtitleCues.allSatisfy { $0.text == "你好，欢迎回来。" })
        #expect(engine.recognizedSubtitleCues.allSatisfy { $0.text == "Hello, welcome back." })
        #expect(engine.selectedSubtitleID == chineseID)
        let cached = engine.recognizedSubtitleCues
        let cachedChinese = engine.recognizedCompanionSubtitleCues
        engine.pauseBitmapSubtitleRecognition()
        #expect(engine.recognizedSubtitleCues == cached)
        #expect(engine.recognizedCompanionSubtitleCues == cachedChinese)
        #expect(!engine.isRecognizingBitmapSubtitles)
        #expect(engine.selectedSubtitleID == chineseID)
        engine.selectSubtitle(nil)
        #expect(engine.currentSubtitleText == nil)
        #expect(engine.recognizedSubtitleCues == cached)
        #expect(engine.recognizedCompanionSubtitleCues == cachedChinese)
        engine.setBitmapSubtitleRecognitionEnabled(true, language: "eng", trackID: englishID)
        #expect(engine.selectedSubtitleID == nil)
        #expect(engine.recognizedSubtitleCues.contains { $0.text == "Hello, welcome back." })
        #expect(engine.recognizedCompanionSubtitleCues.contains { $0.text == "你好，欢迎回来。" })
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), .timeLimit(.minutes(2)), arguments: [0, 600])
    func subtitleRecognitionConfiguredBeforeLoadWorksWithoutSwitchingTracks(offset: Int) async throws {
        let video = try makeTestMKV()
        let subtitle = video.deletingPathExtension().appendingPathExtension("srt")
        let muxed = video.deletingPathExtension().appendingPathExtension("subtitled.mkv")
        defer {
            for url in [video, subtitle, muxed] { try? FileManager.default.removeItem(at: url) }
        }
        try "1\n00:00:00,200 --> 00:00:03,500\nHello, welcome back.\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-v", "error", "-i", video.path, "-i", subtitle.path,
                             "-map", "0", "-map", "1", "-c", "copy",
                             "-metadata:s:s:0", "language=eng", "-disposition:s:0", "default", "-output_ts_offset", "\(offset)", muxed.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        engine.setBitmapSubtitleRecognitionEnabled(true, language: "eng")
        try await engine.load(url: muxed)
        try await waitUntil(timeout: 8) { !engine.recognizedSubtitleCues.isEmpty }
        #expect(engine.recognizedSubtitleCues.first?.text == "Hello, welcome back.")
        // 原盘的首帧可能从第 600 秒开始，画面上的字幕仍应在第一秒出现。
        try await waitUntil(timeout: 5) { engine.currentSubtitleText == "Hello, welcome back." }
        #expect(engine.currentTime < 4)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), arguments: [0, 600])
    func externalASSAppearsOnResumeAndClearsBetweenEpisodes(offset: Int) async throws {
        let video = try makeTestMKV(duration: 12)
        let shifted = video.appendingPathExtension("shifted.mkv")
        let subtitle = video.deletingPathExtension().appendingPathExtension("ass")
        defer {
            try? FileManager.default.removeItem(at: video)
            try? FileManager.default.removeItem(at: shifted)
            try? FileManager.default.removeItem(at: subtitle)
        }
        if offset != 0 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-v", "error", "-i", video.path, "-c", "copy", "-output_ts_offset", "\(offset)", shifted.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        let ass = ASSSubtitleRendererTests.header + "\nDialogue: 0,0:00:01.00,0:00:11.00,Default,,0,0,0,,字幕测试\n"
        try ass.write(to: subtitle, atomically: true, encoding: .utf8)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        try await engine.load(url: offset == 0 ? video : shifted, startAt: 4, autoplay: false)
        #expect(engine.subtitleOptions.isEmpty)
        engine.addExternalSubtitle(URLRequest(url: subtitle), name: "简体中文", language: "zh-CN")
        let id = try #require(engine.subtitleOptions.first?.id)
        try await waitUntil(timeout: 5) { !engine.currentSubtitleImages.isEmpty }
        #expect(engine.selectedSubtitleID == id && engine.hasStyledSubtitleTrack)
        engine.setNativeSubtitlesVisible(false)
        #expect(engine.currentSubtitleImages.isEmpty)
        engine.setNativeSubtitlesVisible(true)
        try await waitUntil(timeout: 5) { !engine.currentSubtitleImages.isEmpty }
        engine.setSubtitleRenderSize(CGSize(width: 3840, height: 2160))
        engine.setNativeSubtitlesVisible(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(engine.currentSubtitleImages.isEmpty)
        engine.setNativeSubtitlesVisible(true)
        try await waitUntil(timeout: 5) { engine.currentSubtitleImages.first?.canvasSize.width == 3840 }
        engine.isMuted = true
        engine.play()
        try await waitUntil(timeout: 5) { engine.currentTime > 4.25 }
        engine.pause()
        #expect(!engine.currentSubtitleImages.isEmpty)
        engine.selectSubtitle(nil)
        #expect(engine.currentSubtitleImages.isEmpty && engine.currentSubtitleText == nil)
        engine.usesOriginalSubtitleStyle = false
        engine.selectSubtitle(id)
        try await waitUntil(timeout: 5) { engine.currentSubtitleText == "字幕测试" }
        engine.stop()
        try await engine.load(url: video, autoplay: false)
        #expect(engine.subtitleOptions.isEmpty && engine.selectedSubtitleID == nil)
        #expect(engine.currentSubtitleImages.isEmpty && engine.currentSubtitleText == nil)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func largeASSKeepsPlainTextAndRedrawsAfterBackwardSeek() async throws {
        let video = try makeTestMKV(duration: 8)
        let subtitle = video.deletingPathExtension().appendingPathExtension("ass")
        defer {
            try? FileManager.default.removeItem(at: video)
            try? FileManager.default.removeItem(at: subtitle)
        }
        var ass = ASSSubtitleRendererTests.header + "\nDialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\i1}First\n"
        for index in 1..<20_000 {
            let minute = index / 60 + 1
            let time = String(format: "%d:%02d:%02d", minute / 60, minute % 60, index % 60)
            ass += "Dialogue: 0,\(time).00,\(time).90,Default,,0,0,0,,{\\an8}Line \(index)\n"
        }
        try ass.write(to: subtitle, atomically: true, encoding: .utf8)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        try await engine.load(url: video, startAt: 2, autoplay: false)
        engine.addExternalSubtitle(URLRequest(url: subtitle), name: "English", language: "eng")
        try await waitUntil { !engine.currentSubtitleImages.isEmpty }
        #expect(engine.backend.subtitleCues.count == 20_000)
        await engine.seek(to: 5, exact: true)
        try await waitUntil { !engine.isSeeking && engine.currentSubtitleImages.isEmpty }
        await engine.seek(to: 2, exact: true)
        try await waitUntil { !engine.currentSubtitleImages.isEmpty }
        engine.usesOriginalSubtitleStyle = false
        try await waitUntil { engine.currentSubtitleText == "First" }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func pauseImmediatelyAfterDirectSeekPresentsTheTargetAndRespectsNewerSeek() async throws {
        let video = try makeTestMKV(duration: 12)
        defer { try? FileManager.default.removeItem(at: video) }
        let server = try serveVideo(video)
        defer { server.cancel() }
        try await waitUntil { (server.port?.rawValue ?? 0) > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/sample.mkv"))
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        try await engine.load(url: url, preferDirectVideo: true)
        try await waitUntil { engine.state == .playing && engine.currentTime > 0.15 }
        await engine.seek(to: 7.3, exact: true)
        engine.pause()
        try await waitUntil(timeout: 4) { engine.state == .paused && !engine.isSeeking && abs(engine.currentTime - 7.3) < 0.25 }
        engine.play()
        try await waitUntil { engine.state == .playing }
        await engine.seek(to: 3.5, exact: true)
        engine.pause()
        await engine.seek(to: 9, exact: true)
        try await waitUntil(timeout: 4) { engine.state == .paused && !engine.isSeeking && abs(engine.currentTime - 9) < 0.2 }
        try await Task.sleep(for: .milliseconds(450))
        #expect(abs(engine.currentTime - 9) < 0.2)
        #expect(engine.state == .paused)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func directSeekHidesDestinationSubtitleUntilThePictureChanges() async throws {
        let video = try makeTestMKV(duration: 12)
        let subtitle = video.deletingPathExtension().appendingPathExtension("srt")
        defer {
            try? FileManager.default.removeItem(at: video)
            try? FileManager.default.removeItem(at: subtitle)
        }
        try "1\n00:00:00,000 --> 00:00:05,000\nBefore\n\n2\n00:00:06,000 --> 00:00:11,000\nAfter\n"
            .write(to: subtitle, atomically: true, encoding: .utf8)
        let server = try serveVideo(video)
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/sample.mkv"))
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        try await engine.load(url: url, preferDirectVideo: true)
        engine.addExternalSubtitle(URLRequest(url: subtitle), name: "English", language: "eng")
        try await waitUntil { engine.currentTime > 0.2 && engine.currentSubtitleText == "Before" }
        engine.pause()
        try await waitUntil { engine.state == .paused }
        // 跳转开始后，进度条可以先到目标时间，字幕不能提前盖在旧画面上。
        var samples = 0
        let observer = engine.backend.clock.$currentTime.sink { _ in
            if engine.isSeeking {
                samples += 1
                #expect(engine.currentSubtitleText == nil)
            }
        }
        defer { observer.cancel() }
        await engine.seek(to: 7, exact: true)
        try await waitUntil { engine.currentSubtitleText == "After" }
        #expect(!engine.isSeeking)
        #expect(engine.state == .paused)
        await engine.seek(to: 2, exact: true)
        try await waitUntil { engine.currentSubtitleText == "Before" }
        #expect(!engine.isSeeking)
        #expect(samples > 0)
        #expect(engine.state == .paused)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func rapidSkipsAccumulateAndExplicitSeekWins() async throws {
        let video = try makeTestMKV(duration: 16)
        defer { try? FileManager.default.removeItem(at: video) }
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        try await engine.load(url: video, autoplay: false)
        await engine.seek(to: 2, exact: true)
        engine.skip(by: 3)
        engine.skip(by: 3)
        engine.skip(by: -1)
        try await waitUntil(timeout: 4) { !engine.isSeeking && abs(engine.currentTime - 7) < 0.1 }
        engine.skip(by: 3)
        await engine.seek(to: 4, exact: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(engine.currentTime - 4) < 0.1 && engine.state == .paused)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func discMenuAppliesOnlyChangedTracksAndRespectsSubtitlesOff() async throws {
        let video = try makeTestMKV(duration: 8)
        let text = video.appendingPathExtension("srt")
        let muxed = video.appendingPathExtension("tracks.mkv")
        defer { for file in [video, text, muxed] { try? FileManager.default.removeItem(at: file) } }
        try "1\n00:00:00,000 --> 00:00:07,000\nTest\n".write(to: text, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-v", "error", "-i", video.path, "-i", text.path, "-map", "0", "-map", "0:a",
                             "-map", "1", "-map", "1", "-c", "copy", muxed.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let player = try NativePlayerEngine()
        defer { player.stop() }
        player.isMuted = true
        let memory = AudioMemory(account: "test", item: UUID().uuidString, series: nil)
        defer { UserDefaults.standard.removeObject(forKey: memory.key(nil)) }
        try await player.load(url: muxed, autoplay: false, memory: memory)
        try await waitUntil { player.state == .paused && player.subtitleOptions.count == 2 && player.audioOptions.count == 2 }
        #expect(memory.choices(title: nil).isEmpty)
        await player.seek(to: 3, exact: true)
        try await waitUntil(timeout: 4) { abs(player.currentTime - 3) < 0.5 && !player.isSeeking }
        let second = player.subtitleOptions[1].id
        let audio = player.audioOptions[1].id
        var returned = false
        let menu = DiscMenuPlayer(primary: player) { _ in returned = true }
        menu.handle(.tracks(audio: 1, subtitle: 1))
        menu.handle(.selection(audio: nil, subtitle: 2))
        menu.handle(.selection(audio: 2, subtitle: nil))
        menu.dismiss()
        try await waitUntil { returned && player.backend.activeAudioTrackIndex == audio && player.state == .paused }
        #expect(player.selectedSubtitleID == second)
        let tracks = player.backend.audioTracks.map(AudioMemory.Track.init)
        #expect(memory.preferredID(in: tracks) == audio)
        #expect(abs(player.currentTime - 3) < 0.5)
        let next = DiscMenuPlayer(primary: player) { _ in }
        next.handle(.selection(audio: nil, subtitle: 0))
        next.dismiss()
        #expect(player.selectedSubtitleID == nil)
        #expect(player.selectedAudioID == audio)
        #expect(player.selectedAudioTrack?.id == audio)
        player.selectAudio(-1)
        #expect(memory.preferredID(in: tracks) == audio)
        try await player.load(url: muxed, autoplay: false, memory: memory, preferredAudioID: memory.preferredID(in: tracks))
        #expect(player.backend.activeAudioTrackIndex == audio)
    }

    // Tools/DiscMenu/test/make_discs.py 生成的三音轨原盘。第三条在第 6 秒才有数据。
    @Test(.enabled(if: FileManager.default.fileExists(atPath: audioDisc.path)), .timeLimit(.minutes(2)))
    func consecutiveDiscAudioSelections() async throws {
        let server = try serveVideo(audioDisc)
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/movie.iso"))
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        let memory = AudioMemory(account: "test", item: UUID().uuidString, series: nil, sourceID: "test-disc")
        defer {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(memory.key(0)) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        for paused in [true, false] {
            UserDefaults.standard.removeObject(forKey: memory.key(0))
            try await engine.load(url: url, startAt: 15, memory: memory)
            try await waitUntil { engine.state == .playing && engine.currentTime > 15.6 }
            try #require(engine.backend.playbackBackend == .native)
            let tracks = engine.backend.audioTracks
            try #require(tracks.count == 3 && tracks[1].channels == 6 && tracks[2].channels == 0)
            let complete = tracks[1].id
            let late = tracks[2].id
            let start = engine.currentTime
            if paused {
                engine.pause()
                try await waitUntil { engine.state == .paused }
                engine.selectAudio(complete)
                try await waitUntil { !engine.isChangingAudio }
                #expect(engine.backend.activeAudioTrackIndex == complete)
                #expect(engine.state == .paused)
                #expect(abs(engine.currentTime - start) < 0.5)
                engine.selectAudio(late)
            } else {
                engine.selectAudio(late)
                let deadline = ContinuousClock.now + .seconds(3)
                while engine.state != .loading && ContinuousClock.now < deadline { await Task.yield() }
                try #require(engine.state == .loading)
                engine.selectAudio(complete)
            }
            let wanted = paused ? late : complete
            try await waitUntil { !engine.isChangingAudio && engine.state.isActive && !engine.isSeeking }
            #expect(engine.backend.playbackBackend == .software)
            #expect(engine.backend.activeAudioTrackIndex == wanted)
            #expect(engine.selectedAudioID == wanted)
            #expect(memory.choices(title: 0).first?.match(in: tracks.map(AudioMemory.Track.init)) == wanted)
            if paused {
                #expect(engine.state == .paused)
                #expect(abs(engine.currentTime - start) < 0.5)
                engine.play()
                try await waitUntil(timeout: 12) { engine.currentTime >= start + 7.5 }
                #expect(engine.currentTime < start + 9)
            }
            engine.stop()
            if paused {
                for attempt in 1...2 {
                    let target = memory.discTarget(title: 0)
                    try await engine.load(url: url, startAt: 15, memory: memory)
                    try await waitUntil { engine.state == .playing && engine.currentTime > 15.2 }
                    let source = try #require(engine.shareDiscSource())
                    defer { source.release() }
                    let bytes = try #require(source.probeBytes)
                    #expect(bytes == 8 << 20)
                    #expect(source.stats.probeAttempts == (attempt == 1 ? 3 : 1))
                    #expect(target.budgets(size: source.totalSize).first == bytes)
                    #expect(engine.backend.activeAudioTrackIndex == late)
                    engine.stop()
                }
            }
        }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func lateChineseSubtitleAndExplicitOffPersistAcrossEpisodes() async throws {
        let video = try makeTestMKV(duration: 8)
        let text = video.appendingPathExtension("srt")
        defer { for file in [video, text] { try? FileManager.default.removeItem(at: file) } }
        try "1\n00:00:00,000 --> 00:00:07,000\n你好\n".write(to: text, atomically: true, encoding: .utf8)
        let engine = try NativePlayerEngine()
        defer { engine.stop() }
        let account = UUID().uuidString
        let memory = AudioMemory(account: account, item: "a", series: "show")
        defer {
            UserDefaults.standard.removeObject(forKey: memory.key(nil) + ".subtitle")
            UserDefaults.standard.removeObject(forKey: memory.seriesKey! + ".subtitle")
        }
        let request = URLRequest(url: text)
        try await engine.load(url: video, autoplay: false, memory: memory,
                              subtitles: [(request, "English", "eng", false)])
        let english = try #require(engine.selectedSubtitleID)
        engine.addExternalSubtitle(request, name: "简体中文", language: "zh-CN")
        #expect(engine.selectedSubtitleID != english)
        engine.selectSubtitle(english)
        let next = AudioMemory(account: account, item: "b", series: "show")
        try await engine.load(url: video, autoplay: false, memory: next,
                              subtitles: [(request, "简体中文", "zh-CN", false), (request, "English", "eng", false)])
        #expect(engine.selectedSubtitleID == engine.subtitleOptions.last?.id)
        try await engine.load(url: video, autoplay: false, memory: memory,
                              subtitles: [(request, "English", "eng", false)])
        engine.selectSubtitle(nil)
        try await engine.load(url: video, autoplay: false, memory: next,
                              subtitles: [(request, "简体中文", "zh-CN", false)])
        #expect(engine.selectedSubtitleID == nil)
        engine.addExternalSubtitle(request, name: "繁体中文", language: "zh-TW")
        #expect(engine.selectedSubtitleID == nil)
    }

    @Test func bitmapSubtitleKeepsDiscCanvasPosition() throws {
        let context = CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8,
                                bytesPerRow: 40, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let image = try #require(context?.makeImage())
        let subtitle = NativeSubtitleImage(id: 1, cgImage: image,
                                           position: CGRect(x: 0.25, y: 0.8, width: 0.5, height: 0.1),
                                           canvasSize: CGSize(width: 1_920, height: 1_080))
        let frame = subtitle.frame(in: CGRect(x: 100, y: 50, width: 960, height: 540))
        #expect(frame == CGRect(x: 340, y: 482, width: 480, height: 54))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), .timeLimit(.minutes(2)))
    func nativeSurfaceResizesAndSwitchesCodecsWithoutRebuildingTheWindow() async throws {
        let h264 = try makeTestMKV()
        let hevc = try makeTestMKV(duration: 3, videoCodec: "hevc_videotoolbox")
        defer {
            try? FileManager.default.removeItem(at: h264)
            try? FileManager.default.removeItem(at: hevc)
        }

        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        let host = try #require(window.contentView)

        try await engine.load(url: h264, autoplay: false)
        try await waitUntil {
            engine.state == .paused && engine.presentationSize.width > 0
                && engine.diagnostics().startupMilliseconds != nil
        }
        #expect(engine.presentationSize == CGSize(width: 640, height: 360))
        #expect(engine.sourceVideoCodec?.lowercased() == "h264")
        #expect(engine.sourceVideoFrameRate == 24)
        #expect(engine.sourceVideoFormat == .sdr)
        #expect(engine.diagnostics().startupStage == "首帧已显示")
        #expect(engine.diagnostics().startupMilliseconds ?? 0 > 0)
        func videoLayer(in layer: CALayer) -> CALayer? {
            if layer is AVPlayerLayer || layer is AVSampleBufferDisplayLayer { return layer }
            for child in layer.sublayers ?? [] {
                if let found = videoLayer(in: child) { return found }
            }
            return nil
        }
        // SwiftUI 的装饰视图可能随系统版本和布局变化，直接检查承载画面的播放器视图。
        func playerView(in view: NSView) -> AetherPlayerView? {
            if let player = view as? AetherPlayerView { return player }
            for child in view.subviews {
                if let player = playerView(in: child) { return player }
            }
            return nil
        }
        let root = try #require(host.layer)
        let originalView = try #require(playerView(in: host))
        let surface = try #require(videoLayer(in: root))
        let canvas = surface.bounds.size
        #expect(canvas.width > 0 && canvas.height > 0)

        // 反复改变窗口尺寸，视频层保持原画布，只有最终显示区域跟随窗口。
        for playing in [false, true] {
            if playing {
                engine.play()
                try await waitUntil { engine.state == .playing }
            }
            for i in 0..<32 {
                let width = CGFloat(720 + abs(i % 16 - 8) * 80)
                let videoHeight = width * 9 / 16
                let size = CGSize(width: width, height: videoHeight + (i % 2 == 0 ? 0 : 70))
                window.setContentSize(size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(12))
                #expect(videoLayer(in: root) === surface)
                #expect(surface.bounds.size == canvas)
                if let player = surface as? AVPlayerLayer { #expect(player.isReadyForDisplay) }
                let displayed = surface.convert(surface.bounds, to: root)
                #expect(abs(displayed.width - size.width) <= 1 && abs(displayed.height - videoHeight) <= 1)
                #expect(abs(displayed.midX - size.width / 2) <= 1 && abs(displayed.midY - size.height / 2) <= 1)
                #expect(engine.state == (playing ? .playing : .paused))
            }
        }
        engine.pause()
        try await waitUntil { engine.state == .paused }

        await engine.seek(to: 1.5, exact: true)
        #expect(abs(engine.currentTime - 1.5) < 0.5)
        #expect(!engine.isSeeking)
        #expect(!engine.isBuffering)
        #expect(!engine.isWaitingForMedia)

        try await engine.load(url: hevc, autoplay: false)
        try await waitUntil { engine.state == .paused && engine.videoDescription?.contains("HEVC") == true }
        #expect(engine.sourceVideoCodec?.lowercased() == "hevc")
        #expect(window.contentView === host)
        #expect(playerView(in: host) === originalView)
        #expect(videoLayer(in: root) != nil)
        #expect(engine.diagnostics().playbackType?.contains("Apple") == true)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func directResumeBoundsInitialFetchAndStartsAtSavedPosition() async throws {
        let video = try makeTestMKV(duration: 12)
        defer { try? FileManager.default.removeItem(at: video) }
        let requests = Mutex<[Int]>([])
        let server = try serveVideo(video) { count in requests.withLock { $0.append(count) } }
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/cold.mkv"))
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        try await engine.load(url: url, startAt: 6)
        try await waitUntil { engine.state == .playing && !engine.isWaitingForMedia && engine.currentTime > 6.1 }
        #expect(engine.currentTime < 7.5)
        let initialBytes = try #require(requests.withLock { $0.first })
        #expect(initialBytes == 4 * 1024 * 1024)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)))
    func resumeUsesPrewarmedOpeningAndWaitsThroughPreroll() async throws {
        let video = try makeTestMKV(duration: 12)
        defer { try? FileManager.default.removeItem(at: video) }
        let server = try serveVideo(video)
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/resume.mkv"))
        let headers = ["User-Agent": "PixonTest"]
        await NativePlayerEngine.prewarmResume(url: url, httpHeaders: headers)
        try #require(NativePlayerEngine.isPrewarmed(url: url))

        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        try await engine.load(url: url, startAt: 5, httpHeaders: headers)
        let item = try #require(engine.backend.currentAVPlayer?.currentItem)
        #expect(item.preferredForwardBufferDuration == 1)
        try await waitUntil {
            if engine.state == .playing && engine.isPrerolling {
                #expect(engine.isWaitingForMedia)
            }
            return engine.state == .playing && engine.currentTime > 5.1 && !engine.isPrerolling
        }
        #expect(!NativePlayerEngine.isPrewarmed(url: url))
        #expect(!engine.isWaitingForMedia)
        try await waitUntil { item.preferredForwardBufferDuration == 4 }
        await engine.seek(to: 7, exact: true)
        #expect(item.preferredForwardBufferDuration == 4)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), arguments: [false, true])
    func remoteVideoReadsAheadPastTheDefaultWindow(direct: Bool) async throws {
        let video = try makeTestMKV(duration: 120)
        defer { try? FileManager.default.removeItem(at: video) }
        let server = try serveVideo(video)
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/long.mkv"))
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true
        try await engine.load(url: url, preferDirectVideo: direct)
        // 测试片能装进最小档位。两种播放路线都应提前读到远超默认 40 秒的位置。
        try await waitUntil {
            engine.bufferedRanges.contains { $0.lowerBound <= engine.currentTime && $0.upperBound > engine.currentTime + 90 }
        }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: ffmpeg)), .timeLimit(.minutes(2)), arguments: [false, true])
    func cachedVideoClicksDragsAndSkipsRemainExact(direct: Bool) async throws {
        let video = try makeTestMKV(duration: 12)
        defer { try? FileManager.default.removeItem(at: video) }
        let engine = try NativePlayerEngine()
        let window = playbackWindow(for: engine)
        defer { engine.stop(); window.close() }
        engine.isMuted = true

        let server = try serveVideo(video)
        defer { server.cancel() }
        try await waitUntil { server.port?.rawValue ?? 0 > 0 }
        let port = try #require(server.port)
        let stream = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/video.mkv"))
        var probe = URLRequest(url: stream)
        probe.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: probe)
        try #require(response.expectedContentLength > 0)
        try await engine.load(url: stream, preferDirectVideo: direct)
        func hasCachedTarget() -> Bool {
            engine.state == .playing && engine.duration > 7.3
                && engine.bufferedRanges.contains { $0.lowerBound <= 7.3 && 7.3 < $0.upperBound }
        }
        let deadline = ContinuousClock.now + .seconds(20)
        var furthest = 0.0
        while !hasCachedTarget(), ContinuousClock.now < deadline {
            furthest = max(furthest, engine.bufferedRanges.map(\.upperBound).max() ?? 0)
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(hasCachedTarget(), "状态 \(engine.state)，时长 \(engine.duration)，缓存最远到 \(furthest)，\(engine.diagnostics().playbackType ?? "")")

        await engine.scrub(to: 7.3, dragged: false)
        #expect(abs(engine.currentTime - 7.3) < 0.1)
        #expect(engine.state == .playing)
        #expect(engine.bufferedRanges.contains { $0.lowerBound <= 6.3 && 6.3 < $0.upperBound })

        engine.pause()
        try await waitUntil { engine.state == .paused }
        await engine.scrub(to: 6.3, dragged: false)
        #expect(abs(engine.currentTime - 6.3) < 0.1)
        #expect(engine.state == .paused)
        await engine.scrub(to: 7.3, dragged: true)
        #expect(abs(engine.currentTime - 7.3) < 0.1)
        #expect(engine.state == .paused)
        await engine.seek(to: 7.6, exact: true)
        #expect(abs(engine.currentTime - 7.6) < 0.1)
        let target = engine.currentTime - 5
        engine.skip(by: -5)
        try await waitUntil { !engine.isSeeking && engine.currentTime < 5 }
        #expect(abs(engine.currentTime - target) < 0.2)
        #expect(engine.state == .paused)
    }
}
