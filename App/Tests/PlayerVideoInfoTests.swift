import Foundation
import MediaServerKit
import Testing

private func videoSource(_ attributes: String, container: String = "mkv") throws -> MediaSourceInfo {
    let data = Data("""
        {"id":"version","container":"\(container)","mediaStreams":[{"type":"Video",\(attributes)}]}
        """.utf8)
    return try JSONDecoder().decode(MediaSourceInfo.self, from: data)
}

@Test func playerUsesThePlayingVersionForTheVideoLabel() throws {
    let source = try videoSource(#""codec":"hevc","width":3840,"height":1600,"extendedVideoType":"DolbyVision","extendedVideoSubType":"DoviProfile81""#)
    let info = PlayerVideoInfo(kind: .movie, source: source)
    #expect(info.kind == "电影")
    #expect(info.resolution == "4K")
    #expect(info.codec == "HEVC")
    #expect(info.range == .dolbyVision(profile: "8.1"))
    #expect(info.range?.logo?.asset == "DolbyVision")
}

@Test func playerShowsOneRecognizedRangeAndDoesNotGuessSDR() throws {
    let source = try videoSource(#""codec":"h264","width":1920,"height":804,"videoRangeType":"HDR10Plus""#)
    let info = PlayerVideoInfo(kind: .episode, source: source)
    #expect(info.kind == "剧集")
    #expect(info.resolution == "1080p")
    #expect(info.codec == "H.264")
    #expect(info.range == .hdr10Plus)
    #expect(info.range?.logo?.asset == "HDR10Plus")
    let ordinary = PlayerVideoInfo(kind: .movie, source: try videoSource(#""codec":"av1""#))
    #expect(ordinary.range == nil)
    #expect(ordinary.range?.logo == nil)
    #expect(ordinary.resolution == nil)
    let hdr = PlayerVideoInfo(kind: .movie, source: try videoSource(#""videoRange":"HDR10""#))
    #expect(hdr.range == .hdr10)
    #expect(hdr.range?.logo == nil)
}

@Test func discAndFileLabelsUseConfirmedInformationOnly() throws {
    let disc = try videoSource(#""codec":"hevc""#, container: "iso")
    #expect(PlayerVideoInfo(kind: .movie, source: disc, disc: true).kind == "原盘")
    #expect(PlayerVideoInfo(kind: .movie, source: disc, disc: true, bluRay: true).kind == "蓝光原盘")
    let file = PlayerVideoInfo(kind: nil, source: nil, fileExtension: "mp4", size: CGSize(width: 1920, height: 1080))
    #expect(file.kind == "MP4")
    #expect(file.resolution == "1920 × 1080")
    #expect(file.range == nil)
    let unloaded = PlayerVideoInfo(kind: nil, source: nil)
    #expect(unloaded.kind == nil && unloaded.resolution == nil && unloaded.codec == nil)
}
