import Foundation
import LearningCore
import MediaServerKit
import Observation
import PlaybackKit

/// 复习独占一个短生命周期的播放器。绕开正片会话，不写续播、在学位置或音轨偏好。
@MainActor @Observable
final class ReviewClip {
    enum State { case idle, loading, playing, finished, failed }
    private(set) var state: State = .idle
    private(set) var engine: NativePlayerEngine?
    private(set) var message: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    static func busy(_ main: NativePlayerEngine) -> Bool {
        main.state == .playing || main.state == .loading || main.isSeeking
    }

    func play(_ note: StudyNote, client: EmbyClient?, main: NativePlayerEngine) {
        stop()
        guard !Self.busy(main) else { return }
        guard let client else { fail("请先连接收藏时的资源库"); return }
        let range = note.cue.range.learningRange()
        guard range.start.ms >= 0, range.end > range.start else { fail("这句台词没有有效的时间位置"); return }
        let start = max(0, range.start.seconds - 0.25)
        let end = min(range.end.seconds + 0.25, start + 30)
        guard let player = try? NativePlayerEngine(forReviewClip: true) else { fail("无法打开片段播放器"); return }
        player.isMuted = true
        player.volume = main.volume
        engine = player
        state = .loading
        task = Task { [weak self] in
            do {
                let stream = try await client.reviewStream(itemID: note.source.itemID, mediaSourceID: note.mediaSourceID)
                try Task.checkCancellation()
                guard !Self.busy(main) else { self?.stop(); return }
                let source = stream.mediaSource
                if let ticks = source.runTimeTicks, ticks > 0, range.start.seconds >= Ticks.seconds(ticks) {
                    self?.fail("片段超出影片时长")
                    return
                }
                let english = source.audioStreams.first { track in
                    guard track.isExternal != true, let language = track.language?.lowercased() else { return false }
                    return language == "eng" || language == "en" || language.hasPrefix("en-")
                }
                try await player.load(url: stream.url, id: note.id.uuidString, startAt: start,
                                      httpHeaders: client.playbackHTTPHeaders, preferDirectVideo: stream.prefersDirectVideo,
                                      preferredAudioID: english?.index, discTitleID: note.discTitleID)
                try Task.checkCancellation()
                player.setNativeSubtitlesVisible(false)
                let deadline = ContinuousClock.now + .seconds(45)
                while !Task.isCancelled {
                    guard !Self.busy(main) else { self?.stop(); return }
                    guard !player.state.isFailed, ContinuousClock.now < deadline else {
                        self?.fail("片段播放失败，请重试")
                        return
                    }
                    if player.state == .ended || player.absoluteTime >= end {
                        if self?.state == .playing { self?.stop(); self?.state = .finished }
                        else { self?.fail("无法定位到这句台词") }
                        return
                    }
                    if self?.state == .loading, player.state == .playing, !player.isWaitingForMedia,
                       player.absoluteTime >= start - 0.05 {
                        player.isMuted = main.isMuted
                        self?.state = .playing
                    }
                    try await Task.sleep(for: .milliseconds(30))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail("无法读取原片，请检查资源库或片源")
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        engine?.stop()
        engine = nil
        state = .idle
        message = nil
    }

    private func fail(_ text: String) {
        stop()
        state = .failed
        message = text
    }
}
