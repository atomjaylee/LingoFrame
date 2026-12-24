import AetherEngine
import Foundation
import Testing
@testable import PlaybackNative

private func subtitle(_ id: Int, _ language: String, _ name: String = "", external: Bool = false,
                      defaultTrack: Bool = false, forced: Bool = false) -> TrackInfo {
    TrackInfo(id: id, name: name, codec: "subrip", language: language, isDefault: defaultTrack,
              isForced: forced, isExternal: external)
}

@Test func prefersChineseAcrossInternalAndExternalSubtitles() {
    let english = subtitle(1, "eng", defaultTrack: true)
    let traditional = subtitle(2, "zh-Hant")
    let simplified = subtitle(3, "chi", "简体中文", external: true)
    #expect(SubtitleChoice.pick([english, traditional, simplified]) == 3)
    #expect(SubtitleChoice.pick([english, traditional]) == 2)
    #expect(SubtitleChoice.pick([english, subtitle(4, "zho")]) == 4)
    #expect(SubtitleChoice.pick([subtitle(0, "fr"), english]) == 1)
    #expect(SubtitleChoice.pick([subtitle(0, "zh-CN", forced: true), simplified]) == 3)
    #expect(SubtitleChoice.pick([english, subtitle(5, "deu", "Nacht")]) == 1)
    #expect(SubtitleChoice.pick([]) == nil)
}

@Test func subtitleSelectionSurvivesRenumberingAndRemembersOff() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let a = AudioMemory(account: "a", item: "1", series: "s")
    let b = AudioMemory(account: "a", item: "2", series: "s")
    let other = AudioMemory(account: "b", item: "1", series: "s")
    let tracks = [subtitle(1,"eng"), subtitle(2,"zh-CN"), subtitle(3,"eng", external: true)]
    a.saveSubtitle(3, tracks: tracks, title: nil, defaults: defaults)
    let changed = [tracks[0], tracks[1], subtitle(8,"en", external: true)]
    #expect(b.subtitleID(in: changed, title: nil, defaults: defaults) == 8)
    b.saveSubtitle(nil, tracks: changed, title: nil, defaults: defaults)
    #expect(b.subtitleID(in: changed, title: nil, defaults: defaults) == nil)
    #expect(a.subtitleID(in: changed, title: nil, defaults: defaults) == 8)
    #expect(other.subtitleID(in: changed, title: nil, defaults: defaults) == 2)
    a.saveSubtitle(nil, tracks: tracks, title: 1, defaults: defaults)
    #expect(a.subtitleID(in: tracks, title: 1, defaults: defaults) == nil)
    #expect(a.subtitleID(in: tracks, title: 0, defaults: defaults) == 2)
}
