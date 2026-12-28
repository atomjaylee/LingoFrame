import Foundation
import MediaServerKit
import Testing

private func videoSource(_ attributes: String, container: String = "mkv") throws -> MediaSourceInfo {
    let data = Data("""
        {"id":"version","container":"\(container)","mediaStreams":[{"type":"Video",\(attributes)}]}
        """.utf8)
    return try JSONDecoder().decode(MediaSourceInfo.self, from: data)
}

@Test func playingTitleUsesOnlyTheSelectedEmbyFileName() throws {
    var episode = EmbyItem(id: "e", name: "单集标题", type: "Episode")
    episode.seriesName = "剧名"
    episode.indexNumber = 4
    var other = try videoSource(#""codec":"h264""#)
    other.path = "/Movies/其他版本.mkv"
    var selected = other
    selected.id = "selected"
    selected.path = #"D:\剧集\繁星旅店.S02E04.4K WEB-DL.mkv"#
    episode.mediaSources = [other, selected]
    var source = selected
    source.name = "4K HEVC"
    source.path = nil
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == "繁星旅店.S02E04.4K WEB-DL.mkv")
    source.path = "/Volumes/Media/繁星旅店.S02E04.#1.mkv"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == "繁星旅店.S02E04.#1.mkv")
    source.path = "https://media.example/Shows/Test%20Show.S02E04.mkv?part=1#preview"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == "Test Show.S02E04.mkv")
    source.path = "/media/Show.S02E04.mkv?version=2"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == "Show.S02E04.mkv")
    source.id = "unknown"
    source.path = nil
    source.name = "4K HEVC · DD+ 5.1"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == nil)
    source.name = "Episode 04.mkv"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == "Episode 04.mkv")
    source.name = nil
    source.path = "https://media.example/play/123?part=1"
    #expect(PlayerVideoInfo.fileName(for: episode, source: source) == nil)
}

@Test func playerReadSpeedDistinguishesNoSampleFromAnIdleSource() {
    #expect(PlayerVideoInfo.readSpeed(nil) == nil)
    #expect(PlayerVideoInfo.readSpeed(0) == "0 MB/s")
    #expect(PlayerVideoInfo.readSpeed(128_000) == "128 KB/s")
    #expect(PlayerVideoInfo.readSpeed(10_600_000) == "10.6 MB/s")
}

@Test func playerSpecsUseTheSourceFrameRateAndNeverInventMissingFields() throws {
    let source = try videoSource(#""width":3840,"height":1608,"codec":"hevc","averageFrameRate":23.976024"#)
    let server = PlayerVideoInfo(kind: .movie, source: source)
    #expect(server.videoLine == "4K · HEVC · 24 帧")
    #expect(PlayerVideoInfo(kind: .movie, source: source, nativeFrameRate: 24).videoLine == "4K · HEVC · 24 帧")
    #expect(PlayerVideoInfo(kind: .movie, source: source, nativeFrameRate: 24.01).frameRate == "25 帧")
    #expect(PlayerVideoInfo(kind: .movie, source: source, nativeFrameRate: 59.94).frameRate == "60 帧")
    #expect(PlayerVideoInfo(kind: .movie, source: source, nativeFrameRate: .nan).videoLine == server.videoLine)
    #expect(PlayerVideoInfo(kind: nil, source: nil, nativeFrameRate: 0).videoLine.isEmpty)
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
    #expect(hdr.range?.logo?.asset == "HDR10")
    #expect(hdr.range?.logo?.size == CGSize(width: 45, height: 16))
    #expect(info.range?.logo?.size == hdr.range?.logo?.size)
    #expect(MediaSummary.DynamicRange.hlg.logo == nil)
    #expect(MediaSummary.DynamicRange.sdr.logo == nil)
}

@Test func discAndFileLabelsUseConfirmedInformationOnly() throws {
    let disc = try videoSource(#""codec":"hevc""#, container: "iso")
    #expect(PlayerVideoInfo(kind: .movie, source: disc, disc: true).kind == "原盘")
    #expect(PlayerVideoInfo(kind: .movie, source: disc, disc: true, bluRay: true).kind == "蓝光原盘")
    let file = PlayerVideoInfo(kind: nil, source: nil, fileExtension: "mp4", size: CGSize(width: 1920, height: 1080))
    #expect(file.kind == "MP4")
    #expect(file.resolution == "1080p")
    #expect(file.range == nil)
    #expect(file.videoLine == "1080p")
    #expect(PlayerVideoInfo(kind: nil, source: nil, fileExtension: "mp4").videoLine == "MP4")
    let unloaded = PlayerVideoInfo(kind: nil, source: nil)
    #expect(unloaded.kind == nil && unloaded.resolution == nil && unloaded.codec == nil)
}

@Test func playerLabelsFollowSelectedTrackAndDoNotAssumeAtmosFromChannels() throws {
    let data = Data("""
        {"id":"version","defaultAudioStreamIndex":1,"mediaStreams":[
         {"type":"Video","codec":"hevc","width":3840,"height":1600,"dvProfile":5},
         {"type":"Audio","index":1,"codec":"truehd","channels":8,"profile":"Dolby TrueHD + Dolby Atmos"},
         {"type":"Audio","index":2,"codec":"eac3","channels":6},
         {"type":"Audio","index":3,"codec":"dts","displayTitle":"DTS:X"},
         {"type":"Audio","index":4,"codec":"aac","channels":2},
         {"type":"Audio","index":5,"codec":"ac3","channels":6},
         {"type":"Audio","index":6,"codec":"truehd","channels":8},
         {"type":"Audio","index":7,"codec":"eac3","channels":2},
         {"type":"Audio","index":8,"codec":"dca","channels":6}]}
        """.utf8)
    let source = try JSONDecoder().decode(MediaSourceInfo.self, from: data)
    func info(_ id: Int) -> PlayerVideoInfo {
        PlayerVideoInfo(kind: .movie, source: source, audioID: id)
    }
    #expect(info(1).audio == .init(format: .atmos))
    #expect(info(1).range == .dolbyVision(profile: "5"))
    #expect(info(1).description.contains("杜比全景声"))
    #expect(info(1).videoLine == "4K · HEVC")
    #expect(info(4).videoLine == info(1).videoLine)
    #expect(info(2).audio == .init(format: .digitalPlus, channels: "5.1"))
    #expect(info(2).description.contains("Dolby Digital+ 5.1"))
    #expect(info(3).audio?.title == "DTS:X")
    #expect(info(4).audio == nil)
    #expect(info(5).audio?.title == "Dolby Digital 5.1")
    #expect(info(6).audio?.title == "Dolby TrueHD 7.1")
    #expect(info(7).audio?.title == "Dolby Digital+")
    #expect(info(8).audio?.title == "DTS 5.1")
    #expect(info(99).audio == nil)
    #expect(PlayerVideoInfo(kind: .movie, source: source, disc: true, audioID: 1).audio == nil)
    #expect(PlayerVideoInfo(kind: .movie, source: source, audioID: 2, nativeAudio: .init(format: .atmos)).audio?.format == .atmos)
}

@Test func playerUsesLocalVideoAndAudioMetadataWhenServerHasNoLabels() throws {
    let file = PlayerVideoInfo(kind: nil, source: nil, size: CGSize(width: 3840, height: 1608),
                               nativeRange: .dolbyVision(profile: nil), nativeAudio: .init(format: .atmos))
    #expect(file.resolution == "4K")
    #expect(file.range?.logo?.asset == "DolbyVision")
    #expect(file.audio?.format == .atmos)
    let hd = PlayerVideoInfo(kind: nil, source: nil, size: CGSize(width: 1920, height: 1080), nativeCodec: "avc")
    #expect(hd.videoLine == "1080p · H.264")
    let hdr = try videoSource(#""videoRange":"HDR10""#)
    #expect(PlayerVideoInfo(kind: .movie, source: hdr, nativeRange: .hdr10Plus).range == .hdr10Plus)
    let dv = try videoSource(#""videoRangeType":"DOVIWithHDR10","dvProfile":8"#)
    #expect(PlayerVideoInfo(kind: .movie, source: dv, nativeRange: .hdr10).range == .dolbyVision(profile: "8.1"))
}
