import Foundation
import Testing
@testable import PlaybackNative

@Test @MainActor func menuPlayerCanInheritMutedVolume() throws {
    let player = try NativePlayerEngine()
    defer { player.stop() }
    player.isMuted = true
    player.volume = 0.42
    #expect(player.volume == 0.42)
    player.volume = 2
    #expect(player.volume == 1)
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
