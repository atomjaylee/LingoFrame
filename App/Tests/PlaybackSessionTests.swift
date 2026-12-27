import AppKit
import LearningCore
import MediaServerKit
import Network
import PlaybackKit
import SwiftUI
import Synchronization
import Testing

/// 在回环地址提供短片，并记录服务器收到的上报。可以让进度请求先失败一次，验证停止不会抢跑。
private final class TestServer: Sendable {
    let listener: NWListener
    let reports = Mutex<[String]>([])
    let stoppedPosition = Mutex<Int64?>(nil)
    let offline = Mutex(false)
    let holdProgress = Mutex(false)
    let held = Mutex<[NWConnection]>([])
    let subtitles = Mutex(false)
    let delayed = Mutex(false)
    let clipRequests = Mutex(0)
    let playbackRequests = Mutex(0)
    let sendsSession = Mutex(false)
    let episodeLists = Mutex<[Bool]>([])
    private let video: Data

    init() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mkv")
        defer { try? FileManager.default.removeItem(at: file) }
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PIXON_TEST_FFMPEG"] ?? "/usr/local/bin/ffmpeg")
        encoder.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                             "-f", "lavfi", "-i", "anullsrc", "-t", "6", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "12", "-c:a", "aac", file.path]
        try encoder.run()
        encoder.waitUntilExit()
        video = try Data(contentsOf: file)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.receive(connection, buffer: Data())
        }
        listener.start(queue: .global())
    }

    /// 请求头与上报正文可能分两次到达，收齐后再检查停止位置。
    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, let data else { connection.cancel(); return }
            let bytes = buffer + data
            if let split = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
                let length = header.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if bytes.count - split.upperBound >= length {
                    self.respond(connection, request: String(decoding: bytes, as: UTF8.self))
                    return
                }
            }
            guard !done, error == nil, bytes.count < 65536 else { connection.cancel(); return }
            self.receive(connection, buffer: bytes)
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        func reply(_ status: String, _ body: Data = Data(), _ headers: String = "") {
            let head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\(headers)\r\n"
            let bytes = Data(head.utf8) + (request.hasPrefix("HEAD ") ? Data() : body)
            connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
        }
        let path = request.split(separator: " ").dropFirst().first?.split(separator: "?").first ?? ""
        if path.hasSuffix("/PlaybackInfo") {
            playbackRequests.withLock { $0 += 1 }
        }
        if path.hasPrefix("/Videos/"), request.contains("PlaySessionId=") {
            sendsSession.withLock { $0 = true }
        }
        if path.hasSuffix("/slow") {
            delayed.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 0.4)
            reply("200 OK", Data(#"{"Id":"slow","Type":"Movie","RunTimeTicks":60000000}"#.utf8))
        } else if path.contains("/Sessions/Playing") {
            let action = String(path.split(separator: "/").last ?? "")
            if action == "Stopped", let body = request.components(separatedBy: "\r\n\r\n").last,
               let fields = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
                stoppedPosition.withLock { $0 = fields["PositionTicks"] as? Int64 }
                if fields["ItemId"] as? String == "first-episode" {
                    Thread.sleep(forTimeInterval: 0.45)
                    reports.withLock { $0.append("FirstEpisodeSaved") }
                }
            }
            let retry = reports.withLock { log in
                defer { log.append(action) }
                return action == "Progress" && !log.contains(action)
            }
            if action == "Progress", holdProgress.withLock({ $0 }) {
                held.withLock { $0.append(connection) }
                return
            }
            reply(retry ? "503 Unavailable" : "204 No Content")
        } else if offline.withLock({ $0 }) {
            reply("403 Forbidden")
        } else if path.hasSuffix("/PlaybackInfo"), subtitles.withLock({ $0 }) {
            reply("200 OK", Data(#"{"PlaySessionId":"play","MediaSources":[{"Id":"source","Container":"mkv","SupportsDirectPlay":true,"MediaStreams":[{"Index":31,"Type":"Subtitle","Codec":"srt","Language":"eng"},{"Index":32,"Type":"Subtitle","Codec":"srt","Language":"eng"}]}]}"#.utf8))
        } else if path.contains("/Subtitles/") {
            reply("200 OK", Data("1\n00:00:00,000 --> 00:00:01,000\nRun.\n\n2\n00:00:01,000 --> 00:00:05,500\nKeep going.".utf8))
        } else if path.hasSuffix("/PlaybackInfo") {
            reply("200 OK", Data(#"{"PlaySessionId":"play","MediaSources":[{"Id":"source","Container":"mkv","SupportsDirectPlay":true}]}"#.utf8))
        } else if path.hasSuffix("/Shows/show/Seasons") {
            reply("200 OK", Data(#"{"Items":[{"Id":"s1","IndexNumber":1},{"Id":"s2","IndexNumber":2}]}"#.utf8))
        } else if path.hasSuffix("/Shows/show/Episodes"), request.contains("SeasonId=s2") {
            reply("200 OK", Data(#"{"Items":[{"Id":"season-opener","Type":"Episode","SeriesId":"show","SeasonId":"s2"}]}"#.utf8))
        } else if path.hasSuffix("/Items/season-opener") {
            reply("200 OK", Data(#"{"Id":"season-opener","Type":"Episode","SeriesId":"show","SeasonId":"s2","RunTimeTicks":60000000}"#.utf8))
        } else if path.hasSuffix("/Shows/show/Episodes") {
            let saved = reports.withLock { $0.contains("FirstEpisodeSaved") }
            episodeLists.withLock { $0.append(saved) }
            reply("200 OK", Data(#"{"Items":[{"Id":"first-episode","Type":"Episode","SeriesId":"show","SeasonId":"s1","UserData":{"Played":\#(saved)}},{"Id":"second-episode","Type":"Episode","SeriesId":"show","SeasonId":"s1"}]}"#.utf8))
        } else if path.hasSuffix("/Items/first-episode") || path.hasSuffix("/Items/second-episode") {
            let id = path.split(separator: "/").last!
            reply("200 OK", Data(#"{"Id":"\#(id)","Type":"Episode","SeriesId":"show","SeasonId":"s1","RunTimeTicks":60000000}"#.utf8))
        } else if path.hasSuffix("/Items/next") {
            reply("200 OK", Data(#"{"Id":"next","Type":"Movie","RunTimeTicks":60000000}"#.utf8))
        } else if path.contains("/Items/") {
            clipRequests.withLock { $0 += 1 }
            reply("200 OK", Data(#"{"Id":"movie","Type":"Movie","RunTimeTicks":60000000,"MediaSources":[{"Id":"source","Container":"mkv","RunTimeTicks":60000000}]}"#.utf8))
        } else if path.hasPrefix("/Videos/") {
            let range = request.lowercased().components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
            let bounds = range?.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let end = min(video.count - 1, bounds?.last.flatMap { Int($0) } ?? video.count - 1)
            let start = bounds?.first.flatMap { Int($0) } ?? 0
            guard start <= end else { reply("416 Invalid"); return }
            let contentRange = range == nil ? "" : "Content-Range: bytes \(start)-\(end)/\(video.count)\r\n"
            reply(range == nil ? "200 OK" : "206 Partial Content", video[start...end], "Accept-Ranges: bytes\r\n" + contentRange)
        } else {
            reply("404 Not Found")
        }
    }
}

@Suite(.serialized)
@MainActor
struct PlaybackSessionTests {
    @Test func repositionFailureIsReadableAndUnknownErrorsRemainIntact() {
        let message = "Playback source could not resume at the requested position."
        #expect(PlaybackSession.playbackErrorText(message).contains("继续播放"))
        #expect(PlaybackSession.playbackErrorText("Source has no video stream").contains("没有视频"))
        #expect(PlaybackSession.playbackErrorText("其他错误") == "其他错误")
    }

    @Test func mediaDetailsUseTheSameTextTrackAsLearning() throws {
        let data = Data("""
            {"id":"film","mediaStreams":[
                {"type":"Subtitle","index":1,"language":"eng","isForced":true,"codec":"srt"},
                {"type":"Subtitle","index":2,"language":"eng","isTextSubtitleStream":false},
                {"type":"Subtitle","index":3,"language":"en","displayTitle":"English SDH","codec":"srt"},
                {"type":"Subtitle","index":4,"language":"en-US","codec":"subrip"}
            ]}
            """.utf8)
        let source = try JSONDecoder().decode(MediaSourceInfo.self, from: data)
        let tracks = PlaybackSession.learningSubtitles(from: source)
        #expect(source.subtitleStreams.count == 4)
        #expect(tracks.options.map(\.id) == [2, 3, 4])
        #expect(tracks.primary?.id == 4)
        #expect(tracks.primary?.isText == true)
    }

    @Test func mediaDetailsDoNotOfferTextLookupForBitmapOrMissingSubtitles() throws {
        let data = Data("""
            {"id":"film","mediaStreams":[
                {"type":"Subtitle","index":2,"language":"eng","codec":"pgssub","isTextSubtitleStream":false}
            ]}
            """.utf8)
        var source = try JSONDecoder().decode(MediaSourceInfo.self, from: data)
        #expect(PlaybackSession.learningSubtitles(from: source).primary?.isText == false)
        source.mediaStreams = []
        #expect(PlaybackSession.learningSubtitles(from: source).primary == nil)
    }

    @Test func scrubberJoinsFrameSeamsWithoutExtendingTheCache() {
        let ranges = (0..<150).map { index in
            let start = Double(index) * 8.021
            return BufferedRange(lowerBound: start, upperBound: start + 8)
        }
        let displayed = PlaybackSession.scrubberRanges(ranges, duration: 1203.15)
        #expect(displayed.count == 1)
        #expect(displayed.first?.lowerBound == 0)
        #expect(displayed.first?.upperBound == ranges.last?.upperBound)
        #expect(!PlaybackSession.hasBufferForNextItem(ranges, at: 0, duration: 1203.15, rate: 1))
    }

    @Test func scrubberKeepsRealGapsAndClipsToTheMovie() {
        let ranges = [BufferedRange(lowerBound: 25, upperBound: 65),
                      BufferedRange(lowerBound: -1, upperBound: 10),
                      BufferedRange(lowerBound: 6, upperBound: 12),
                      BufferedRange(lowerBound: 20, upperBound: 20.2)]
        #expect(PlaybackSession.scrubberRanges(ranges, duration: 60) == [
            BufferedRange(lowerBound: 0, upperBound: 12),
            BufferedRange(lowerBound: 20, upperBound: 20.2),
            BufferedRange(lowerBound: 25, upperBound: 60),
        ])
        #expect(PlaybackSession.scrubberRanges(ranges, duration: 0).isEmpty)
        #expect(PlaybackSession.scrubberRanges([], duration: 60).isEmpty)
    }

    @Test func nextEpisodeNeedsContinuousBufferAtPlaybackSpeed() {
        let ranges = [BufferedRange(lowerBound: 5, upperBound: 22), BufferedRange(lowerBound: 25, upperBound: 60)]
        func canPrepare(at time: Double, rate: Double = 1) -> Bool {
            PlaybackSession.hasBufferForNextItem(ranges, at: time, duration: 60, rate: rate)
        }
        #expect(canPrepare(at: 10))
        #expect(!canPrepare(at: 10, rate: 2))
        #expect(!canPrepare(at: 20))
        #expect(!canPrepare(at: 23))
        #expect(canPrepare(at: 58))
        #expect(!canPrepare(at: 60))
    }

    private func wait(at location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            try #require(ContinuousClock.now < deadline, sourceLocation: location)
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func withMovie(_ test: (PlaybackSession, TestServer) async throws -> Void) async throws {
        let server = try TestServer()
        defer {
            server.held.withLock { $0.forEach { $0.cancel() } }
            server.listener.cancel()
        }
        try await wait { (server.listener.port?.rawValue ?? 0) > 0 }
        let port = try #require(server.listener.port)
        let account = EmbyAccount(serverURL: URL(string: "http://127.0.0.1:\(port.rawValue)")!,
                                  serverID: "test", serverName: nil, userID: UUID().uuidString, userName: "user", accessToken: "test")
        let client = EmbyClient(account: account, identity: ClientIdentity(appName: "test", appVersion: "1", deviceName: "Mac", deviceID: "test"))
        let engine = try NativePlayerEngine()
        engine.isMuted = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerSurface(engine: engine))
        window.orderBack(nil)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PlaybackSession(client: client, serverID: "test", engine: engine, learningDefaults: defaults)
        defer { session.close(); window.close() }
        await session.start(.emby(serverID: "test", itemID: "movie", resume: false))
        try #require(session.errorMessage == nil)
        try await test(session, server)
        session.close()
        await PlaybackSession.pendingReport?.value
    }

    private func clipNote(_ id: String = "movie", start: Int64 = 2000, end: Int64 = 3100,
                          version: String? = nil) throws -> StudyNote {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("study.json")
        let library = StudyLibrary(file: file)
        let source = StudySource(serverID: "test", itemID: id, title: "Movie")
        let cue = SubtitleCue(range: TimeRange(startMs: start, endMs: end), text: "Keep going.")
        library.saveWord("Keep", source: source, cue: cue, translation: nil, mediaSourceID: version)
        return try #require(StudyLibrary(file: file).words.first)
    }

    @Test func reviewClipEndsAndReplaysWithoutMovingPausedMovieOrReporting() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.state == .playing && session.engine.currentTime > 0.3 }
            session.engine.pause()
            try await wait { session.engine.state == .paused && !server.reports.withLock { $0.isEmpty } }
            let position = session.engine.resumePosition
            let reports = server.reports.withLock { $0 }
            let requests = server.playbackRequests.withLock { $0 }
            server.sendsSession.withLock { $0 = false }
            let clip = ReviewClip()
            defer { clip.stop() }
            let note = try clipNote()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            for _ in 0..<2 {
                clip.play(note, client: session.client, main: session.engine)
                let engine = try #require(clip.engine)
                #expect(engine !== session.engine)
                window.contentView = NSHostingView(rootView: PlayerSurface(engine: engine))
                window.orderBack(nil)
                try await wait { clip.state == .playing && engine.currentTime >= 2 }
                #expect(engine.isMuted)
                #expect(engine.currentTime < 3.1)
                try await wait { clip.state == .finished }
                #expect(clip.engine == nil)
                #expect(engine.state == .idle)
                #expect(session.engine.state == .paused)
                #expect(abs(session.engine.resumePosition - position) < 0.12)
            }
            #expect(server.reports.withLock { $0 } == reports)
            #expect(server.playbackRequests.withLock { $0 } == requests)
            #expect(!server.sendsSession.withLock { $0 })
            session.engine.play()
            try await wait { session.engine.currentTime > position + 0.25 }
        }
    }

    @Test func reviewClipCancelsOnDismissReplacementAndNormalPlayback() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.state == .playing && session.engine.currentTime > 0.3 }
            let clip = ReviewClip()
            defer { clip.stop() }
            let note = try clipNote(version: "source")
            #expect(note.mediaSourceID == "source")
            let count = server.clipRequests.withLock { $0 }
            clip.play(note, client: session.client, main: session.engine)
            #expect(clip.engine == nil)
            #expect(server.clipRequests.withLock { $0 } == count)
            session.engine.pause()
            try await wait { session.engine.state == .paused }
            let slow = try clipNote("slow")
            clip.play(slow, client: session.client, main: session.engine)
            try await wait { server.delayed.withLock { $0 } }
            let stale = try #require(clip.engine)
            clip.play(note, client: session.client, main: session.engine)
            let current = try #require(clip.engine)
            #expect(stale !== current)
            try await wait { clip.state == .playing }
            #expect(stale.state == .idle)
            clip.stop()
            try await Task.sleep(for: .milliseconds(500))
            #expect(current.state == .idle)
            #expect(clip.state == .idle && clip.engine == nil)
            clip.play(note, client: session.client, main: session.engine)
            try await wait { clip.state == .playing }
            session.engine.play()
            try await wait { clip.engine == nil && session.engine.state == .playing }
        }
    }

    @Test func reviewClipMissingSourceAndBadTimeNeverFallBackToNormalPlay() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.state == .playing && session.engine.currentTime > 0.3 && !server.reports.withLock { $0.isEmpty } }
            session.engine.pause()
            try await wait { session.engine.state == .paused }
            let reports = server.reports.withLock { $0 }
            let clip = ReviewClip()
            defer { clip.stop() }
            let note = try clipNote()
            clip.play(note, client: nil, main: session.engine)
            #expect(clip.state == .failed && clip.engine == nil)
            for invalid in [try clipNote(start: 2000, end: 2000), try clipNote(start: 8000, end: 9000),
                            try clipNote(version: "removed")] {
                clip.play(invalid, client: session.client, main: session.engine)
                try await wait { clip.state != .loading }
                #expect(clip.state == .failed)
                #expect(clip.engine == nil)
            }
            server.offline.withLock { $0 = true }
            clip.play(note, client: session.client, main: session.engine)
            try await wait { clip.state != .loading }
            #expect(clip.state == .failed)
            server.offline.withLock { $0 = false }
            #expect(clip.engine == nil)
            #expect(session.engine.state == .paused)
            #expect(server.reports.withLock { $0 } == reports)
        }
    }

    @Test func onlyTheSameOpenMovieReturnsToTheExistingPlayer() async throws {
        try await withMovie { session, _ in
            try await wait { session.engine.state == .playing && session.engine.currentTime > 0.2 }
            #expect(session.isWatching(serverID: "test", itemID: "movie"))
            #expect(!session.isWatching(serverID: "other", itemID: "movie"))
            #expect(!session.isWatching(serverID: "test", itemID: "next"))
            session.engine.pause()
            try await wait { session.engine.state == .paused }
            #expect(session.isWatching(serverID: "test", itemID: "movie"))
            await session.start(.study(serverID: "test", itemID: "movie", position: nil))
            #expect(!session.isWatching(serverID: "test", itemID: "movie"))
        }
    }

    @Test func immediateCloseAfterSkipSavesRequestedPosition() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.currentTime > 0.3 && session.engine.state == .playing }
            session.seek(by: 2)
            let expected = Ticks.from(seconds: session.engine.resumePosition)
            session.close()
            await PlaybackSession.pendingReport?.value
            #expect(server.stoppedPosition.withLock { $0 } == expected)
        }
    }

    @Test func learningFromCurrentMovieEndsWatchReportBeforeJump() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.currentTime > 0.3 && server.reports.withLock { $0 == ["Playing"] } }
            let before = Ticks.from(seconds: session.engine.resumePosition)
            await session.start(.study(serverID: "test", itemID: "movie", position: 3))
            await PlaybackSession.pendingReport?.value
            #expect(server.stoppedPosition.withLock { $0 } == before)
            #expect(server.reports.withLock { $0 } == ["Playing", "Stopped"])
            try await wait { session.engine.currentTime >= 3.25 && session.engine.state == .playing && !session.engine.isWaitingForMedia }
            session.togglePlay()
            try await wait { session.engine.state == .paused }
            session.close()
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0 } == ["Playing", "Stopped"])
        }
    }

    @Test func episodePickerWaitsForPreviousEpisodeProgress() async throws {
        try await withMovie { session, server in
            await session.play(itemID: "first-episode", resume: false)
            try await wait { session.engine.state == .playing && session.siblings.count == 2 }
            await PlaybackSession.pendingReport?.value
            #expect(session.siblings.first?.isPlayed == false)
            await session.play(itemID: "second-episode", resume: false)
            try await wait { server.episodeLists.withLock { $0.count == 2 } }
            await PlaybackSession.pendingReport?.value
            try #require(server.episodeLists.withLock { $0 } == [false, true])
            try await wait { session.previousItem?.isPlayed == true }
        }
    }

    @Test func crossingSeasonsKeepsTheFinaleUntilLeavingTheShow() async throws {
        try await withMovie { session, _ in
            await session.play(itemID: "second-episode", resume: false)
            try await wait { session.nextItem?.id == "season-opener" }
            #expect(session.previousItem?.id == "first-episode")
            await session.play(itemID: "season-opener", resume: true)
            try await wait { session.siblings.first?.id == "season-opener" }
            #expect(session.previousItem?.id == "second-episode")
            await session.play(itemID: "movie", resume: false)
            await session.play(itemID: "season-opener", resume: true)
            try await wait { session.siblings.first?.id == "season-opener" }
            #expect(session.previousItem == nil)
        }
    }

    @Test func learningAndSwitchingEpisodesDoNotReportUntilWatchingAgain() async throws {
        try await withMovie { session, server in
            session.close()
            await PlaybackSession.pendingReport?.value
            server.reports.withLock { $0.removeAll() }
            await session.start(.study(serverID: "test", itemID: "movie", position: 1.5))
            try await wait { session.engine.state == .playing && session.engine.absoluteTime > 1.7 }
            await session.play(itemID: "next", resume: false)
            #expect(session.item?.id == "next")
            try await wait { session.engine.state == .playing && session.engine.absoluteTime > 0.3 }
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0.isEmpty })
            await session.start(.emby(serverID: "test", itemID: "movie", resume: true))
            try await wait { session.engine.state == .playing && session.engine.absoluteTime > 0.3 }
            session.close()
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0 } == ["Playing", "Stopped"])
        }
    }

    @Test func switchingSubtitleClearsStaleLineBeforeKeyboardNavigation() async throws {
        try await withMovie { session, server in
            server.subtitles.withLock { $0 = true }
            session.setLearningPanelVisible(true)
            await session.play(itemID: "movie", resume: false)
            try await wait { session.currentLine == 1 }
            session.selectPrimarySubtitle(session.subtitleOptions[1])
            #expect(session.primaryCues.isEmpty)
            try #require(session.currentLine == nil)
            #expect(session.activeLine == nil)
            session.previousSentence()
        }
    }

    @Test(arguments: [true, false])
    func manualScrubOverridesLoopAndPause(loop: Bool) async throws {
        try await withMovie { session, server in
            server.subtitles.withLock { $0 = true }
            session.setLearningPanelVisible(true)
            await session.play(itemID: "movie", resume: false)
            try await wait { session.currentLine == 0 && session.engine.currentTime > 0.2 }
            session.loopMode = loop ? .three : .off
            session.pauseAfterSentence = !loop
            await session.scrub(to: 3, dragged: true)
            try await Task.sleep(for: .milliseconds(540))
            #expect(session.engine.absoluteTime >= 3)
            #expect(session.engine.state == .playing)
            #expect(session.currentLine == 1)
            #expect(session.loopPass == 1)
        }
    }

    @Test func openEndedBitmapCuesUseNextLineOrBoundedFallback() {
        let start = MediaTime(ms: 641_641)
        let unknown = TimeRange(start: start, end: MediaTime(ms: 4_295_608_936))
        #expect(unknown.learningRange().end.ms == 645_641)
        #expect(unknown.learningRange(next: MediaTime(ms: 642_921)).end.ms == 642_921)
        #expect(unknown.learningRange(next: start).end.ms == 645_641)
        let valid = TimeRange(start: start, end: MediaTime(ms: 649_000))
        #expect(valid.learningRange() == valid)
    }

    @Test func learningKeysStayInPanelAndHiddenModeSurvivesReload() async throws {
        try await withMovie { session, server in
            @MainActor func press(_ key: String) throws -> Bool {
                session.performLearningCommand(try #require(Bindings.defaults.command(for: KeyChord(key))))
            }
            #expect(Bindings.defaults.command(for: KeyChord("s")) == nil)
            for key in ["l", "t", "h"] { #expect(try !press(key)) }
            server.subtitles.withLock { $0 = true }
            session.setLearningPanelVisible(true)
            #expect(try !press("l"))
            #expect(try press("t"))
            #expect(session.subtitleMode == .primaryOnly)
            await session.play(itemID: "movie", resume: false)
            try await wait { session.primaryCues.count == 2 && session.engine.state == .playing }
            #expect(session.subtitleMode == .primaryOnly)
            #expect(try press("l"))
            #expect(session.loopMode == .three)
            #expect(try press("h"))
            #expect(session.subtitleMode == .blurPrimary)
            #expect(try press("h"))
            #expect(session.subtitleMode == .off)
            #expect(try !press("l"))
            try await wait { session.engine.absoluteTime > 1.3 }
            #expect(session.loopPass == 1)
            await session.start(.study(serverID: "test", itemID: "movie", position: nil))
            #expect(session.subtitleMode == .off)
            await session.play(itemID: "movie", resume: false)
            #expect(session.subtitleMode == .off)
            #expect(session.primaryCues.isEmpty)
            #expect(try press("h"))
            #expect(session.subtitleMode == .bilingual)
            try await wait { session.primaryCues.count == 2 }
            #expect(try press("l"))
            #expect(!session.loopEnabled)
            session.pauseAfterSentence = true
            session.setLearningPanelVisible(false)
            try await wait { session.engine.absoluteTime > 1.3 }
            #expect(session.engine.state == .playing)
        }
    }

    @Test func learningLoopAndSentencePauseStillWorkWhileVisible() async throws {
        try await withMovie { session, server in
            server.subtitles.withLock { $0 = true }
            session.setLearningPanelVisible(true)
            await session.play(itemID: "movie", resume: false)
            try await wait { session.currentLine == 0 && session.engine.state == .playing }
            session.pauseAfterSentence = true
            #expect(session.performLearningCommand(.toggleLoop))
            try await wait { session.loopPass == 2 && session.engine.absoluteTime < 1 }
            #expect(session.engine.state == .playing)
            #expect(session.performLearningCommand(.toggleLoop))
            try await wait { session.engine.state == .paused }
            #expect(session.engine.absoluteTime >= 1)
            #expect(session.engine.absoluteTime < 1.5)
        }
    }

    @Test func touchingCuesKeepTheFinishedSentenceForReplay() async throws {
        try await withMovie { session, server in
            server.subtitles.withLock { $0 = true }
            session.setLearningPanelVisible(true)
            await session.play(itemID: "movie", resume: false)
            let port = try #require(server.listener.port)
            let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/Subtitles/31/Stream.srt"))
            session.engine.addExternalSubtitle(URLRequest(url: url), name: "English", language: "eng")
            try await wait { !session.engine.subtitleOptions.isEmpty }
            let track = try #require(session.engine.subtitleOptions.first)
            session.engine.selectSubtitle(track.id)
            try await wait { session.currentLine == 0 && session.engine.state == .playing }
            session.pauseAfterSentence = true
            try await wait { session.engine.state == .paused }
            try await Task.sleep(for: .milliseconds(220))
            #expect(session.engine.currentTime >= 1)
            #expect(session.activeLine == 0)
            #expect(session.currentLine == 0)
            #expect(session.engine.currentSubtitleText == "Run.")
            session.replaySentence()
            try await wait { session.engine.state == .playing && !session.engine.isSeeking }
            #expect(session.engine.currentTime < 1)
            try await wait { session.engine.state == .paused }
            #expect(session.activeLine == 0)
            session.togglePlay()
            try await wait { session.engine.state == .playing && session.activeLine == 1 }
            try await wait { session.engine.currentSubtitleText == "Keep going." }
            session.engine.pause()
            try await Task.sleep(for: .milliseconds(220))
            #expect(session.activeLine == 1)
        }
    }

    @Test func learningModeRestoresAcrossSessions() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = try NativePlayerEngine()
        func makeSession() -> PlaybackSession {
            PlaybackSession(client: nil, serverID: nil, engine: engine, learningDefaults: defaults)
        }
        let session = makeSession()
        #expect(session.subtitleMode == .bilingual)
        for mode in [SubtitleMode.primaryOnly, .blurPrimary, .off, .bilingual] {
            session.subtitleMode = mode
            #expect(makeSession().subtitleMode == mode)
        }
    }

    @Test func learningTranslationRestoresOnlyMatchingCuesAndTracks() async throws {
        try await withMovie { session, server in
            server.subtitles.withLock { $0 = true }
            await session.play(itemID: "movie", resume: false)
            session.setLearningPanelVisible(true)
            try await wait { session.primaryCues.count == 2 }
            let file = try #require(session.translationCacheURL)
            defer { try? FileManager.default.removeItem(at: file) }
            let first = session.primaryCues[0], second = session.primaryCues[1]
            let changed = SubtitleCue(range: second.range, text: "Changed.")
            try Data("broken".utf8).write(to: file)
            await TranslationCache.shared.append([first: "跑。", changed: "已改。"], to: file)
            #expect(await session.prepareSystemTranslation())
            #expect(session.translation(for: first) == "跑。")
            #expect(session.translation(for: second) == nil)
            await TranslationCache.shared.append([second: "继续。"], to: file)
            #expect(await !session.prepareSystemTranslation())
            #expect(session.translation(for: second) == "继续。")
            session.selectPrimarySubtitle(session.subtitleOptions[1])
            try await wait { session.primaryCues.count == 2 }
            #expect(session.translationCacheURL != file)
            #expect(await session.prepareSystemTranslation())
            #expect(session.translation(for: first) == nil)
        }
    }

    @Test func switchingToPreparedStudyItemIgnoresLateResponse() async throws {
        try await withMovie { session, server in
            let item = try #require(session.item)
            let stream = try #require(session.stream)
            let prepared = PreparedPlayback(serverID: "test", item: item, stream: stream, startAt: 0, isPrewarmed: false)
            let old = Task { await session.play(itemID: "slow", resume: false) }
            try await wait { server.delayed.withLock { $0 } }
            await session.start(.study(serverID: "test", itemID: item.id, position: 2), prepared: prepared)
            await old.value
            try await wait { session.engine.state == .playing && session.engine.currentTime >= 2 }
            #expect(session.item?.id == "movie")
            #expect(session.playMode.contains("元数据命中"))
            #expect(session.engine.currentTime < 3.5)
        }
    }

    @Test(arguments: [false, true])
    func historyClickUsesPositionOnlyWhenResuming(resume: Bool) async throws {
        try await withMovie { session, server in
            let item = try #require(session.item)
            let stream = try #require(session.stream)
            let client = try #require(session.client)
            session.close()
            await PlaybackSession.pendingReport?.value
            server.reports.withLock { $0.removeAll() }
            let engine = try NativePlayerEngine()
            engine.isMuted = true
            let history = ResumeHistory()
            let prepared = PreparedPlayback(serverID: "test", item: item, stream: stream, startAt: 2, isPrewarmed: false)
            history.store(prepared)
            #expect(engine.state == .idle)
            #expect(server.reports.withLock { $0.isEmpty })
            let request = PlayRequest.emby(serverID: "test", itemID: item.id, resume: resume)
            let hit = try #require(history.take(request))
            let player = PlaybackSession(client: client, serverID: "test", engine: engine)
            defer { player.close() }
            await player.start(request, prepared: hit)
            let start = resume ? 2.0 : 0.0
            try await wait { engine.currentTime > start + 0.1 && engine.state == .playing }
            #expect(engine.currentTime < start + 1.5)
            #expect(player.playMode.contains("元数据命中"))
            try await wait { server.reports.withLock { $0 == ["Playing"] } }
            #expect(history.take(request) == nil)
        }
    }

    @Test func historyKeepsServersSeparateAndRejectsExpiredEntries() async throws {
        try await withMovie { session, _ in
            let item = try #require(session.item)
            let stream = try #require(session.stream)
            let history = ResumeHistory()
            var first = PreparedPlayback(serverID: "test", item: item, stream: stream, startAt: 2, isPrewarmed: false)
            history.store(first)
            var other = first
            other.serverID = "other"
            history.store(other)
            #expect(history.take(.emby(serverID: "wrong", itemID: item.id, resume: true)) == nil)
            #expect(history.take(.emby(serverID: "test", itemID: item.id, resume: true))?.startAt == 2)
            #expect(history.take(.emby(serverID: "other", itemID: item.id, resume: true))?.serverID == "other")
            first.preparedAt = .now - .seconds(301)
            history.store(first)
            #expect(history.take(.emby(serverID: "test", itemID: item.id, resume: true)) == nil)
        }
    }

    @Test func expiredPreparationRefreshesSourceAndResumePoint() async throws {
        try await withMovie { session, _ in
            let item = try #require(session.item)
            let stream = try #require(session.stream)
            let expired = PreparedPlayback(serverID: "test", item: item, stream: stream, startAt: 4,
                                           isPrewarmed: true, preparedAt: .now - .seconds(301))
            await session.start(.emby(serverID: "test", itemID: item.id, resume: true), prepared: expired)
            try await wait { session.engine.state == .playing && session.engine.currentTime > 0.1 }
            #expect(session.engine.currentTime < 1)
            #expect(!session.playMode.contains("命中"))
        }
    }

    @Test func replayAndScrubAfterEndRestartReporting() async throws {
        try await withMovie { session, server in
            let engine = session.engine
            try await wait { engine.state == .ended }
            await session.replay()
            try await wait { engine.state == .playing && engine.currentTime > 0.1 }
            #expect(engine.currentTime < 1)
            try await wait { engine.state == .ended }
            await session.scrub(to: 2, dragged: true)
            try await wait { engine.state == .playing && engine.currentTime >= 2 }
            #expect(engine.currentTime < 3)
            session.close()
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0 } == ["Playing", "Stopped", "Playing", "Stopped", "Playing", "Stopped"])
        }
    }

    @Test func stalledProgressIsBoundedAndOnlyLatestUpdateWaits() async throws {
        try await withMovie { session, server in
            try await wait { session.engine.currentTime > 0.2 }
            server.holdProgress.withLock { $0 = true }
            session.togglePlay()
            try await wait { server.held.withLock { !$0.isEmpty } }
            server.holdProgress.withLock { $0 = false }
            for _ in 0..<4 { session.togglePlay() }
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0 } == ["Playing", "Progress", "Progress"])

            server.holdProgress.withLock { $0 = true }
            session.togglePlay()
            try await wait { server.held.withLock { $0.count == 2 } }
            let start = ContinuousClock.now
            await session.play(itemID: "movie", resume: false)
            try await wait { server.reports.withLock { $0.filter { $0 == "Playing" }.count == 2 } }
            #expect(start.duration(to: .now) < .seconds(4))
            #expect(server.reports.withLock { Array($0.suffix(2)) } == ["Stopped", "Playing"])
        }
    }

    @Test func failedRetryKeepsPositionAndStopWaitsForProgress() async throws {
        try await withMovie { session, server in
            let engine = session.engine
            try await wait { engine.currentTime >= 2 }
            session.togglePlay()
            let position = engine.resumePosition
            try await wait { server.reports.withLock { $0.contains("Progress") } }
            server.offline.withLock { $0 = true }
            await session.retry()
            #expect(session.errorMessage != nil)
            #expect(session.failureReason == .accessDenied)
            server.offline.withLock { $0 = false }
            await session.retry()
            try await wait { engine.state == .playing && engine.currentTime > 0 }
            #expect(abs(engine.currentTime - position) < 1)
            #expect(session.failureReason == nil)
            session.close()
            await PlaybackSession.pendingReport?.value
            #expect(server.reports.withLock { $0 } == ["Playing", "Progress", "Progress", "Stopped", "Playing", "Stopped"])
        }
    }
}
