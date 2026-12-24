import AppKit
import Foundation
import Testing
@testable import PlaybackNative

private let discBuild = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().appendingPathComponent("../../../../build/DiscMenu").standardizedFileURL
private let discs = discBuild.appendingPathComponent("test")
private let discsReady = FileManager.default.fileExists(atPath: discs.appendingPathComponent("java").path)

/// 用生成的小型原盘跑完整流程：菜单进程、导航、交还正片。
/// 先运行 Tools/DiscMenu/build.sh 和 Tools/DiscMenu/test/make_discs.py，缺少时跳过。
@Suite(.serialized, .enabled(if: discsReady)) @MainActor
struct DiscMenuDiscTests {
    @MainActor private final class Session {
        let primary: NativePlayerEngine
        let menu: DiscMenuPlayer
        var result: String??

        init(_ name: String, load: Bool = true, stallLimit: Int = 20, startAt: Double? = nil) async throws {
            let url = discs.appendingPathComponent(name)
            primary = try NativePlayerEngine()
            primary.isMuted = true
            if load { try await primary.load(url: url, startAt: startAt) }
            if let startAt {
                for _ in 0..<100 where primary.currentTime < startAt { try await Task.sleep(for: .milliseconds(50)) }
            }
            var report: (String?) -> Void = { _ in }
            menu = DiscMenuPlayer(primary: primary) { report($0) }
            menu.stallLimit = stallLimit
            report = { [weak self] in self?.result = .some($0) }
            menu.open(url: url, headers: [:], contents: discBuild.appendingPathComponent("Contents"))
        }

        func wait(_ seconds: Double = 30, _ condition: () -> Bool) async -> Bool {
            let end = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return condition()
        }

        func close() {
            menu.stop()
            primary.stop()
        }
    }

    private func pixel(_ image: CGImage?, _ x: Int, _ y: Int) -> [UInt8]? {
        guard let image, let data = image.dataProvider?.data as Data? else { return nil }
        return Array(data.dropFirst((y * image.width + x) * 4).prefix(4))
    }

    @Test(arguments: ["menu", "menu.iso"]) func menuOpensOtherCutInMainPlayer(_ name: String) async throws {
        let s = try await Session(name)
        defer { s.close() }
        #expect(s.primary.discTitles.map { Int($0.duration.rounded()) } == [90, 80, 25, 25])
        #expect(await s.wait { s.menu.overlay != nil && s.menu.interactive })
        // 第三个按钮是加长版，应当在主播放器里打开，保留进度、字幕和音轨功能。
        s.menu.pointer(x: 100.0 / 640, y: 260.0 / 360, click: true)
        #expect(await s.wait { s.result != nil })
        #expect(s.result == .some(nil))
        #expect(s.primary.selectedDiscTitleID == 1)
        #expect(abs(s.primary.duration - 80) < 0.5)
        #expect(s.primary.isPlayingFeature)
        #expect(await s.wait { s.primary.state == .playing && s.primary.currentTime > 0.2 })
        await s.primary.seek(to: 60, exact: true)
        #expect(await s.wait { s.primary.currentTime > 60 && s.primary.currentTime < 70 })
    }

    @Test func extraStaysInMenuAndKeysReachFeature() async throws {
        let s = try await Session("menu")
        defer { s.close() }
        #expect(await s.wait { s.menu.overlay != nil && s.menu.interactive })
        let normal = pixel(s.menu.overlay, 100, 170)
        s.menu.key(.down)
        #expect(await s.wait { pixel(s.menu.overlay, 100, 170) != normal })
        s.menu.key(.enter)
        #expect(await s.wait { s.menu.overlay == nil && s.menu.video?.state == .playing })
        #expect(s.result == nil)
        s.menu.topMenu()
        #expect(await s.wait { s.menu.overlay != nil && s.menu.interactive })
        s.menu.pointer(x: 100.0 / 640, y: 80.0 / 360, click: true)
        #expect(await s.wait { s.result != nil })
        #expect(s.primary.selectedDiscTitleID == 0)
        #expect(await s.wait { s.primary.state == .playing })
    }

    @Test func reopeningBluRayKeepsLiveMenuAndUsesLatestPosition() async throws {
        let s = try await Session("menu.iso", startAt: 35)
        defer { s.close() }
        try #require(await s.wait { s.menu.interactive && s.menu.overlay != nil && !s.menu.loading })
        let video = s.menu.video
        let original = pixel(s.menu.overlay, 100, 170)
        s.menu.key(.down)
        try #require(await s.wait { pixel(s.menu.overlay, 100, 170) != original })
        let selected = pixel(s.menu.overlay, 100, 170)
        s.menu.handle(.selection(audio: nil, subtitle: 0))
        s.menu.dismiss()
        try #require(await s.wait { s.result != nil && s.primary.state == .playing && s.primary.currentTime > 35.5 })
        s.primary.pause()
        await s.primary.seek(to: 49.25, exact: true)
        try #require(await s.wait { s.primary.state == .paused && abs(s.primary.currentTime - 49.25) < 0.2 })
        s.result = nil
        try #require(s.menu.reopen())
        #expect(!s.menu.loading && s.menu.interactive)
        #expect(s.menu.video === video)
        #expect(pixel(s.menu.overlay, 100, 170) == selected)
        #expect(s.menu.changedSubtitle == nil)
        s.menu.key(.up)
        try #require(await s.wait(2) { pixel(s.menu.overlay, 100, 170) == original })
        try #require(await s.wait { s.menu.video?.state == .playing || s.menu.video?.state == .ended })
        s.menu.dismiss()
        #expect(s.result == .some(nil))
        #expect(s.primary.state == .paused)
        #expect(abs(s.primary.currentTime - 49.25) < 0.2)
        #expect(s.menu.suspended)
        s.menu.stop()
        #expect(!s.menu.reopen())
    }

    @Test func inactiveMenuFailureCannotInterruptFeature() async throws {
        let s = try await Session("menu.iso")
        defer { s.close() }
        try #require(await s.wait { s.menu.interactive && s.menu.overlay != nil && !s.menu.loading })
        s.menu.dismiss()
        try #require(s.menu.suspended)
        s.primary.pause()
        s.result = nil
        s.menu.handle(.failure("菜单已退出"))
        #expect(s.result == nil)
        #expect(s.primary.state == .paused)
        #expect(!s.menu.reopen())
    }

    @Test(arguments: ["menu.iso", "intro"]) func discPlayPreparesMenuWithoutInterruptingFeature(_ name: String) async throws {
        let s = try await Session(name)
        defer { s.close() }
        if name == "intro" {
            try #require(await s.wait { s.menu.playingIntro && s.menu.video?.state == .playing })
            s.menu.skipIntro()
        }
        try #require(await s.wait { s.menu.interactive && s.menu.overlay != nil })
        s.menu.key(.enter)
        try #require(await s.wait { s.result != nil && s.primary.currentTime > 0.2 })
        try #require(await s.wait(5) { s.menu.suspended && s.menu.interactive && s.menu.overlay != nil })
        #expect(s.primary.state == .playing)
        #expect(s.menu.video == nil)
        let normal = pixel(s.menu.overlay, 100, 170)
        try #require(s.menu.reopen())
        #expect(!s.menu.loading)
        s.menu.key(.down)
        #expect(await s.wait(2) { pixel(s.menu.overlay, 100, 170) != normal })
        s.menu.dismiss()
        #expect(s.primary.state == .playing)
    }

    @Test func playingIntroIsNotTreatedAsStalled() async throws {
        let s = try await Session("intro", stallLimit: 4)
        defer { s.close() }
        #expect(await s.wait { s.menu.playingIntro })
        #expect(await s.wait { s.menu.overlay != nil })
        #expect(s.result == nil)
    }

    @Test func introCanBeSkipped() async throws {
        let s = try await Session("intro")
        defer { s.close() }
        #expect(await s.wait { s.menu.playingIntro && s.menu.video?.state == .playing })
        let intro = s.menu.video
        s.menu.dismiss()
        try #require(s.menu.reopen())
        #expect(!s.menu.loading && s.menu.playingIntro && s.menu.video === intro)
        s.menu.skipIntro()
        #expect(await s.wait(4) { s.menu.overlay != nil })
    }

    @Test(arguments: ["java", "mixed"]) func javaMenuRunsWithBundledRuntime(_ name: String) async throws {
        let s = try await Session(name, load: false, stallLimit: 40)
        defer { s.close() }
        #expect(await s.wait(45) { s.menu.interactive && pixel(s.menu.overlay, 200, 150) == [0, 0, 255, 255] })
        #expect(s.menu.overlay?.width == 1920)
        s.menu.key(.enter)
        #expect(await s.wait { pixel(s.menu.overlay, 200, 150) == [0, 255, 0, 255] })
        #expect(pixel(s.menu.overlay, 20, 20)?.last == 0)
        #expect(await s.wait(2) { s.menu.changedAudio == 4 && s.menu.changedSubtitle == 8 })
        #expect(s.result == nil)
    }

    @Test func javaButtonsArrivingAfterStillAcceptInput() async throws {
        let s = try await Session("still-java", load: false)
        defer { s.close() }
        try #require(await s.wait(10) { s.menu.playingIntro })
        s.menu.skipIntro()
        try #require(await s.wait(8) { s.menu.interactive && pixel(s.menu.overlay, 200, 150) == [0, 0, 255, 255] })
        s.menu.key(.enter)
        #expect(await s.wait(3) { pixel(s.menu.overlay, 200, 150) == [0, 255, 0, 255] })
    }

    @Test func javaMenuKeepsAnimatingAndLoopingBackground() async throws {
        let s = try await Session("loop-java", load: false)
        defer { s.close() }
        try #require(await s.wait(20) { s.menu.interactive && s.menu.overlay != nil && s.menu.video?.state == .playing })
        var frames = 0
        var image = s.menu.overlay
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end {
            if s.menu.overlay !== image { image = s.menu.overlay; frames += 1 }
            try await Task.sleep(for: .milliseconds(4))
        }
        #expect(frames >= 20)
        // 跳回开头的循环要能一直继续，新一轮出画面前保留旧画面。
        for _ in 0..<3 {
            let video = s.menu.video
            // 旧画面只保留几十毫秒，要查得比通用等待更密。
            let limit = ContinuousClock.now + .seconds(8)
            while s.menu.video === video, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(2)) }
            try #require(s.menu.video !== video)
            #expect(s.menu.outgoing === video)
            #expect(await s.wait(3) { s.menu.outgoing == nil && s.menu.video?.state == .playing })
        }
    }

    @Test func slowMenuVideoKeepsPreviousPictureUntilFirstFrame() async throws {
        let primary = try NativePlayerEngine()
        primary.isMuted = true
        let menu = DiscMenuPlayer(primary: primary) { _ in Issue.record("慢网切换不应退出菜单") }
        let first = MenuStream(serial: 1) {}
        let next = MenuStream(serial: 2) {}
        defer { next.close(); menu.stop(); primary.stop() }
        let bytes = try Data(contentsOf: discs.appendingPathComponent("menu/BDMV/STREAM/00002.m2ts"))
        first.supply(bytes)
        first.close()
        menu.handle(.playlist(first, duration: 25, start: 0, title: -1))
        let previous = try #require(menu.video)
        for _ in 0..<200 where !previous.backend.hasFirstFrameReadyForDisplay {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(previous.backend.hasFirstFrameReadyForDisplay)

        // 只送一个蓝光数据块，让下一段在原来的 8 秒切换期限后才出画面。
        next.supply(bytes.prefix(6144))
        menu.handle(.playlist(next, duration: 25, start: 0, title: -1))
        let current = try #require(menu.video)
        try await Task.sleep(for: .milliseconds(8300))
        try #require(!current.backend.hasFirstFrameReadyForDisplay)
        #expect(menu.outgoing === previous && previous.backend.hasFirstFrameReadyForDisplay)
        #expect(previous.isMuted)

        next.supply(bytes.dropFirst(6144))
        next.close()
        for _ in 0..<200 where menu.outgoing != nil || !current.backend.hasFirstFrameReadyForDisplay {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(menu.video === current && current.backend.hasFirstFrameReadyForDisplay)
        #expect(menu.outgoing == nil)
    }

    @Test func returningToSameFeatureAfterSettingsKeepsPosition() async throws {
        let s = try await Session("menu", startAt: 35)
        defer { s.close() }
        #expect(await s.wait { s.menu.interactive && s.menu.overlay != nil })
        #expect((34...37).contains(s.primary.currentTime))
        s.menu.handle(.selection(audio: nil, subtitle: 0))
        s.menu.pointer(x: 100.0 / 640, y: 80.0 / 360, click: true)
        #expect(await s.wait { s.result != nil && s.primary.state == .playing })
        #expect((34...37).contains(s.primary.currentTime))
    }

    @Test func initialMenuKeepsFeaturePausedUntilPlayAndResumesPosition() async throws {
        let player = try NativePlayerEngine()
        player.isMuted = true
        let url = discs.appendingPathComponent("menu.iso")
        var closed = false
        try await player.load(url: url, startAt: 35, autoplay: false)
        defer { player.stop() }
        for _ in 0..<200 where !player.state.isActive { try await Task.sleep(for: .milliseconds(50)) }
        try #require(player.isBluRay && player.state == .paused)
        let menu = DiscMenuPlayer(primary: player, atStartup: true) { _ in closed = true }
        defer { menu.stop() }
        menu.open(url: url, headers: [:], contents: discBuild.appendingPathComponent("Contents"))
        for _ in 0..<200 where !menu.interactive || menu.overlay == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(menu.interactive && player.state == .paused)
        menu.pointer(x: 100.0 / 640, y: 80.0 / 360, click: true)
        for _ in 0..<200 where !closed || player.currentTime < 35.2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(closed && player.state == .playing)
        #expect((35...38).contains(player.currentTime))
    }

    @Test func unavailableInitialMenuStartsFeature() async throws {
        let player = try NativePlayerEngine()
        defer { player.stop() }
        player.isMuted = true
        try await player.load(url: discs.appendingPathComponent("menu.iso"), autoplay: false)
        for _ in 0..<200 where !player.state.isActive { try await Task.sleep(for: .milliseconds(50)) }
        try #require(player.state == .paused)
        let menu = DiscMenuPlayer(primary: player, atStartup: true) { _ in }
        menu.handle(.failure("无可用菜单"))
        for _ in 0..<100 where player.currentTime < 0.2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.state == .playing && player.currentTime >= 0.2)
    }

    @Test func cachedDiscClicksLandAtRequestedTimeAndRespectPause() async throws {
        let player = try NativePlayerEngine()
        defer { player.stop() }
        player.isMuted = true
        try await player.load(url: discs.appendingPathComponent("menu.iso"))
        func hasCachedTargets() -> Bool {
            player.currentTime > 0.2 && player.bufferedRanges.contains { $0.lowerBound <= 3.37 && $0.upperBound > 7.72 }
        }
        for _ in 0..<200 where !hasCachedTargets() {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(hasCachedTargets())
        await player.scrub(to: 7.72, dragged: false)
        #expect(abs(player.currentTime - 7.72) < 0.1)
        #expect(player.state == .playing)
        player.pause()
        try #require(player.bufferedRanges.contains { $0.lowerBound <= 3.37 && $0.upperBound > 3.37 })
        await player.scrub(to: 3.37, dragged: false)
        #expect(abs(player.currentTime - 3.37) < 0.1)
        #expect(player.state == .paused)
    }

    @Test func titleAndChapterSelectionWork() async throws {
        let player = try NativePlayerEngine()
        defer { player.stop() }
        player.isMuted = true
        try await player.load(url: discs.appendingPathComponent("menu.iso"))
        await player.seek(to: 35, exact: true)
        #expect(abs(player.resumePosition - 35) < 0.5)
        #expect(player.discChapters.count == 1)
        #expect(await player.selectDiscTitle(2))
        #expect(abs(player.duration - 25) < 0.5)
        #expect(player.resumePosition < 1)
        #expect(!player.isPlayingFeature)
        #expect(await player.selectDiscTitle(0))
        #expect(player.isPlayingFeature)
        #expect(await !player.selectDiscTitle(99))
    }

    /// 媒体服务器报的是正片片长，不能盖过其他标题自己的片长。
    @Test func serverDurationDoesNotOverrideDiscTitles() async throws {
        let player = try NativePlayerEngine()
        defer { player.stop() }
        player.isMuted = true
        try await player.load(url: discs.appendingPathComponent("menu.iso"), durationHint: 90)
        #expect(await player.selectDiscTitle(1))
        #expect(abs(player.duration - 80) < 0.5)
        #expect(player.isPlayingFeature)
    }
}
