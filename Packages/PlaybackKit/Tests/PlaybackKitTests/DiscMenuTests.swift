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
