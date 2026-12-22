import AetherEngine
import Foundation
import Synchronization

enum DiscRangeError: Error {
    case unavailable
}

/// 每个远程原盘的共享读取缓存上限，单位为 MB。只保留实际读取的数据。
public enum DiscCacheLimit: Int, CaseIterable, Sendable {
    case mb96 = 96, mb128 = 128, mb256 = 256, mb512 = 512, gb1 = 1024, gb2 = 2048

    public static let defaultsKey = "disc.readCacheMB"
    public static let defaultLimit = DiscCacheLimit.mb512

    static func current(in defaults: UserDefaults) -> DiscCacheLimit {
        DiscCacheLimit(rawValue: defaults.integer(forKey: defaultsKey)) ?? defaultLimit
    }
}

/// 原盘的读取方式和视频解码方式分开选。线路慢时保留直接定位，4K 不必交给 CPU 逐帧解码。
enum DiscVideoRoute: Sendable {
    case native, accelerated, software

    init(fastNative: Bool, width: Int32, height: Int32) {
        if fastNative { self = .native }
        else if width >= 3840 || height >= 2160 { self = .accelerated }
        else { self = .software }
    }
}

/// 远程 ISO 的共享字节源。
///
/// 引擎自带的读取器每段都请求原地址，重新走一遍跳转；网盘 CDN 每次还会分到不同节点，连接也复用不上。
/// 打开 ISO 要读很多分散的小块，这些开销会把起播拖到一分钟。这里只解析一次跳转，之后直连同一节点，
/// 块缓存由主读取器和字幕等独立读取器共用。
final class RemoteDiscSource: @unchecked Sendable {
    static let blockSize = 256 * 1024
    private static let maxAttempts = 3

    struct Response {
        var status: Int
        var contentRange: String?
        var body: Data
        var finalURL: URL?
    }

    struct Stats {
        var requests = 0
        var resolves = 0
        var bytes: Int64 = 0
        var cacheHits = 0
    }

    private struct Block {
        var data: Data
        var lastUsed: UInt64
    }

    let totalSize: Int64
    private let originURL: URL
    private let headers: [String: String]
    private let session: URLSession
    private let defaults: UserDefaults
    private let lock = NSCondition()
    private var menuActive = false
    private var lastVideoRequest: ContinuousClock.Instant?
    private var resolvedURL: URL
    private var blocks: [Int64: Block] = [:]
    private var useCounter: UInt64 = 0
    private var readerCount = 1
    private var statistics = Stats()
    private var route: DiscVideoRoute?
    private var isSD = false
    private var scrubIndex: DiscScrubIndex?

    /// 同步等待网络，不要在主线程调用。
    init(url: URL, headers: [String: String], configuration: URLSessionConfiguration? = nil,
         defaults: UserDefaults = .standard) throws {
        self.defaults = defaults
        let config = configuration ?? Self.defaultConfiguration()
        session = URLSession(configuration: config)
        originURL = url
        self.headers = headers
        // 首次请求同时拿到第 16 扇区的光盘标识和第 256 扇区的 UDF 锚点。
        let headSize = 3 * Self.blockSize
        guard let response = Self.send(session: session, url: url, headers: headers, offset: 0, length: headSize, onTask: { _ in }),
              response.status == 206,
              let total = Self.totalSize(fromContentRange: response.contentRange),
              total > 0,
              let finalURL = response.finalURL else {
            session.invalidateAndCancel()
            throw DiscRangeError.unavailable
        }
        totalSize = total
        resolvedURL = finalURL
        statistics.requests = 1
        statistics.resolves = 1
        statistics.bytes = Int64(response.body.count)
        if Self.startOffset(fromContentRange: response.contentRange) == 0,
           response.body.count == min(Int64(headSize), total) {
            store(response.body, at: 0)
        }
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 4
        return config
    }

    var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return statistics
    }

    var videoRoute: DiscVideoRoute? {
        lock.lock(); defer { lock.unlock() }
        return route
    }

    var isStandardDefinition: Bool {
        lock.lock(); defer { lock.unlock() }
        return isSD
    }

    func scrubLanding(at target: Double, title: TitleInfo) -> Double? {
        guard title.clips.count == 1, let clip = title.clips.first, clip.stcID == 0 else { return nil }
        lock.lock(); let index = scrubIndex; lock.unlock()
        return index?.landing(at: target, start: Double(clip.inTicks) / 45_000, duration: clip.durationSeconds)
    }

    /// 读取光盘结构和流信息，结果留在块缓存里，正式打开时不用再下载。会阻塞，不要在主线程调用。
    @discardableResult
    func probe() -> Bool {
        retain()
        let reader = DiscRangeReader(source: self, probing: true)
        defer { reader.close() }
        guard let info = try? AetherEngine.probe(source: .custom(reader)) else { return false }
        // 蓝光的分段缓存可直接交给系统硬解。线路不足以支撑预读时仍直接读盘，避免起播和冷跳转长时间等待。
        let bluray = info.discTitles.contains { $0.playlist != nil }
        let supported = bluray && info.videoHeight >= 720 && ["h264", "hevc"].contains(info.videoCodecName ?? "")
        let fast = (info.isDolbyVision || supported) && isFastEnough(duration: info.durationSeconds)
        let selected = DiscVideoRoute(fastNative: fast, width: info.videoWidth, height: info.videoHeight)
        let index = selected == .accelerated ? DiscScrubIndex(reader.clipInfo) : nil
        lock.lock()
        route = selected
        isSD = (1...720).contains(info.videoWidth) && (1...576).contains(info.videoHeight)
        scrubIndex = index
        lock.unlock()
        return true
    }

    /// 硬件路径要从分段开头下载，AVPlayer 还要另囤几秒。实测线速到码率的两倍才不卡，
    /// 不够时跳转要等十几秒，之后还会断断续续。
    static let requiredHeadroom = 2.0
    private static let sampleSize = 4 * 1024 * 1024

    /// 按整张盘的平均码率估算需要的线速，再用两个连接实测，和播放时的读法一致。
    private func isFastEnough(duration: Double) -> Bool {
        guard duration > 0 else { return false }
        let required = Double(totalSize) / duration * Self.requiredHeadroom
        let offset = Self.blockStart(of: totalSize / 3)
        // 播放时提前下载，延迟不影响速度；采样块小，不扣掉延迟会把快线路误判成慢的。
        let latencyStart = ContinuousClock.now
        guard fetch(offset: offset, length: Self.blockSize, isCancelled: { false }, onTask: { _ in }) != nil else { return false }
        let latency = latencyStart.duration(to: .now) / .seconds(1)
        // 新连接要几轮才能跑满，接近要求时多测两次；差得远就不再耽误起播。
        for round in 0..<3 {
            let start = offset + Int64(round * 2 * Self.sampleSize)
            guard start + Int64(2 * Self.sampleSize) <= totalSize else { return true }
            let began = ContinuousClock.now
            let received = Mutex(0)
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                let data = fetch(offset: start + Int64(index * Self.sampleSize), length: Self.sampleSize,
                                 isCancelled: { false }, onTask: { _ in })
                received.withLock { $0 += data?.count ?? 0 }
            }
            let elapsed = began.duration(to: .now) / .seconds(1)
            // 延迟只测了一次，有抖动，最多扣掉一半。
            let speed = Double(received.withLock { $0 }) / max(elapsed - latency, elapsed / 2)
            if speed >= required { return true }
            if speed < required / 2 { return false }
        }
        return false
    }

    func retain() {
        lock.lock(); readerCount += 1; lock.unlock()
    }

    func release() {
        lock.lock()
        readerCount -= 1
        let isLast = readerCount == 0
        lock.unlock()
        if isLast { session.invalidateAndCancel() }
    }

    /// 正片暂停后内核仍会继续填充缓存，菜单关闭前把网络让给菜单视频。
    func setMenuActive(_ active: Bool) {
        lock.lock()
        menuActive = active
        if !active { lock.broadcast() }
        lock.unlock()
    }

    func waitForMenu(cancelled: () -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        while menuActive {
            if cancelled() { return false }
            _ = lock.wait(until: Date().addingTimeInterval(0.1))
        }
        return !cancelled()
    }

    var menuHasPriority: Bool {
        lock.lock(); defer { lock.unlock() }
        return menuActive
    }

    func noteVideoRequest() {
        lock.lock(); defer { lock.unlock() }
        lastVideoRequest = .now
    }

    /// 4K 原盘的一条字幕回查可能从跳转点之前 15 秒开始，重复拉取上百 MB。
    /// 正片连续下载时先等共享缓存；等不到也只取一小块，暂停或缓存充足时照常读。
    func waitForVideo(at offset: Int64, cancelled: () -> Bool) -> Bool {
        let start = Self.blockStart(of: offset)
        let deadline = ContinuousClock.now + .seconds(1.5)
        lock.lock(); defer { lock.unlock() }
        while blocks[start] == nil, let lastVideoRequest, lastVideoRequest.duration(to: .now) < .seconds(1) {
            if cancelled() || ContinuousClock.now >= deadline { return true }
            _ = lock.wait(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    /// `offset` 所在块的缓存内容，以及它在块内的位置。
    func cached(at offset: Int64) -> (data: Data, offset: Int)? {
        let start = Self.blockStart(of: offset)
        lock.lock(); defer { lock.unlock() }
        guard var block = blocks[start] else { return nil }
        let inner = Int(offset - start)
        guard inner < block.data.count else { return nil }
        useCounter += 1
        block.lastUsed = useCounter
        blocks[start] = block
        statistics.cacheHits += 1
        return (block.data, inner)
    }

    /// `start` 必须按块对齐。
    func store(_ data: Data, at start: Int64) {
        // 播放中调整上限，下一次写入就按新容量淘汰旧块。
        let maxCachedBlocks = DiscCacheLimit.current(in: defaults).rawValue * 1024 * 1024 / Self.blockSize
        lock.lock(); defer { lock.broadcast(); lock.unlock() }
        var cursor = data.startIndex
        var blockOffset = start
        while cursor < data.endIndex {
            let end = min(cursor + Self.blockSize, data.endIndex)
            useCounter += 1
            blocks[blockOffset] = Block(data: Data(data[cursor..<end]), lastUsed: useCounter)
            cursor = end
            blockOffset += Int64(Self.blockSize)
        }
        guard blocks.count > maxCachedBlocks else { return }
        let overflow = blocks.count - maxCachedBlocks
        // 保留盘头的目录，菜单翻页回查时不用打断正在进行的视频预读。
        let keepHead = menuActive ? Int64(DiscRangeReader.maxWindow) : 0
        let oldest = blocks.lazy.filter { $0.key >= keepHead }.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(overflow)
        for (key, _) in oldest { blocks[key] = nil }
    }

    /// 读取失败时重新解析原地址，覆盖直链过期和节点故障。
    func fetch(offset: Int64, length: Int, isCancelled: () -> Bool,
               onTask: @Sendable @escaping (URLSessionTask) -> Void) -> Data? {
        for attempt in 0..<Self.maxAttempts {
            if isCancelled() { return nil }
            lock.lock()
            let url = resolvedURL
            statistics.requests += 1
            lock.unlock()
            if let response = Self.send(session: session, url: url, headers: headers, offset: offset,
                                        length: length, onTask: onTask),
               response.status == 206,
               Self.startOffset(fromContentRange: response.contentRange) == offset,
               !response.body.isEmpty {
                lock.lock(); statistics.bytes += Int64(response.body.count); lock.unlock()
                return response.body
            }
            if isCancelled() { return nil }
            if attempt > 0 { Thread.sleep(forTimeInterval: Double(attempt) * 0.3) }
            refreshResolvedURL(onTask: onTask)
        }
        return nil
    }

    private func refreshResolvedURL(onTask: @Sendable @escaping (URLSessionTask) -> Void) {
        guard let response = Self.send(session: session, url: originURL, headers: headers, offset: 0,
                                       length: 1, onTask: onTask),
              response.status == 206,
              let finalURL = response.finalURL else { return }
        lock.lock()
        resolvedURL = finalURL
        statistics.resolves += 1
        statistics.requests += 1
        lock.unlock()
    }

    static func blockStart(of offset: Int64) -> Int64 {
        offset - offset % Int64(blockSize)
    }

    /// `bytes 0-0/12345` → 12345。总大小未知（`*`）时返回 nil。
    static func totalSize(fromContentRange value: String?) -> Int64? {
        guard let value, let slash = value.lastIndex(of: "/") else { return nil }
        return Int64(value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// `bytes 100-200/12345` → 100。
    static func startOffset(fromContentRange value: String?) -> Int64? {
        guard let value, let space = value.firstIndex(of: " "), let dash = value.firstIndex(of: "-") else { return nil }
        return Int64(value[value.index(after: space)..<dash])
    }

    private final class ResponseBox: @unchecked Sendable {
        var response: Response?
    }

    private static func send(session: URLSession, url: URL, headers: [String: String], offset: Int64, length: Int,
                             onTask: (URLSessionTask) -> Void) -> Response? {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let box = ResponseBox()
        let done = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                box.response = Response(status: http.statusCode,
                                        contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                                        body: data ?? Data(), finalURL: http.url)
            }
            done.signal()
        }
        onTask(task)
        task.resume()
        done.wait()
        return box.response
    }
}

/// 详情页提前打开的 ISO，点播放时由引擎接管，只保留最近一部。
final class DiscPrewarmStore: @unchecked Sendable {
    static let shared = DiscPrewarmStore()

    private struct Entry {
        var url: URL
        var opening: Task<RemoteDiscSource?, Never>
        var isReady: Bool
    }

    private let lock = NSLock()
    private var entry: Entry?

    func store(_ opening: Task<RemoteDiscSource?, Never>, for url: URL) {
        lock.lock()
        let previous = entry?.opening
        entry = Entry(url: url, opening: opening, isReady: false)
        lock.unlock()
        if let previous {
            previous.cancel()
            Task { await previous.value?.release() }
        }
    }

    func markReady(_ opening: Task<RemoteDiscSource?, Never>) {
        lock.lock(); defer { lock.unlock() }
        if entry?.opening == opening { entry?.isReady = true }
    }

    func isReady(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entry?.url == url && entry?.isReady == true
    }

    /// 连接和探测途中也能接手同一个任务，避免点击播放时再开一条连接、再测一次速。
    func take(_ url: URL) -> Task<RemoteDiscSource?, Never>? {
        lock.lock(); defer { lock.unlock() }
        guard entry?.url == url else { return nil }
        defer { entry = nil }
        return entry?.opening
    }
}

/// 给引擎用的读取游标。读取窗口的做法和引擎一致：零散读取用小窗口，连续读取迅速放大。
final class DiscRangeReader: IOReader, @unchecked Sendable {
    static let baseWindow = RemoteDiscSource.blockSize
    /// 引擎跳转时要等当前读取结束，窗口太大会拖慢跳转。4 MB 在 75 Mbps 下约 0.45 秒。
    static let maxWindow = 4 * 1024 * 1024

    let source: RemoteDiscSource
    private let lock = NSLock()
    private var position: Int64 = 0
    private var lastFetchEnd: Int64 = -1
    private var window = DiscRangeReader.baseWindow
    private let probing: Bool
    private(set) var clipInfo: [UInt8] = []
    private var clipStart: Int64?
    private var clipLength = 0

    /// 正在提前下载的一块。读取线程用完手里的数据时，它往往已经到了。
    private final class Ahead: @unchecked Sendable {
        let start: Int64
        let end: Int64
        let finished = DispatchGroup()
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        init(start: Int64, end: Int64) {
            self.start = start
            self.end = end
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        func setTask(_ task: URLSessionTask) {
            lock.lock()
            self.task = task
            let cancelled = cancelled
            lock.unlock()
            if cancelled { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = task
            lock.unlock()
            task?.cancel()
        }
    }

    /// 菜单翻页和按键处理都依赖读盘线程，视频需要多留几块余量。目录和字幕不预取。
    private var menuVideo = false
    private var maxAhead: Int { menuVideo ? 3 : 2 }
    private let readsAhead: Bool
    private let prefetches: Bool
    private let yieldsToVideo: Bool
    private var aheads: [Ahead] = []

    private let cancelLock = NSLock()
    private var cancelGeneration = 0
    private var activeTask: URLSessionTask?

    static func open(url: URL, headers: [String: String]) -> Task<RemoteDiscSource?, Never> {
        Task.detached(priority: .userInitiated) {
            guard let source = try? RemoteDiscSource(url: url, headers: headers) else { return nil }
            if !Task.isCancelled { source.probe() }
            return source
        }
    }

    static func prewarm(url: URL, headers: [String: String]) async -> Bool {
        let opening = open(url: url, headers: headers)
        DiscPrewarmStore.shared.store(opening, for: url)
        guard await opening.value?.videoRoute != nil else { return false }
        DiscPrewarmStore.shared.markReady(opening)
        return true
    }

    /// 只有地址看起来是光盘镜像时才走这条路。
    static func handles(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "iso"
    }

    init(source: RemoteDiscSource, readsAhead: Bool = false, yieldsToVideo: Bool = false, probing: Bool = false) {
        self.source = source
        self.readsAhead = readsAhead
        // DVD 定位会前后试读多次。引擎自身已有连续缓存，再并行预取反而会堵住下一次试读。
        self.prefetches = readsAhead && !source.isStandardDefinition
        self.yieldsToVideo = yieldsToVideo
        self.probing = probing
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        guard position < source.totalSize else { return 0 }
        guard let (data, offset) = cachedOrFetched() else { return -1 }
        let count = min(Int(size), data.count - offset)
        guard count > 0 else { return 0 }
        data.withUnsafeBytes { bytes in
            buffer.update(from: bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset), count: count)
        }
        // 复用探测时已读的 CLPI。文件可能跨缓存块，只拼接连续部分，不为定位额外请求。
        if probing {
            let bytes = UnsafeBufferPointer(start: buffer, count: count)
            if clipStart == nil, size <= 1_048_576, bytes.starts(with: "HDMV".utf8) {
                clipStart = position
                clipLength = Int(size)
            }
            if let clipStart, position - clipStart == clipInfo.count, clipInfo.count + count <= clipLength {
                clipInfo.append(contentsOf: bytes)
            }
        }
        position += Int64(count)
        return Int32(count)
    }

    /// 只有菜单进程开始送视频才预读，避免打开目录时为零散的小文件拉取整段数据。
    func beginMenuVideo() {
        lock.lock(); defer { lock.unlock() }
        menuVideo = !source.isStandardDefinition
    }

    /// 等下一包所需的数据到齐再通知菜单进程取视频。等待期间菜单进程仍能处理按键。
    func scheduleMenuRead(size: Int, request: @escaping @Sendable () -> Void) {
        guard lock.try() else { request(); return }
        let pending = aheads.first { $0.start - position < Int64(size) && position < $0.end }
        lock.unlock()
        if let pending {
            pending.finished.notify(queue: .global(qos: .userInitiated), execute: request)
        } else {
            request()
        }
    }

    private func cachedOrFetched() -> (data: Data, offset: Int)? {
        if let hit = source.cached(at: position) {
            fetchAhead()
            return hit
        }
        let generation = currentGeneration()
        if readsAhead && !source.waitForMenu(cancelled: { currentGeneration() != generation }) { return nil }
        let limitWindow = yieldsToVideo && source.waitForVideo(at: position) { currentGeneration() != generation }
        if yieldsToVideo {
            guard generation == currentGeneration() else { return nil }
            if let hit = source.cached(at: position) { return hit }
        }
        if let ahead = aheads.first(where: { $0.start <= position && position < $0.end }) {
            ahead.finished.wait()
            if let hit = source.cached(at: position) {
                fetchAhead()
                return hit
            }
            if currentGeneration() != generation { return nil }
        }
        // 跳到了别处，之前提前下载的内容用不上了。
        cancelAheads()
        let start = RemoteDiscSource.blockStart(of: position)
        // 4K 正片换位置后直接读 1 MB，省掉首块到下一块间的一轮等待。
        let initial = readsAhead && lastFetchEnd >= 0 && source.videoRoute == .accelerated
            ? Self.baseWindow * 4 : Self.baseWindow
        // 探测会在目录、片头和片尾之间来回跳，别为几次连续小读就等整块 4 MB。
        let maxWindow = probing ? Self.baseWindow * 4 : Self.maxWindow
        window = !limitWindow && (position == lastFetchEnd || start == lastFetchEnd)
            ? min(window * 4, maxWindow) : initial
        let length = Int(min(Int64(window), source.totalSize - start))
        if readsAhead { source.noteVideoRequest() }
        guard let data = source.fetch(offset: start, length: length,
                                      isCancelled: { [self] in currentGeneration() != generation },
                                      onTask: { [self] task in setActiveTask(task) }) else { return nil }
        source.store(data, at: start)
        lastFetchEnd = start + Int64(data.count)
        fetchAhead()
        return source.cached(at: position)
    }

    /// 连续读取时提前下载后面的数据，避免每读完一块都等一次网络往返。
    private func fetchAhead() {
        guard prefetches || menuVideo, window > Self.baseWindow else { return }
        // 只有接着上次的位置往后读才算连续，回头读缓存里的旧内容不触发。
        if readsAhead && source.menuHasPriority { return }
        // 已经下载好的缓存和并发连接分开限制，避免刚点开菜单就排满连接。
        let limit = Int64((menuVideo ? 8 : maxAhead) * Self.maxWindow)
        let remaining = lastFetchEnd - position
        guard remaining >= 0, remaining <= limit else { return }
        cancelLock.lock()
        aheads.removeAll { $0.finished.wait(timeout: .now()) == .success }
        cancelLock.unlock()
        while aheads.count < maxAhead, lastFetchEnd < source.totalSize,
              lastFetchEnd - position <= limit {
            window = min(window * 4, Self.maxWindow)
            let ahead = Ahead(start: lastFetchEnd, end: min(lastFetchEnd + Int64(window), source.totalSize))
            cancelLock.lock(); aheads.append(ahead); cancelLock.unlock()
            lastFetchEnd = ahead.end
            if readsAhead { source.noteVideoRequest() }
            source.retain()
            ahead.finished.enter()
            DispatchQueue.global(qos: .userInitiated).async { [source] in
                if let data = source.fetch(offset: ahead.start, length: Int(ahead.end - ahead.start),
                                           isCancelled: { ahead.isCancelled }, onTask: { ahead.setTask($0) }) {
                    source.store(data, at: ahead.start)
                }
                ahead.finished.leave()
                source.release()
            }
        }
    }

    private func cancelAheads() {
        cancelLock.lock()
        let pending = aheads
        aheads = []
        cancelLock.unlock()
        for ahead in pending { ahead.cancel() }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return source.totalSize } // AVSEEK_SIZE
        lock.lock(); defer { lock.unlock() }
        let target: Int64
        switch whence {
        case SEEK_SET: target = offset
        case SEEK_CUR: target = position + offset
        case SEEK_END: target = source.totalSize + offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        position = target
        return target
    }

    /// 引擎重载时会继续用同一个读取器，这里只打断当前请求，之后的读取照常进行。
    func cancel() {
        cancelLock.lock()
        cancelGeneration += 1
        let task = activeTask
        let pending = aheads
        cancelLock.unlock()
        task?.cancel()
        for ahead in pending { ahead.cancel() }
    }

    func close() {
        cancelAheads()
        #if DEBUG
        let stats = source.stats
        NSLog("ISO读取 请求 %d 解析 %d 下载 %lldMB 缓存命中 %d", stats.requests, stats.resolves,
              stats.bytes / 1_048_576, stats.cacheHits)
        #endif
        source.release()
    }

    func makeIndependentReader() -> IOReader? {
        source.retain()
        return DiscRangeReader(source: source, yieldsToVideo: source.videoRoute == .accelerated || source.isStandardDefinition)
    }

    private func currentGeneration() -> Int {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelGeneration
    }

    private func setActiveTask(_ task: URLSessionTask) {
        cancelLock.lock(); activeTask = task; cancelLock.unlock()
    }
}
