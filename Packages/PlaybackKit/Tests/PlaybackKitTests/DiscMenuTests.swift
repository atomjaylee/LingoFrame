import AetherEngine
import Foundation
import Testing
@testable import PlaybackNative

@Test func hdDiscVideosUseMulticoreDecodeOnlyOnAffectedGraphics() {
    let gpu = "AMD Radeon RX 560"
    #expect(!NativePlayerEngine.prefersDiscHardwareDecode(hdVideo: true, gpu: gpu, processors: 12))
    #expect(NativePlayerEngine.prefersDiscHardwareDecode(hdVideo: false, gpu: gpu, processors: 12))
    #expect(NativePlayerEngine.prefersDiscHardwareDecode(hdVideo: true, gpu: gpu, processors: 4))
    #expect(NativePlayerEngine.prefersDiscHardwareDecode(hdVideo: true, gpu: "Apple M2", processors: 12))
    #expect(NativePlayerEngine.prefersDiscHardwareDecode(hdVideo: true, gpu: nil, processors: 12))
}

@Test @MainActor func menuPlayerCanInheritMutedVolume() throws {
    let player = try NativePlayerEngine()
    defer { player.stop() }
    player.isMuted = true
    player.volume = 0.42
    #expect(player.volume == 0.42)
    player.volume = 2
    #expect(player.volume == 1)
}

@Test @MainActor func discMenuTimesOutOnlyWhenNavigationStopsResponding() async throws {
    let primary = try NativePlayerEngine()
    defer { primary.stop() }
    var returns = 0
    let menu = DiscMenuPlayer(primary: primary) { _ in returns += 1 }
    menu.stallLimit = 1
    menu.handle(.image(width: 1, height: 1, background: false, bytes: Data([0, 0, 0, 255])))
    menu.handle(.menu(false))
    menu.handle(.menu(true))
    try await Task.sleep(for: .milliseconds(1200))
    #expect(returns == 0)
    menu.handle(.menu(false))
    try await Task.sleep(for: .milliseconds(1300))
    #expect(returns == 1)
}

@Test @MainActor func clearedMenuWithoutVideoCannotWaitForever() async throws {
    let primary = try NativePlayerEngine()
    defer { primary.stop() }
    var returned = false
    let menu = DiscMenuPlayer(primary: primary) { _ in returned = true }
    menu.stallLimit = 1
    menu.handle(.menu(true))
    menu.handle(.image(width: 1, height: 1, background: false, bytes: Data([0, 0, 0, 255])))
    menu.handle(.image(background: false, frame: nil))
    #expect(menu.loading)
    try await Task.sleep(for: .milliseconds(1300))
    #expect(returned)
}

@Test @MainActor func transparentStartupLayerDoesNotHideSkipIntro() throws {
    let primary = try NativePlayerEngine()
    let menu = DiscMenuPlayer(primary: primary) { _ in }
    let stream = MenuStream(serial: 1) {}
    defer { stream.close(); menu.stop(); primary.stop() }
    menu.handle(.menu(true))
    menu.handle(.image(width: 1, height: 1, background: false, bytes: Data([255, 255, 255, 0])))
    menu.handle(.playlist(stream, duration: 33.5, start: 0, title: -1))
    #expect(menu.playingIntro)
    menu.handle(.image(width: 1, height: 1, background: false, bytes: Data(count: 4)))
    #expect(menu.playingIntro)
    #expect(menu.overlay == nil)
    menu.handle(.image(width: 1, height: 1, background: false, bytes: Data([0, 0, 0, 255])))
    #expect(!menu.playingIntro)
}

@Test func menuStreamHonorsPartialReadsAndStopsAtPlaylistBoundary() {
    let stream = MenuStream(serial: 1) { Issue.record("不应跨过播放列表继续预读") }
    stream.supply(Data([1, 2, 3, 4]))
    var bytes = [UInt8](repeating: 0, count: 2)
    #expect(stream.read(&bytes, size: 2) == 2)
    #expect(bytes == [1, 2])
    stream.close()
    #expect(stream.read(&bytes, size: 2) == 2)
    #expect(bytes == [3, 4])
    #expect(stream.read(&bytes, size: 2) == 0)
}

@Test func suspendedMenuStreamCanResumeAfterReadTimeout() async throws {
    let stream = MenuStream(serial: 1, readTimeout: 0.1) {}
    stream.setSuspended(true)
    let read = Task.detached {
        var byte: UInt8 = 0
        return stream.read(&byte, size: 1) == 1 && byte == 42
    }
    defer { stream.close() }
    try await Task.sleep(for: .milliseconds(250))
    stream.setSuspended(false)
    stream.supply(Data([42]))
    #expect(await read.value)
}

@Test func dvdMenuStillAllowsDecoderToRewindWithoutCrossingFrame() {
    let reader = DVDMenuFrameReader(Data([0, 1, 2, 3, 4]).dropFirst())
    #expect(reader.seek(offset: 0, whence: 65536) == 4)
    #expect(reader.seek(offset: -2, whence: SEEK_END) == 2)
    var bytes = [UInt8](repeating: 0, count: 2)
    #expect(reader.read(&bytes, size: 2) == 2)
    #expect(bytes == [3, 4])
    #expect(reader.read(&bytes, size: 2) == 0)
    #expect(reader.seek(offset: .max, whence: SEEK_CUR) == -1)
    #expect(reader.seek(offset: -5, whence: SEEK_CUR) == -1)
    #expect(reader.seek(offset: 0, whence: SEEK_SET) == 0)
    #expect(reader.read(&bytes, size: 2) == 2)
    #expect(bytes == [1, 2])
}

@Test func menuStreamDoesNotRetainConsumedVideo() {
    func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return info.phys_footprint
    }
    let stream = MenuStream(serial: 1) {}
    var bytes = [UInt8](repeating: 0, count: 32768)
    let before = footprint()
    var peak = before
    for index in 0..<16000 {
        stream.supply(Data(repeating: 7, count: 61440))
        #expect(stream.read(&bytes, size: 32768) == 32768)
        #expect(stream.read(&bytes, size: 32768) == 28672)
        if index % 100 == 0 { peak = max(peak, footprint()) }
    }
    // 送入约 1 GB。其他测试可能同时占用内存，因此只要求远低于总量。
    #expect(peak - before < 200 << 20)
}

@Test func menuImageAppliesOnlyChangedRegion() throws {
    func packet(_ rect: [UInt32], _ pixels: [UInt32]) -> Data {
        (rect + pixels).withUnsafeBytes { Data($0) }
    }
    let full = try DiscMenuTransport.apply(packet([0, 0, 3, 2], [1, 2, 3, 4, 5, 6]), to: nil, width: 3, height: 2)
    let next = try DiscMenuTransport.apply(packet([1, 1, 2, 1], [8, 9]), to: full, width: 3, height: 2)
    #expect(next.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } == [1, 2, 3, 4, 8, 9])
    #expect(try DiscMenuTransport.apply(Data(), to: next, width: 0, height: 0).isEmpty)
    #expect(throws: (any Error).self) {
        try DiscMenuTransport.apply(packet([2, 0, 2, 1], [1, 2]), to: full, width: 3, height: 2)
    }
}

@Test @MainActor func discTrackNumbersSkipTrueHDCompanionsAndKeepLanguageVariants() {
    func track(_ id: Int, _ codec: String, _ language: String) -> TrackInfo {
        TrackInfo(id: id, name: "", codec: codec, language: language, isDefault: false)
    }
    let audio = [track(2,"truehd","eng"), track(3,"ac3","eng"), track(4,"ac3","deu"),
                 track(5,"ac3","eng"), track(6,"truehd","zho"), track(7,"ac3","zho"), track(8,"dca","zho")]
    let streams = [("truehd","eng"), ("ac3","deu"), ("ac3","eng"), ("truehd","zho"), ("dts","zho")].enumerated().map {
        DiscStreamInfo(kind: .audio, pid: 4352 + $0.offset, codingType: 0, codec: $0.element.0, language: $0.element.1)
    }
    func resolve(_ number: Int) -> Int? {
        DiscMenuPlayer.trackID(number: number, streams: streams, tracks: audio)
    }
    #expect((1...5).map(resolve) == [2, 4, 5, 6, 8])
    #expect(resolve(0) == nil)
    #expect(resolve(6) == nil)
    #expect(DiscMenuPlayer.trackID(number: 2, streams: [], tracks: audio) == 3)
    let subtitles = [4775, 4776].map { DiscStreamInfo(kind: .subtitle, pid: $0, codingType: 0x90,
                                                     codec: "hdmv_pgs_subtitle", language: "zho") }
    let tracks = [track(19,"pgssub","zho"), track(20,"pgssub","zho")]
    #expect(DiscMenuPlayer.trackID(number: 2, streams: subtitles, tracks: tracks) == 20)
    #expect(DiscMenuPlayer.trackID(number: 2, streams: subtitles, tracks: [tracks[0]]) == nil)
    let external = TrackInfo(id: 100000, name: "外挂", codec: "ass", language: "zho",
                             isDefault: false, isExternal: true)
    #expect(DiscMenuPlayer.trackID(number: 2, streams: [], tracks: [tracks[0], external]) == nil)
}

@Test @MainActor func discPlaylistMapsToMatchingFeature() {
    let titles = [(0, 7200.0), (1, 7200), (2, 6900), (3, 600)].map { DiscTitleOption(id: $0.0, duration: $0.1) }
    func feature(_ title: Int?, _ duration: Double) -> Int? {
        DiscMenuPlayer.feature(title: title, duration: duration, in: titles, selected: 0, current: 7200)
    }
    #expect(feature(1, 7200) == 1)       // 时长相同的另一语言版本
    #expect(feature(2, 6900) == 2)       // 其他剪辑版本
    #expect(feature(3, 600) == nil)      // 花絮留在菜单里
    #expect(feature(-1, 7200) == nil)    // 循环拼成的菜单背景
    #expect(feature(nil, 7200) == 0)     // DVD 没有编号，沿用当前标题
    #expect(feature(nil, 0) == nil)
    #expect(DiscMenuPlayer.feature(title: nil, duration: 90, in: [], selected: nil, current: 90) == 0)
}

@Test func discRegionFollowsSystemRegion() {
    #expect(["CN", "HK", "TW", "JP", "US", "GB", "DE", nil].map { DiscRegion.code(for: $0) }
        == ["C", "A", "A", "A", "A", "B", "B", "A"])
    #expect(DiscRegion.b.code == "B")
}

@Test func discFolderReadsAsPaddedSectors() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let playlist = root.appendingPathComponent("BDMV/PLAYLIST")
    try FileManager.default.createDirectory(at: playlist, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 3000).write(to: playlist.appendingPathComponent("00001.mpls"))
    try Data().write(to: playlist.appendingPathComponent("00002.mpls"))
    try Data(repeating: 3, count: 10).write(to: playlist.appendingPathComponent("00003.mpls"))
    #expect(LocalDiscFolder.root(of: root.appendingPathComponent("BDMV"))?.path == root.path)
    #expect(LocalDiscFolder.root(of: playlist) == nil)
    let file = try #require(LocalDiscFolder(root)?.openDiscFile("BDMV/PLAYLIST/00001.mpls"))
    defer { file.close() }
    #expect(file.seek(offset: .max, whence: SEEK_END) == -1)
    #expect(file.seek(offset: 1, whence: SEEK_SET) == 1)
    #expect(file.seek(offset: .max, whence: SEEK_CUR) == -1)
    let disc = try DiscSectors(url: root, headers: [:], shared: nil)
    defer { disc.close() }
    #expect(disc.manifest == "0 3000 BDMV/PLAYLIST/00001.mpls\n2 0 BDMV/PLAYLIST/00002.mpls\n2 10 BDMV/PLAYLIST/00003.mpls\n")
    let first = try disc.read(sector: 0, count: 8)
    #expect(first.count == 4096)
    #expect(first[2999] == 1 && first[3000] == 0)
    #expect(try disc.read(sector: 2, count: 1).prefix(11) == Data(repeating: 3, count: 10) + [0])
    #expect(try disc.read(sector: 3, count: 1).isEmpty)
}
