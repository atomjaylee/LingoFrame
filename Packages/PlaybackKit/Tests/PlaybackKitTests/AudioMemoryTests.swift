import AetherEngine
import Foundation
import Testing
@testable import PlaybackNative

@Test func remembersManualTrackByAccountItemTitleAndSeries() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let a = AudioMemory(account: "a", item: "1", series: "s")
    let b = AudioMemory(account: "a", item: "2", series: "s")
    let other = AudioMemory(account: "b", item: "1", series: "s")
    let tracks = [AudioMemory.Track(id: 2, language: "eng", codec: "ac3"),
                  .init(id: 3, language: "zho", codec: "dca"), .init(id: 4, language: "zho", codec: "dca")]
    let changed = [AudioMemory.Track(id: 7, language: "zh", codec: "dts"),
                   .init(id: 9, language: "zh", codec: "dts")]
    a.save(id: 4, tracks: tracks, title: nil, defaults: defaults)
    #expect(b.choices(title: nil, defaults: defaults).first?.match(in: changed) == 9)
    b.save(id: 2, tracks: tracks, title: nil, defaults: defaults)
    a.save(id: 99, tracks: tracks, title: nil, defaults: defaults)
    let saved = a.choices(title: nil, defaults: defaults)
    #expect(saved.compactMap { $0.match(in: tracks) } == [4, 2])
    #expect(saved.compactMap { $0.match(in: [tracks[0]]) } == [2])
    #expect(other.choices(title: nil, defaults: defaults).isEmpty)
    a.save(id: 3, tracks: tracks, title: 1, defaults: defaults)
    #expect(a.choices(title: 0, defaults: defaults).isEmpty)
    #expect(a.choices(title: 1, defaults: defaults).first?.match(in: changed) == 7)
}

@Test func discPickDoesNotChangeWhenChannelsAppear() {
    let extra = TrackInfo(id: 1, name: "", codec: "ac3", language: "eng", channels: 2,
                          isDefault: true, isCommentary: true, sampleRate: 48000)
    let late = TrackInfo(id: 2, name: "", codec: "dca", language: "eng", isDefault: false)
    let resolved = TrackInfo(id: 2, name: "", codec: "dca", language: "eng", channels: 6,
                             isDefault: false, sampleRate: 48000)
    let other = TrackInfo(id: 3, name: "", codec: "ac3", language: "zho", channels: 6,
                          isDefault: false, sampleRate: 48000)
    let target = DiscAudioTarget()
    #expect(target.pick([extra, late, other])?.id == 2)
    #expect(target.pick([extra, resolved, other])?.id == 2)
    #expect(!DiscAudioTarget.complete(late))
    #expect(DiscAudioTarget.complete(other))
    let saved = DiscAudioTarget(choices: [.init(language: AudioMemory.Track(other).language, codec: "ac3", ordinal: 0)])
    #expect(saved.pick([late, other])?.id == 3)
    #expect(DiscAudioTarget.requiresNative(profile: 5, compatibility: 0))
    #expect(DiscAudioTarget.requiresNative(profile: 10, compatibility: 0))
    #expect(!DiscAudioTarget.requiresNative(profile: 7, compatibility: 6))
}

@Test func boundedProbeStopsForChosenAudioAndOnlyExtendsForNativeOnlyVideo() {
    let budgets = RemoteDiscSource.probeBudgets
    #expect(budgets.compactMap { $0.map { $0 >> 20 } } == [2, 4, 8, 16])
    #expect(budgets.map { RemoteDiscSource.needsMoreAudio(budget: $0, ready: false, nativeOnly: false) }
            == [true, true, true, false, false])
    #expect(budgets.map { RemoteDiscSource.needsMoreAudio(budget: $0, ready: false, nativeOnly: true) }
            == [true, true, true, true, false])
    #expect(!RemoteDiscSource.needsMoreAudio(budget: 2 << 20, ready: true, nativeOnly: true))
}

@Test func probeHistorySeparatesSourcesTitlesAndTracksAndIgnoresFailedProbes() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let a = AudioMemory(account: "a", item: "1", series: nil, sourceID: "first")
    let b = AudioMemory(account: "a", item: "1", series: nil, sourceID: "second")
    let tracks = [AudioMemory.Track(id: 1, language: "eng", codec: "ac3"),
                  .init(id: 2, language: "eng", codec: "ac3")]
    a.save(id: 2, tracks: tracks, title: 0, defaults: defaults)
    let target = a.discTarget(title: 0, defaults: defaults)
    let all = RemoteDiscSource.probeBudgets
    #expect(target.budgets(size: 100, defaults: defaults) == all)
    target.recordProbe(8 << 20, size: 100, ready: true, defaults: defaults)
    #expect(target.budgets(size: 100, defaults: defaults) == [8 << 20, 16 << 20, nil])
    #expect(target.budgets(size: 101, defaults: defaults) == all)
    #expect(b.discTarget(title: 0, defaults: defaults).budgets(size: 100, defaults: defaults) == all)
    #expect(a.discTarget(title: 1, defaults: defaults).budgets(size: 100, defaults: defaults) == all)
    a.save(id: 1, tracks: tracks, title: 0, defaults: defaults)
    let other = a.discTarget(title: 0, defaults: defaults)
    #expect(other.budgets(size: 100, defaults: defaults) == all)
    other.recordProbe(16 << 20, size: 100, ready: false, defaults: defaults)
    #expect(other.budgets(size: 100, defaults: defaults) == all)
    target.recordProbe(16 << 20, size: 100, ready: true, defaults: defaults)
    #expect(target.budgets(size: 100, defaults: defaults) == [16 << 20, nil])
}
