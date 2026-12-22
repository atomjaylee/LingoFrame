import AetherEngine
import Foundation
import Testing
@testable import PlaybackNative

@Test @MainActor func readableTrackNamesKeepIDsAndOriginalTitles() {
    let tracks = [
        TrackInfo(id: 2, name: "ENG (truehd)", codec: "truehd", language: "eng", channels: 8, isDefault: true),
        TrackInfo(id: 3, name: "ENG (ac3)", codec: "ac3", language: "eng", channels: 6, isDefault: false),
        TrackInfo(id: 4, name: "粤语重配", codec: "ac3", language: "zho", isDefault: false),
        TrackInfo(id: 5, name: "ENG (ac3)", codec: "ac3", language: "eng", channels: 6,
                  isDefault: false, isCommentary: true)
    ]
    let names = TrackNames.options(tracks, kind: .audio)
    #expect(names.map(\.id) == [2, 3, 4, 5])
    #expect(names.map(\.language) == tracks.map(\.language))
    #expect(names.map(\.title) == ["英语 · TrueHD 7.1", "英语 · AC-3 5.1", "粤语重配", "英语 · 评论音轨 · AC-3 5.1"])
}

@Test @MainActor func menuLabelsRequireCompleteChineseGroupAndMatchByStream() {
    let streams = ["eng","zho","zho","zho","zho"].enumerated().map {
        DiscStreamInfo(kind: .subtitle, pid: 4768 + $0.offset, codingType: 0x90,
                       codec: "hdmv_pgs_subtitle", language: $0.element)
    }
    let tracks = streams.enumerated().map {
        TrackInfo(id: 12 + $0.offset, name: "\($0.element.language!.uppercased()) (pgssub)", codec: "pgssub",
                  language: $0.element.language, isDefault: false)
    }
    let rows = ["SUBTITLES","OENGLISH","• 简体特效","口繁體特效","口简英特效","口繁英特效"]
    let labels = DiscMenuLabels.match(rows, streams: streams)
    #expect(DiscMenuLabels.match(Array(rows.dropLast()), streams: streams).isEmpty)
    #expect(DiscMenuLabels.match(Array(rows.dropFirst()), streams: streams).isEmpty)
    #expect(DiscMenuLabels.match(["SUBTITLES", "简体特效", "ENGLISH", "繁体特效", "简英特效", "繁英特效"], streams: streams).isEmpty)
    let options = TrackNames.options(tracks, kind: .subtitle, streams: streams, labels: labels)
    #expect(options.map(\.title) == ["英语 · PGS","简体特效","繁体特效","简英特效","繁英特效"])
    let plain = TrackNames.options(tracks, kind: .subtitle)
    #expect(Set(plain.map(\.title)).count == 5)
    #expect(plain[1].title.hasPrefix("中文"))
}

@Test @MainActor func audioMenuLabelsDistinguishCompanionsAndDescriptions() {
    let specs = [("eng","truehd"), ("eng","ac3"), ("zho","truehd"), ("zho","dts"), ("eng","ac3")]
    let streams = specs.enumerated().map {
        DiscStreamInfo(kind: .audio, pid: 4352 + $0.offset, codingType: 0, codec: $0.element.1, language: $0.element.0)
    }
    let rows = ["ENGLISH DOLBY ATMOS", "ENGLISH AUDIO DESCRIPTION", "普通话 5.1 TRUEHD",
                "普通话 5.1 DTS-HD MA", "COMMENTARY BY", "SUBTITLES"]
    let labels = DiscMenuLabels.match(rows, streams: streams)
    let tracks = [specs[0], specs[1], specs[1], specs[2], ("zho","ac3"), ("zho","dca"), specs[4]].enumerated().map {
        TrackInfo(id: 2 + $0.offset, name: "", codec: $0.element.1, language: $0.element.0,
                  channels: 6, isDefault: false, profile: $0.offset == 0 ? "Dolby TrueHD + Dolby Atmos" : nil)
    }
    let names = TrackNames.options(tracks, kind: .audio, streams: streams, labels: labels).map(\.title)
    #expect(names == ["英语 · Dolby Atmos 5.1", "英语 · 兼容音轨 · AC-3 5.1", "英语 · 口述影像 · AC-3 5.1",
                      "普通话 · TrueHD 5.1", "普通话 · 兼容音轨 · AC-3 5.1", "普通话 · DTS 5.1", "英语 · 评论音轨 · AC-3 5.1"])
    #expect(DiscMenuLabels.match(Array(rows.dropFirst()), streams: streams)[4353] == nil)
}

@Test func audioHelpTextDoesNotShiftMenuRows() {
    func row(_ x: CGFloat, _ y: CGFloat, _ text: String) -> (CGRect, String) {
        (CGRect(x: x, y: y, width: 0.2, height: 0.02), text)
    }
    let rows = DiscMenuLabels.menuRows([
        row(0.2, 0.9, "FOR DOLBY ATMOS PLAYBACK"), row(0.1, 0.8, "AUDIO"),
        row(0.1, 0.7, "ENGLISH DOLBY ATMOS"), row(0.5, 0.7, "COMMENTARY BY"),
        row(0.11, 0.6, "ENGLISH AUDIO DESCRIPTION"), row(0.1, 0.5, "SUBTITLES"),
        row(0.5, 0.4, "繁体特效"), row(0.1, 0.4, "简体特效")
    ])
    #expect(rows == ["ENGLISH DOLBY ATMOS", "ENGLISH AUDIO DESCRIPTION", "COMMENTARY BY",
                     "SUBTITLES", "简体特效", "繁体特效"])
}
