import AppKit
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
    let offline = Mutex(false)
    let holdProgress = Mutex(false)
    let held = Mutex<[NWConnection]>([])
    let delayed = Mutex(false)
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
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
                guard let self, let data else { connection.cancel(); return }
                self.respond(connection, request: String(decoding: data, as: UTF8.self))
            }
        }
        listener.start(queue: .global())
    }

    private func respond(_ connection: NWConnection, request: String) {
        func reply(_ status: String, _ body: Data = Data(), _ headers: String = "") {
            let head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\(headers)\r\n"
            let bytes = Data(head.utf8) + (request.hasPrefix("HEAD ") ? Data() : body)
            connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
        }
        let path = request.split(separator: " ").dropFirst().first?.split(separator: "?").first ?? ""
        if path.hasSuffix("/slow") {
            delayed.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 0.4)
            reply("200 OK", Data(#"{"Id":"slow","Type":"Movie","RunTimeTicks":60000000}"#.utf8))
        } else if path.contains("/Sessions/Playing") {
            let action = String(path.split(separator: "/").last ?? "")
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
        } else if path.hasSuffix("/PlaybackInfo") {
            reply("200 OK", Data(#"{"PlaySessionId":"play","MediaSources":[{"Id":"source","Container":"mkv","SupportsDirectPlay":true}]}"#.utf8))
        } else if path.contains("/Items/") {
            reply("200 OK", Data(#"{"Id":"movie","Type":"Movie","RunTimeTicks":60000000}"#.utf8))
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

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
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
                                  serverID: "test", serverName: nil, userID: "user", userName: "user", accessToken: "test")
        let client = EmbyClient(account: account, identity: ClientIdentity(appName: "test", appVersion: "1", deviceName: "Mac", deviceID: "test"))
        let engine = try NativePlayerEngine()
        engine.isMuted = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerSurface(engine: engine))
        window.orderBack(nil)
        let session = PlaybackSession(client: client, serverID: "test", engine: engine)
        defer { session.close(); window.close() }
        await session.start(.emby(serverID: "test", itemID: "movie", resume: false))
        try #require(session.errorMessage == nil)
        try await test(session, server)
        session.close()
        await PlaybackSession.pendingReport?.value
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
    func historyPreparesAtResumePointWithoutReportingUntilClick(waitForReady: Bool) async throws {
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
            try #require(history.stage(prepared, on: engine, headers: client.playbackHTTPHeaders))
            defer { engine.stop() }
            if waitForReady {
                try await wait { engine.state == .paused }
                #expect(abs(engine.currentTime - 2) < 0.25)
            }
            #expect(server.reports.withLock { $0.isEmpty })
            let request = PlayRequest.emby(serverID: "test", itemID: item.id, resume: true)
            let hit = try #require(history.take(request))
            let player = PlaybackSession(client: client, serverID: "test", engine: engine)
            defer { player.close() }
            await player.start(request, prepared: hit)
            try await wait { engine.currentTime > 2.1 && engine.state == .playing }
            #expect(engine.currentTime < 3.5)
            #expect(player.playMode.contains("断点命中"))
            try await wait { server.reports.withLock { $0 == ["Playing"] } }
            #expect(history.take(request) == nil)
        }
    }

    @Test func historyKeepsOtherItemsButRejectsExpiredAndWrongPositions() async throws {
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
            let engine = try NativePlayerEngine()
            history.stage(other, on: engine, headers: [:])
            let fromStart = try #require(history.take(.emby(serverID: "other", itemID: item.id, resume: false)))
            #expect(fromStart.resumeLoad == nil)
            #expect(engine.state == .idle)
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
