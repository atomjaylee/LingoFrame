import AetherEngine
import Foundation
import Testing
@testable import PlaybackNative

@Test func longDiscScrubUsesNearbyVideoEntryOnly() throws {
    // 一个主视频轨，两个粗索引。第一帧位于第 600 秒附近，第二段跨过时间戳高位。
    var clip = Array("HDMV0300".utf8) + [UInt8](repeating: 0, count: 76)
    func put(_ at: Int, _ value: Int) {
        for i in 0..<4 { clip[at+i] = UInt8(truncatingIfNeeded: value >> (24 - i * 8)) }
    }
    put(16, 32)
    put(32, 48)
    clip[39] = 1
    clip[40] = 0x10
    clip[41] = 0x11
    put(44, (2 << 18) | 3)
    put(48, 14)
    put(52, 20)
    put(56, 102)
    put(64, (1 << 14) | 162)
    let middle = 950.0956444444445
    for (i, time) in [600.0, middle, 951.0].enumerated() {
        put(72 + i * 4, ((Int((time * 45000).rounded()) >> 8) & 2047) << 17)
    }
    let index = try #require(DiscScrubIndex(clip))
    let target = try #require(index.landing(at: 350, start: 600, duration: 351.1))
    #expect(abs(target - 350.096) < 0.003)
    #expect(index.landing(at: 200, start: 600, duration: 351.1) == nil)
    #expect(index.landing(at: 350, start: 610, duration: 351.1) == nil)
    #expect(index.landing(at: 350, start: 600, duration: 500) == nil)
    for end in 0..<clip.count { #expect(DiscScrubIndex(Array(clip.prefix(end))) == nil) }
    put(48, 0xffff_ffff)
    #expect(DiscScrubIndex(clip) == nil)
}

@Test func remoteDiscKeepsFastSeekingWhileOffloadingUHDVideo() {
    #expect(DiscVideoRoute(fastNative: false, width: 3840, height: 2160) == .accelerated)
    #expect(DiscVideoRoute(fastNative: true, width: 3840, height: 2160) == .native)
    #expect(DiscVideoRoute(fastNative: false, width: 1920, height: 1080) == .software)
    #expect(DiscVideoRoute(fastNative: false, width: 1920, height: 1080, codec: "h264") == .accelerated)
    #expect(DiscVideoRoute(fastNative: false, width: 1280, height: 720, codec: "hevc") == .accelerated)
    #expect(DiscVideoRoute(fastNative: false, width: 1920, height: 1080, codec: "vc1") == .software)
    #expect(DiscVideoRoute(fastNative: true, width: 1920, height: 1080) == .native)
    #expect(DiscVideoRoute(fastNative: false, width: 720, height: 480) == .software)
}

@Test func singleClipBandwidthExcludesDiscExtras() {
    let clip = DiscClipInfo(clipID: "00001", inTicks: 0, outTicks: 2_700_000, stcID: 0, connectionCondition: 1)
    let main = TitleInfo(id: 0, name: "正片", durationSeconds: 60, chapterCount: 1, clips: [clip])
    let multi = TitleInfo(id: 1, name: "合集", durationSeconds: 120, chapterCount: 2, clips: [clip, clip])
    let info = Array("HDMV0200".utf8) + Array(repeating: UInt8(0), count: 48) + [0, 0x25, 0x8c, 0xa0]
    let total: Int64 = 665_000_000
    #expect(RemoteDiscSource.featureSize(title: main, clipInfo: info, totalSize: total) == 0x258ca0 * 192)
    #expect(RemoteDiscSource.featureSize(title: multi, clipInfo: info, totalSize: total) == total)
    #expect(RemoteDiscSource.featureSize(title: main, clipInfo: [], totalSize: total) == total)
    #expect(RemoteDiscSource.featureSize(title: main, clipInfo: info, totalSize: 1000) == 1000)
}

@Test func discRouteIgnoresLatencyButCountsSlowTransfers() {
    let start = ContinuousClock.now
    var samples = DiscThroughput()
    for delay in [60, 100, 250] {
        var response = DiscThroughput()
        let first = start + .milliseconds(delay)
        response.received(64 * 1024, at: first)
        response.received(720_000, at: first + .milliseconds(60))
        samples.include(response)
    }
    // 每连接 96 Mbps，两条并发恰好达到普通原盘 19.2 Mbps 的十倍。
    #expect(samples.supports(bytesPerSecond: 2_400_000, isDolbyVision: false))
    #expect(!samples.supports(bytesPerSecond: 2_500_000, isDolbyVision: false))
    var slow = DiscThroughput()
    slow.received(64 * 1024, at: start)
    slow.received(1_000_000, at: start + .milliseconds(250))
    samples.include(slow)
    #expect(!samples.supports(bytesPerSecond: 2_400_000, isDolbyVision: false))
    #expect(!DiscThroughput().supports(bytesPerSecond: 1, isDolbyVision: true))
}

@Test func nativeDiscRouteUsesCombinedBandwidthAndPreservesDolbyVision() {
    func supports(_ multiple: Double, dolbyVision: Bool) -> Bool {
        let start = ContinuousClock.now
        var sample = DiscThroughput()
        sample.received(64 * 1024, at: start)
        sample.received(Int(1_000_000 * multiple / 2), at: start + .seconds(1))
        return sample.supports(bytesPerSecond: 1_000_000, isDolbyVision: dolbyVision)
    }

    #expect(!supports(9, dolbyVision: false))
    #expect(!supports(9.99, dolbyVision: false))
    #expect(supports(10, dolbyVision: false))
    #expect(supports(12.5, dolbyVision: false))
    #expect(!supports(1.99, dolbyVision: true))
    #expect(supports(2, dolbyVision: true))
    #expect(supports(9, dolbyVision: true))
}

private let totalBytes = 3 * 1024 * 1024 + 123
private let originURL = URL(string: "https://origin.test/Videos/1/stream.iso")!
private let edgeURL = URL(string: "https://edge.test/file")!

private func byte(at offset: Int) -> UInt8 { UInt8(offset % 251) }

/// 模拟“源站 302 到 CDN”的链路，并统计每一跳的请求数。
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    // 测试盘只生成一次，避免把逐字节生成数据的时间算到预读等待里。
    private static let disc = Data((0..<totalBytes).map(byte(at:)))
    nonisolated(unsafe) static var originRequests = 0
    nonisolated(unsafe) static var edgeRequests = 0
    nonisolated(unsafe) static var redirectURL = edgeURL
    nonisolated(unsafe) static var edgeFailuresLeft = 0
    nonisolated(unsafe) static var interruptAfter: (Int, DispatchSemaphore)?
    nonisolated(unsafe) private static var recordedOffsets: [Int] = []
    static var offsets: [Int] {
        lock.lock(); defer { lock.unlock() }
        return recordedOffsets
    }
    nonisolated(unsafe) static var failureStatus = 403
    nonisolated(unsafe) static var ignoresRange = false
    nonisolated(unsafe) static var responseLimit = totalBytes
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        originRequests = 0
        edgeRequests = 0
        redirectURL = edgeURL
        edgeFailuresLeft = 0
        interruptAfter = nil
        recordedOffsets = []
        failureStatus = 403
        ignoresRange = false
        responseLimit = totalBytes
    }

    static func counts() -> (origin: Int, edge: Int) {
        lock.lock(); defer { lock.unlock() }
        return (originRequests, edgeRequests)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == "origin.test" {
            Self.lock.lock()
            Self.originRequests += 1
            let redirect = Self.redirectURL
            Self.lock.unlock()
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": redirect.absoluteString])!
            var next = request
            next.url = redirect
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        Self.lock.lock()
        Self.edgeRequests += 1
        let shouldFail = url != Self.redirectURL || Self.edgeFailuresLeft > 0
        if Self.edgeFailuresLeft > 0 { Self.edgeFailuresLeft -= 1 }
        let ignoresRange = Self.ignoresRange
        Self.lock.unlock()
        if shouldFail { return respond(url, Self.failureStatus, [:], Data()) }
        if ignoresRange { return respond(url, 200, [:], Data(repeating: 0, count: 16)) }
        let header = request.value(forHTTPHeaderField: "Range")!
        let bounds = header.dropFirst("bytes=".count).split(separator: "-").map { Int($0)! }
        Self.lock.lock()
        Self.recordedOffsets.append(bounds[0])
        let cut = Self.interruptAfter
        Self.interruptAfter = nil
        Self.lock.unlock()
        let end = min(bounds[1], totalBytes - 1, bounds[0] + Self.responseLimit - 1)
        let body = Self.disc.subdata(in: bounds[0]..<(end + 1))
        let headers = ["Content-Range": "bytes \(bounds[0])-\(end)/\(totalBytes)"]
        if let (cut, received) = cut {
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body.prefix(cut))
            // 同一轮内立即报错会让 URLSession 丢弃还没交给读取器的数据。等首块实际到达后再断开。
            DispatchQueue.global().async { [self] in
                _ = received.wait(timeout: .now() + 2)
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
        } else {
            respond(url, 206, headers, body)
        }
    }

    private func respond(_ url: URL, _ status: Int, _ headers: [String: String], _ body: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func makeReader(readsAhead: Bool = false) throws -> DiscRangeReader {
    let config = RemoteDiscSource.defaultConfiguration()
    config.protocolClasses = [StubProtocol.self]
    return DiscRangeReader(source: try RemoteDiscSource(url: originURL, headers: [:], configuration: config),
                           readsAhead: readsAhead)
}

private func read(_ reader: DiscRangeReader, at offset: Int64, count: Int) -> [UInt8] {
    _ = reader.seek(offset: offset, whence: SEEK_SET)
    var out = [UInt8](repeating: 0, count: count)
    var filled = 0
    out.withUnsafeMutableBufferPointer { buffer in
        while filled < count {
            let n = reader.read(buffer.baseAddress! + filled, size: Int32(count - filled))
            if n <= 0 { break }
            filled += Int(n)
        }
    }
    return Array(out.prefix(filled))
}

@Suite(.serialized)
struct DiscRangeReaderTests {
    @Test func allPlaybackRoutesUseOneDiskBudget() {
        for limit in PlaybackCacheLimit.allCases {
            for remoteDisc in [true, false] {
                var options = LoadOptions()
                limit.apply(to: &options, remoteDisc: remoteDisc)
                let reader = remoteDisc ? limit.discReadBytes : 0
                #expect(options.softwarePacketCacheStorage == .disk)
                #expect(options.sessionCacheByteBudget == limit.rawValue * 1024 * 1024 - reader)
                #expect(options.sessionCacheHardLimitBytes == options.sessionCacheByteBudget)
                #expect(options.forwardBufferSegments == nil)
                #expect(reader % RemoteDiscSource.blockSize == 0)
            }
        }
    }

    @Test func discCacheUsesItsShareAndKeepsRecentBlocks() throws {
        let suite = "DiscCacheTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        StubProtocol.reset()
        let config = RemoteDiscSource.defaultConfiguration()
        config.protocolClasses = [StubProtocol.self]
        #expect(PlaybackCacheLimit.current(in: defaults) == .mb512)
        defaults.set(1024, forKey: "disc.readCacheMB")
        #expect(PlaybackCacheLimit.current(in: defaults) == .gb1)
        defaults.set(-1, forKey: PlaybackCacheLimit.defaultsKey)
        #expect(PlaybackCacheLimit.current(in: defaults) == .mb512)
        let source = try RemoteDiscSource(url: originURL, headers: [:], configuration: config)
        defer { source.release() }
        source.setCacheLimit(.mb512)
        let block = Int64(RemoteDiscSource.blockSize)
        let count = 128 * 1024 * 1024 / block
        // 每个块只写一个字节，验证磁盘容量边界和淘汰顺序。
        for index in 0..<count { source.store(Data([1]), at: index * block) }
        #expect(source.cacheFileSize > 127 * 1024 * 1024)
        #expect(source.cached(at: 0) != nil)
        source.store(Data([2]), at: count * block)
        #expect(source.cached(at: block) == nil)
        #expect(source.cached(at: 0) != nil)

        source.setCacheLimit(.mb96)
        source.setMenuActive(true)
        source.store(Data([3]), at: (count + 1) * block)
        #expect(source.cacheFileSize <= 24 * 1024 * 1024)
        #expect(source.cached(at: 2 * block) != nil)
        #expect(source.cached(at: (count - 400) * block) == nil)
        #expect(source.cached(at: count * block) == Data([2]))
        source.setCacheLimit(.gb1)
        for index in (count + 2)..<(count + 402) { source.store(Data([4]), at: index * block) }
        #expect(source.cached(at: count * block) == Data([2]))
    }

    @Test func temporaryDiscFileLivesUntilLastReaderCloses() throws {
        StubProtocol.reset()
        let main = try makeReader()
        let source = main.source
        let other = try #require(main.makeIndependentReader() as? DiscRangeReader)
        #expect(source.cacheFileSize == 3 * RemoteDiscSource.blockSize)
        main.close()
        #expect(read(other, at: 100, count: 12) == (100..<112).map(byte(at:)))
        #expect(source.stats.requests == 1)
        other.close()
        #expect(source.cacheFileSize == 0)
    }

    @Test func openingRequestIncludesDiscSignaturesAndUDFAnchor() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        for offset in [16 * 2048, 256 * 2048] {
            #expect(read(reader, at: Int64(offset), count: 2048) == (offset..<(offset + 2048)).map(byte(at:)))
        }
        #expect(StubProtocol.counts().edge == 1)
    }

    @Test func menuTakesNetworkPriorityAndReturnsItToTheFeature() async throws {
        StubProtocol.reset()
        let feature = try makeReader(readsAhead: true)
        let source = feature.source
        source.retain()
        let menu = DiscRangeReader(source: source)
        defer { menu.close(); feature.close() }
        source.setMenuActive(true)
        let pending = Task.detached { read(feature, at: 1_000_000, count: 16) }
        #expect(read(menu, at: 2_500_000, count: 16) == (2_500_000..<2_500_016).map(byte(at:)))
        #expect(source.stats.requests == 2)
        source.setMenuActive(false)
        #expect(await pending.value == (1_000_000..<1_000_016).map(byte(at:)))
        #expect(source.stats.requests == 3)
    }

    @Test func parkedFeatureCanUseNewlyCachedBlocksWhileMenuHasNetworkPriority() throws {
        StubProtocol.reset()
        let feature = try makeReader(readsAhead: true)
        let source = feature.source
        source.setMenuActive(true)
        defer { source.setMenuActive(false); feature.close() }
        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let bytes = read(feature, at: 1_048_576, count: 16)
            #expect(bytes == Array(repeating: 42, count: 16))
            ready.signal()
        }
        #expect(ready.wait(timeout: .now() + .milliseconds(50)) == .timedOut)
        source.store(Data(repeating: 42, count: 16), at: 1_048_576)
        #expect(ready.wait(timeout: .now() + 1) == .success)
        #expect(source.menuHasPriority)
        #expect(StubProtocol.counts().edge == 1)
    }

    @Test func menuRequestsNextPacketOnlyAfterItsBlocksAreReady() async throws {
        StubProtocol.reset()
        let menu = try makeReader()
        defer { menu.close() }
        let block = RemoteDiscSource.blockSize
        // 先读第一包，再收到播放列表通知。下一包跨入还在预读的块。
        #expect(read(menu, at: Int64(3 * block), count: 61_440).count == 61_440)
        menu.beginMenuVideo()
        #expect(read(menu, at: Int64(3 * block + 61_440), count: 61_440).count == 61_440)
        let boundary = Int64(4 * block)
        _ = menu.seek(offset: boundary - 2048, whence: SEEK_SET)
        let ready = await withCheckedContinuation { continuation in
            menu.scheduleMenuRead(size: 61_440) {
                continuation.resume(returning: menu.source.cached(at: boundary) != nil)
            }
        }
        #expect(ready)
        #expect(read(menu, at: boundary, count: 16) == (Int(boundary)..<Int(boundary)+16).map(byte(at:)))
        // 首块到达就会放行，整段下载完才计入请求数。
        for _ in 0..<200 where menu.source.stats.requests < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(menu.source.stats.requests == 3)
    }

    @Test func menuLoopPrefetchesFirstGapWhilePlayingCachedOpening() async throws {
        StubProtocol.reset()
        let menu = try makeReader()
        defer { menu.close() }
        let block = RemoteDiscSource.blockSize
        // 上轮已读到片尾。片头两块还在，先播缓存时就该开始补第三块。
        #expect(read(menu, at: Int64(11 * block), count: 16).count == 16)
        menu.source.store(Data(repeating: 42, count: 2 * block), at: Int64(4 * block))
        menu.beginMenuVideo()
        // 切段后先读目录，不能把目录后的数据当成视频预读。
        #expect(read(menu, at: 0, count: 2048).count == 2048)
        #expect(read(menu, at: Int64(4 * block + 61_440), count: 61_440).first == 42)
        for _ in 0..<200 where menu.source.stats.requests < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(StubProtocol.offsets == [0, 11 * block, 6 * block])
        #expect(menu.source.cached(at: Int64(6 * block), length: 1) == Data([byte(at: 6 * block)]))
    }

    /// 预读一次下 4 MB。慢网下等它整段完成，菜单视频会每隔几兆断供一两秒。
    @Test func menuVideoContinuesBeforeWholePrefetchFinishes() async throws {
        StubProtocol.reset()
        let menu = try makeReader()
        defer { menu.close() }
        let block = RemoteDiscSource.blockSize
        #expect(read(menu, at: Int64(3 * block), count: 16).count == 16)
        #expect(read(menu, at: Int64(4 * block), count: 16).count == 16)
        // 预读从第 8 块开始，只送到第一块就停住，2 秒后才断开重连。
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        StubProtocol.interruptAfter = (block, resume)
        menu.beginMenuVideo()
        #expect(read(menu, at: Int64(8 * block - 61_440), count: 61_440).count == 61_440)
        let start = ContinuousClock.now
        let ready = await withCheckedContinuation { continuation in
            menu.scheduleMenuRead(size: 61_440) {
                continuation.resume(returning: menu.source.cached(at: Int64(8 * block)) != nil)
            }
        }
        #expect(ready)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func cacheEvictionSparesMenuOpening() {
        let cache = DiscBlockCache()
        defer { cache.close() }
        let size = Int64(RemoteDiscSource.blockSize)
        for i in 0..<12 as Range<Int64> {
            cache.store(Data(repeating: UInt8(i), count: Int(size)), at: i * size, limit: 4, keepHead: 0, keep: size..<(3 * size))
        }
        #expect((0..<12).filter { cache.contains($0 * size) } == [1, 2, 10, 11])
        #expect(cache.read(at: size, length: 1) == Data([1]))
    }

    @Test func smallMenuCacheEvictsPlayedBlocksBeforeUpcomingVideo() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let source = reader.source
        source.setCacheLimit(.mb96)
        source.setMenuActive(true)
        let block = Int64(RemoteDiscSource.blockSize)
        // 24 MB 读盘额度，4 MB 目录、6 MB 片头，余下 14 MB 用于滚动播放。
        for i in 0..<96 as Range<Int64> { source.store(Data([1]), at: i * block) }
        _ = source.prepareMenuVideo(at: 16 * block + 61_440)
        // 读过的块更新了使用时间，未播的第 48 块反而最旧。
        for i in 40..<48 as Range<Int64> { _ = source.cached(at: i * block) }
        let end = source.menuPrefetchEnd(at: 48 * block, next: 80 * block)
        #expect(end == 96 * block)
        source.store(Data([2]), at: 96 * block)
        #expect(source.cached(at: 40 * block) == nil)
        #expect(source.cached(at: 48 * block) == Data([1]))
        #expect(source.cached(at: 16 * block) == Data([1]))
        #expect(source.cacheFileSize <= 24 << 20)
    }

    @Test func readingMenuArtworkKeepsVideoPrefetch() throws {
        StubProtocol.reset()
        let menu = try makeReader()
        defer { menu.close() }
        let block = RemoteDiscSource.blockSize
        #expect(read(menu, at: Int64(4 * block), count: 16).count == 16)
        #expect(read(menu, at: Int64(5 * block), count: 16).count == 16)
        let resume = DispatchSemaphore(value: 0)
        StubProtocol.interruptAfter = (1000, resume)
        menu.beginMenuVideo()
        #expect(read(menu, at: Int64(6 * block), count: 61_440).count == 61_440)
        for _ in 0..<200 where !StubProtocol.offsets.contains(9 * block) { Thread.sleep(forTimeInterval: 0.005) }
        try #require(StubProtocol.offsets.contains(9 * block))
        #expect(read(menu, at: Int64(3 * block), count: 16) == (3 * block..<3 * block + 16).map(byte(at:)))
        resume.signal()
        #expect(read(menu, at: Int64(9 * block), count: 16) == (9 * block..<9 * block + 16).map(byte(at:)))
        // 预读被取消时，这一块会从头再请求一次。
        #expect(StubProtocol.offsets.filter { $0 == 9 * block }.count == 1)
    }

    @Test func probeReusesClipInfoAcrossBlocksOnlyOnce() throws {
        StubProtocol.reset()
        let main = try makeReader()
        defer { main.close() }
        let source = main.source
        source.retain()
        let probe = DiscRangeReader(source: source, probing: true)
        defer { probe.close() }
        let start = RemoteDiscSource.blockSize - 8
        let clip = Array("HDMV0300".utf8) + Array(repeating: UInt8(1), count: 64)
        source.store(Data(repeating: 0, count: start) + Data(clip), at: 0)
        for _ in 0..<2 {
            #expect(read(probe, at: Int64(start), count: clip.count) == clip)
            #expect(probe.clipInfo == clip)
        }
        #expect(source.stats.requests == 1)
    }

    @Test func probeStopsAtSequentialLimitButKeepsScatteredReads() throws {
        StubProtocol.reset()
        let main = try makeReader()
        defer { main.close() }
        main.source.retain()
        let probe = DiscRangeReader(source: main.source, probing: true, probeLimit: 4096)
        defer { probe.close() }
        for offset in [0, 100_000, 200_000, 300_000] as [Int64] {
            #expect(read(probe, at: offset, count: 2048).count == 2048)
        }
        #expect(!probe.reachedProbeLimit)
        // 内核会在每次读取前重复定位到当前位置，仍要累计。
        #expect(read(probe, at: 302_048, count: 2048).count == 2048)
        #expect(read(probe, at: 304_096, count: 2048).isEmpty)
        #expect(probe.reachedProbeLimit)
        // 到量后跳到片尾读时长仍然可用。
        #expect(read(probe, at: 500_000, count: 2048).count == 2048)
        #expect(read(main, at: 304_096, count: 2048).count == 2048)
    }

    @Test func largerProbeReusesBlocksAndHonorsPartialFinalRead() throws {
        StubProtocol.reset()
        let main = try makeReader()
        defer { main.close() }
        let start: Int64 = 1 << 20
        for budget: Int64 in [4096, 8192, 16384] {
            main.source.retain()
            let reader = DiscRangeReader(source: main.source, probing: true, probeLimit: budget)
            defer { reader.close() }
            #expect(read(reader, at: start, count: 3000).count == 3000)
            #expect(read(reader, at: start + 3000, count: Int(budget)).count == Int(budget) - 3000)
            #expect(reader.reachedProbeLimit)
        }
        // 一次盘头和一次正片下载。增大探测量仍在同一缓存块内。
        #expect(main.source.stats.requests == 2)
    }

    @Test func scatteredReadsResolveRedirectOnce() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        for offset in [0, 900_000, 32_768, 2_000_000, 524_288, 3_000_000] as [Int64] {
            #expect(read(reader, at: offset, count: 2048).count == 2048)
        }
        #expect(StubProtocol.counts().origin == 1)
    }

    @Test func readsAcrossBlocksAndStopsAtEnd() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let start = Int64(RemoteDiscSource.blockSize - 100)
        let middle = read(reader, at: start, count: 1000)
        #expect(middle == (Int(start)..<Int(start) + 1000).map(byte(at:)))
        let tail = read(reader, at: Int64(totalBytes - 10), count: 100)
        #expect(tail == ((totalBytes - 10)..<totalBytes).map(byte(at:)))
        #expect(reader.seek(offset: 0, whence: 65536) == Int64(totalBytes))
        #expect(reader.seek(offset: .max, whence: SEEK_CUR) == -1)
        #expect(reader.seek(offset: .max, whence: SEEK_END) == -1)
        #expect(reader.seek(offset: 0, whence: SEEK_CUR) == Int64(totalBytes))
    }

    @Test func readingAheadKeepsDataIntactAndDownloadsOnce() throws {
        StubProtocol.reset()
        let reader = try makeReader(readsAhead: true)
        defer { reader.close() }
        #expect(read(reader, at: 0, count: totalBytes) == (0..<totalBytes).map(byte(at:)))
        #expect(reader.source.stats.bytes == Int64(totalBytes))
        // 跳走再跳回，以及取消之后都能继续读。
        #expect(read(reader, at: 2_000_000, count: 3000) == (2_000_000..<2_003_000).map(byte(at:)))
        reader.cancel()
        #expect(read(reader, at: 100, count: 3000) == (100..<3100).map(byte(at:)))
    }

    @Test func seekingAwayAbandonsReadAhead() throws {
        StubProtocol.reset()
        let reader = try makeReader(readsAhead: true)
        #expect(read(reader, at: 800_000, count: 300_000).count == 300_000)
        #expect(read(reader, at: 2_900_000, count: 3000) == (2_900_000..<2_903_000).map(byte(at:)))
        #expect(read(reader, at: 1_400_000, count: 3000) == (1_400_000..<1_403_000).map(byte(at:)))
        reader.close()
    }

    @Test func cappedResponsesStillFillUnalignedDiscReads() throws {
        StubProtocol.reset()
        StubProtocol.responseLimit = 96 * 1024
        let reader = try makeReader()
        defer { reader.close() }
        let start = 1_000_000
        let result = read(reader, at: Int64(start), count: 160_000)
        #expect(result.count == 160_000)
        #expect(result.elementsEqual((start..<(start + 160_000)).lazy.map(byte(at:))))
    }

    @Test func shortResponsesDeliverEachCompleteBlockWithoutWaitingForWindow() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let block = RemoteDiscSource.blockSize
        let start = Int64(4 * block)
        StubProtocol.responseLimit = 96 * 1024
        let source = reader.source
        let data = source.fetch(offset: start, length: 3 * block + 13, isCancelled: { false },
                                onTask: { _ in }, onBlock: { offset, bytes in
            // 第三次短响应已够拼出首块，此时还没有请求第四段。
            if offset == start { #expect(StubProtocol.offsets.count == 4) }
            source.store(bytes, at: offset)
        })
        let bytes = try #require(data)
        for i in 0..<3 {
            #expect(source.cached(at: start + Int64(i * block)) == bytes.subdata(in: i * block..<(i + 1) * block))
        }
        #expect(source.cached(at: start + Int64(3 * block)) == nil)
    }

    @Test func interruptedWindowKeepsCompleteBlocksAndResumesAtExactByte() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let block = RemoteDiscSource.blockSize
        let source = reader.source
        let start = 4 * block
        let received = DispatchSemaphore(value: 0)
        StubProtocol.interruptAfter = (block + 13, received)
        let bytes = source.fetch(offset: Int64(start), length: 2 * block, isCancelled: { false },
                                 onTask: { _ in }, onBlock: { source.store($1, at: $0); received.signal() })
        #expect(StubProtocol.offsets == [0, start, start + block + 13])
        #expect(source.cached(at: Int64(start))?.count == block)
        #expect(bytes?.elementsEqual((start..<(start + 2 * block)).lazy.map(byte(at:))) == true)
    }

    @Test func transientOutageSurvivesMoreThanThreeFailures() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        StubProtocol.failureStatus = 503
        StubProtocol.edgeFailuresLeft = 4
        #expect(read(reader, at: 1_000_000, count: 16) == (1_000_000..<1_000_016).map(byte(at:)))
        #expect(StubProtocol.counts().origin == 1)
    }

    @Test func invalidRangeFailsImmediately() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        StubProtocol.failureStatus = 416
        StubProtocol.edgeFailuresLeft = 1
        #expect(read(reader, at: 1_000_000, count: 16).isEmpty)
        #expect(StubProtocol.counts().edge == 2)
    }

    @Test func cancelInterruptsRetryBackoff() async throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        StubProtocol.failureStatus = 429
        StubProtocol.edgeFailuresLeft = 100
        let pending = Task.detached { read(reader, at: 1_000_000, count: 16) }
        for _ in 0..<200 where StubProtocol.counts().edge < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let start = ContinuousClock.now
        reader.cancel()
        #expect(await pending.value.isEmpty)
        #expect(start.duration(to: .now) < .milliseconds(250))
        StubProtocol.edgeFailuresLeft = 0
        #expect(read(reader, at: 1_000_000, count: 16).count == 16)
    }

    @Test func expiredEdgeLinkIsResolvedAgain() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        StubProtocol.edgeFailuresLeft = 1
        #expect(read(reader, at: 1_000_000, count: 512).count == 512)
        #expect(StubProtocol.counts().origin == 2)
    }

    @Test(arguments: [false, true])
    func concurrentExpiredRangesShareOneRefresh(rejected: Bool) async throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let source = reader.source
        StubProtocol.redirectURL = URL(string: "https://edge.test/new")!
        if rejected { StubProtocol.edgeFailuresLeft = 100 }
        // 三路预读都取到旧直链后再放行，确保测试不依赖请求先后顺序。
        let offsets = [1_000_000, 1_500_000, 2_000_000]
        let started = DispatchGroup()
        for _ in offsets { started.enter() }
        let tasks = offsets.map { offset in
            Task.detached {
                source.fetch(offset: Int64(offset), length: 512, isCancelled: { false }, onTask: { task in
                    if task.originalRequest?.url == edgeURL {
                        started.leave()
                        _ = started.wait(timeout: .now() + 2)
                    }
                })
            }
        }
        for (offset, task) in zip(offsets, tasks) {
            let result = await task.value
            if rejected { #expect(result == nil) }
            else { #expect(result == Data((offset..<(offset + 512)).map(byte(at:)))) }
        }
        #expect(StubProtocol.counts().origin == 2)
        #expect(StubProtocol.counts().edge == (rejected ? 5 : 7))
    }

    @Test func cancelledLinkRefreshAllowsNextReaderToTakeOver() async throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let source = reader.source
        StubProtocol.redirectURL = URL(string: "https://edge.test/new")!
        let cancelled = Task.detached {
            source.fetch(offset: 1_000_000, length: 512, isCancelled: { Task.isCancelled }, onTask: { task in
                if task.originalRequest?.url == originURL {
                    withUnsafeCurrentTask { $0?.cancel() }
                    task.cancel()
                }
            })
        }
        #expect(await cancelled.value == nil)
        #expect(read(reader, at: 1_000_000, count: 16) == (1_000_000..<1_000_016).map(byte(at:)))
    }

    @Test func independentReaderSharesCache() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        #expect(read(reader, at: 900_000, count: 4096).count == 4096)
        let before = StubProtocol.counts()
        let other = try #require(reader.makeIndependentReader() as? DiscRangeReader)
        #expect(read(other, at: 900_000, count: 4096).count == 4096)
        #expect(StubProtocol.counts().edge == before.edge)
        reader.close()
        // 第一个读取器关闭后，另一个仍能继续读。
        #expect(read(other, at: 2_500_000, count: 512).count == 512)
        other.close()
    }

    @Test func auxiliaryReadWaitsForVideoBlockWithoutDownloadingItTwice() async throws {
        StubProtocol.reset()
        let main = try makeReader()
        defer { main.close() }
        let source = main.source
        let side = DiscRangeReader(source: source, yieldsToVideo: true)
        source.retain()
        defer { side.close() }
        source.noteVideoRequest()
        let pending = Task.detached { read(side, at: 1_048_576, count: 16) }
        try await Task.sleep(for: .milliseconds(50))
        source.store(Data(repeating: 42, count: 16), at: 1_048_576)
        #expect(await pending.value == Array(repeating: 42, count: 16))
        #expect(source.stats.requests == 1)
    }

    @Test func cancelDoesNotBreakLaterReads() throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        reader.cancel()
        #expect(read(reader, at: 1_500_000, count: 512).count == 512)
    }

    @Test func refusesOriginWithoutRangeSupport() {
        StubProtocol.reset()
        StubProtocol.ignoresRange = true
        #expect(throws: DiscRangeError.self) { _ = try makeReader() }
    }

    @Test @MainActor func stopWhileOpeningDiscDoesNotResumeObsoleteLoad() async throws {
        StubProtocol.reset()
        let reader = try makeReader()
        defer { reader.close() }
        let player = try NativePlayerEngine()
        defer { player.stop() }
        let gate = AsyncStream<Void>.makeStream()
        let opening = Task<RemoteDiscSource?, Never> {
            for await _ in gate.stream {}
            reader.source.retain()
            return reader.source
        }
        let store = DiscPrewarmStore.shared
        store.store(opening, for: originURL)
        store.markReady(opening)
        let loading = Task { try await player.load(url: originURL) }
        for _ in 0..<100 where store.isReady(originURL) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!store.isReady(originURL))
        player.stop()
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) { try await loading.value }
        #expect(player.state == .idle)
        let retained = player.shareDiscSource()
        retained?.release()
        #expect(retained == nil)
    }

    @Test func prewarmStoreHandsSourceOverOnce() async throws {
        StubProtocol.reset()
        let config = RemoteDiscSource.defaultConfiguration()
        config.protocolClasses = [StubProtocol.self]
        let source = try RemoteDiscSource(url: originURL, headers: [:], configuration: config)
        let store = DiscPrewarmStore()
        let opening = Task<RemoteDiscSource?, Never> { source }
        store.store(opening, for: originURL)
        #expect(!store.isReady(originURL))
        store.markReady(opening)
        #expect(store.isReady(originURL))
        #expect(store.take(edgeURL) == nil)
        let taken = try #require(store.take(originURL))
        #expect(store.take(originURL) == nil)
        #expect(!store.isReady(originURL))
        let disc = try #require(await taken.value)
        #expect(disc === source)
        disc.release()
    }

    @Test func playbackTakesOverUnfinishedDiscOpen() {
        let store = DiscPrewarmStore()
        let opening = Task<RemoteDiscSource?, Never> { nil }
        store.store(opening, for: originURL)
        #expect(!store.isReady(originURL))
        #expect(store.take(originURL) == opening)
        let next = Task<RemoteDiscSource?, Never> { nil }
        store.store(next, for: edgeURL)
        store.markReady(opening)
        #expect(!store.isReady(edgeURL))
        #expect(store.take(edgeURL) == next)
    }

    @Test func parsesContentRange() {
        #expect(RemoteDiscSource.totalSize(fromContentRange: "bytes 0-0/65068924928") == 65_068_924_928)
        #expect(RemoteDiscSource.totalSize(fromContentRange: "bytes 0-0/*") == nil)
        #expect(RemoteDiscSource.startOffset(fromContentRange: "bytes 100-200/300") == 100)
        #expect(RemoteDiscSource.startOffset(fromContentRange: "invalid-range 100/300") == nil)
        #expect(DiscRangeReader.handles(URL(string: "https://a/stream.ISO?x=1")!))
        #expect(!DiscRangeReader.handles(URL(string: "https://a/stream.mkv")!))
    }
}
