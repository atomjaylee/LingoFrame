import AetherEngine
import Foundation

enum DiscRangeError: Error {
    case unavailable
}

/// 原盘的读取方式和视频解码方式分开选。线路慢时保留直接定位，高清视频不必交给 CPU 逐帧解码。
enum DiscVideoRoute: Sendable {
    case native, accelerated, software

    init(fastNative: Bool, width: Int32, height: Int32, codec: String? = nil) {
        if fastNative { self = .native }
        else if width >= 3840 || height >= 2160 || (height >= 720 && (codec == "h264" || codec == "hevc")) { self = .accelerated }
        else { self = .software }
    }
}

/// 只累计同一响应内连续收到的数据，排除建连、跳转、等首包和两次读盘之间的时间。
struct DiscThroughput {
    private var previous: ContinuousClock.Instant?
    private var bytes = 0
    private var elapsed = Duration.zero

    mutating func received(_ count: Int, at now: ContinuousClock.Instant = .now) {
        if let previous {
            bytes += count
            elapsed += previous.duration(to: now)
        }
        previous = now
    }

    mutating func include(_ response: Self) {
        bytes += response.bytes
        elapsed += response.elapsed
    }

    /// 按两条预读连接合计。普通原盘留足跳转带宽，杜比视界优先保留原生显示路线。
    func supports(bytesPerSecond: Double, isDolbyVision: Bool) -> Bool {
        guard elapsed > .zero, bytesPerSecond > 0 else { return false }
        let seconds: Double = elapsed / Duration.seconds(1)
        let singleConnection = Double(bytes) / seconds
        let requiredHeadroom = isDolbyVision ? 2.0 : 10.0
        return singleConnection * 2 >= bytesPerSecond * requiredHeadroom
    }
}

/// 远程 ISO 的共享字节源。
///
/// 引擎自带的读取器每段都请求原地址，重新走一遍跳转；网盘 CDN 每次还会分到不同节点，连接也复用不上。
/// 打开 ISO 要读很多分散的小块，这些开销会把起播拖到一分钟。这里只解析一次跳转，之后直连同一节点，
/// 块缓存由主读取器和字幕等独立读取器共用。
final class RemoteDiscSource: @unchecked Sendable {
    static let blockSize = 256 * 1024
    static let probeBudgets: [Int64?] = [2 << 20, 4 << 20, 8 << 20, 16 << 20, nil]
    private static let retryBudget = Duration.seconds(30)

    struct Response {
        var attempts = 1
        var throughput = DiscThroughput()
        var contentRange: String?
        var body: Data
        var finalURL: URL?
    }

    struct Stats {
        var requests = 0
        var resolves = 0
        var bytes: Int64 = 0
        var cacheHits = 0
        var probeAttempts = 0
    }

    let totalSize: Int64
    private let originURL: URL
    private let headers: [String: String]
    private let session: URLSession
    // 预热时只占最小档的读盘额度，正式播放再与内核一起采用当前设置。
    private var cacheLimit = PlaybackCacheLimit.mb96
    private let lock = NSCondition()
    private var menuActive = false
    private var menuOpening: Range<Int64>?
    private var menuAhead: Range<Int64>?
    private var lastVideoRequest: ContinuousClock.Instant?
    // 同一次解析得到的直链只由一个请求刷新。即便回源后地址相同，也能区分前后两轮。
    private final class Link {
        let url: URL
        var refreshing = false
        var failed = false

        init(_ url: URL) { self.url = url }
    }
    private var link: Link
    private let cache = DiscBlockCache()
    private var readerCount = 1
    private var statistics = Stats()
    private var route: DiscVideoRoute?
    private var openingThroughput = DiscThroughput()
    private var isSD = false
    // 仅在打开任务中写入，播放器接手后只读。
    private(set) var probeBytes: Int64?
    private(set) var audioID: Int?
    private(set) var needsAudioAnchor = false
    private(set) var allowsMulticoreDecode = false
    private var preparedTarget: DiscAudioTarget?
    private var scrubIndex: DiscScrubIndex?

    /// 同步等待网络，不要在主线程调用。
    init(url: URL, headers: [String: String], configuration: URLSessionConfiguration? = nil) throws {
        let config = configuration ?? Self.defaultConfiguration()
        session = URLSession(configuration: config)
        originURL = url
        self.headers = headers
        // 首次请求同时拿到第 16 扇区的光盘标识和第 256 扇区的 UDF 锚点。
        let headSize = 3 * Self.blockSize
        guard let response = Self.send(session: session, url: url, origin: url, headers: headers, offset: 0,
                                       length: headSize, isCancelled: { Task.isCancelled }, onTask: { _ in }),
              let total = Self.totalSize(fromContentRange: response.contentRange),
              total > 0,
              let finalURL = response.finalURL else {
            session.invalidateAndCancel()
            throw DiscRangeError.unavailable
        }
        openingThroughput.include(response.throughput)
        totalSize = total
        link = Link(finalURL)
        statistics.requests = response.attempts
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
    func probe(target: DiscAudioTarget, prewarming: Bool = false) {
        if let preparedTarget, preparedTarget.title == target.title, preparedTarget.choices == target.choices { return }
        probeBytes = nil
        audioID = nil
        needsAudioAnchor = false
        var lockedID: Int?
        for budget in target.budgets(size: totalSize) {
            guard !Task.isCancelled else { return }
            retain()
            let reader = DiscRangeReader(source: self, probing: true, probeLimit: budget)
            defer { reader.close() }
            lock.lock(); statistics.probeAttempts += 1; lock.unlock()
            let result = try? AetherEngine.probe(source: .custom(reader), discTitleID: target.title)
            guard let info = result, info.videoWidth > 0, info.videoHeight > 0 else {
                if prewarming || !reader.reachedProbeLimit { return }
                continue
            }
            // 同一次打开只定一次默认轨，避免探测量改变内核的自动选择。
            if lockedID == nil { lockedID = target.pick(info.audioTracks)?.id }
            let track = info.audioTracks.first { $0.id == lockedID }
            let nativeOnly = DiscAudioTarget.requiresNative(profile: info.dvProfile, compatibility: info.dvBLCompatID)
            let ready = DiscAudioTarget.complete(track)
            if !prewarming, reader.reachedProbeLimit,
               Self.needsMoreAudio(budget: budget, ready: ready, nativeOnly: nativeOnly) { continue }
            guard !Task.isCancelled else { return }
            // 换片源后旧音轨可能不存在，默认轨的探测结果不能写回旧音轨。
            let requested = target.choices.first?.match(in: info.audioTracks.map(AudioMemory.Track.init))
            let matches = target.choices.isEmpty || requested == track?.id
            if !prewarming, matches, info.selectedDiscTitleID == target.title {
                target.recordProbe(budget, size: totalSize, ready: ready)
            }
            if !prewarming || ready { preparedTarget = target }
            probeBytes = budget
            audioID = track?.id
            needsAudioAnchor = track != nil && !ready && !nativeOnly
            chooseRoute(info, clipInfo: reader.clipInfo, nativeOnly: nativeOnly, audioReady: ready)
            return
        }
    }

    // 只有必须原生播放的杜比视界需要在 16 MB 后继续等音频信息。
    static func needsMoreAudio(budget: Int64?, ready: Bool, nativeOnly: Bool) -> Bool {
        guard let budget, !ready else { return false }
        return budget < 16 << 20 || nativeOnly
    }

    private func chooseRoute(_ info: SourceProbe, clipInfo: [UInt8], nativeOnly: Bool, audioReady: Bool) {
        // 蓝光的分段缓存可直接交给系统硬解。线路不足以支撑预读时仍直接读盘，避免起播和冷跳转长时间等待。
        let bluray = info.discTitles.contains { $0.playlist != nil }
        let supported = bluray && info.videoHeight >= 720 && ["h264", "hevc"].contains(info.videoCodecName ?? "")
        let title = info.discTitles.first { $0.id == (info.selectedDiscTitleID ?? 0) }
        let size = Self.featureSize(title: title, clipInfo: clipInfo, totalSize: totalSize)
        let fast = (info.isDolbyVision || supported) &&
            isFastEnough(size: size, duration: info.durationSeconds, isDolbyVision: info.isDolbyVision)
        let selected = DiscVideoRoute(fastNative: nativeOnly || (fast && audioReady), width: info.videoWidth,
                                      height: info.videoHeight, codec: info.videoCodecName)
        let index = selected == .accelerated ? DiscScrubIndex(clipInfo) : nil
        lock.lock()
        route = selected
        allowsMulticoreDecode = supported && !info.isDolbyVision
        isSD = (1...720).contains(info.videoWidth) && (1...576).contains(info.videoHeight)
        scrubIndex = index
        lock.unlock()
    }

    /// 单片段蓝光的 CLPI 在第 56 字节记录 192 字节源包的总数。花絮和其他版本不占正片带宽。
    /// 多片段和不完整的目录仍按整盘保守估算。
    static func featureSize(title: TitleInfo?, clipInfo: [UInt8], totalSize: Int64) -> Int64 {
        guard title?.clips.count == 1, clipInfo.count >= 60, clipInfo.starts(with: "HDMV".utf8) else { return totalSize }
        let packets = clipInfo[56..<60].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        let size = packets * 192
        return size > 0 && size <= totalSize ? size : totalSize
    }

    /// 盘头和探测目录、视频流时实际读取的块共同决定路线，不额外下载测速数据。
    private func isFastEnough(size: Int64, duration: Double, isDolbyVision: Bool) -> Bool {
        guard duration > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        return openingThroughput.supports(bytesPerSecond: Double(size) / duration, isDolbyVision: isDolbyVision)
    }

    func retain() {
        lock.lock(); readerCount += 1; lock.unlock()
    }

    func release() {
        lock.lock()
        readerCount -= 1
        let isLast = readerCount == 0
        if isLast { cache.close() }
        lock.unlock()
        if isLast { session.invalidateAndCancel() }
    }

    /// 正片暂停后内核仍会继续填充缓存，菜单关闭前把网络让给菜单视频。
    func setMenuActive(_ active: Bool) {
        lock.lock()
        menuActive = active
        if !active { menuAhead = nil; lock.broadcast() }
        lock.unlock()
    }

    func waitForMenu(at offset: Int64, cancelled: () -> Bool) -> Bool {
        let start = Self.blockStart(of: offset)
        lock.lock(); defer { lock.unlock() }
        while menuActive && !cache.contains(start) {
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
        while !cache.contains(start), let lastVideoRequest, lastVideoRequest.duration(to: .now) < .seconds(1) {
            if cancelled() || ContinuousClock.now >= deadline { return true }
            _ = lock.wait(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    func setCacheLimit(_ limit: PlaybackCacheLimit) {
        lock.lock(); defer { lock.unlock() }
        cacheLimit = limit
    }

    /// 第一包已经送出。保护循环片头，并找出从当前位置往后第一个需要补的块。
    func prepareMenuVideo(at position: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let start = Self.blockStart(of: max(0, position - Int64(DiscRangeReader.menuPacketSize)))
        menuOpening = start..<(start + min(8 << 20, Int64(cacheLimit.discReadBytes / 4)))
        menuAhead = nil
        var next = Self.blockStart(of: position)
        while cache.contains(next) { next += Int64(Self.blockSize) }
        return next
    }

    /// 播过的块刚被访问过，按时间淘汰反而会先丢掉未播的块。只在视频连续读取时移动保护范围。
    func menuPrefetchEnd(at position: Int64, next: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let start = Self.blockStart(of: position)
        let end = start + Int64(min(8 * DiscRangeReader.maxWindow, cacheLimit.discReadBytes / 2))
        if next <= end { menuAhead = start..<end }
        return end
    }

    var cacheFileSize: Int64 {
        lock.lock(); defer { lock.unlock() }
        return cache.fileSize
    }

    fileprivate func containsBlock(at offset: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cache.contains(offset)
    }

    func cached(at offset: Int64, length: Int = blockSize) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let data = cache.read(at: offset, length: length) else { return nil }
        statistics.cacheHits += 1
        return data
    }

    /// `start` 必须按块对齐。菜单运行时保护盘头的目录数据。
    @discardableResult
    func store(_ data: Data, at start: Int64) -> Bool {
        lock.lock(); defer { lock.broadcast(); lock.unlock() }
        cache.store(data, at: start, limit: cacheLimit.discReadBytes / Self.blockSize,
                    keepHead: menuActive ? Int64(DiscRangeReader.maxWindow) : 0,
                    keep: menuActive ? menuOpening : nil, ahead: menuActive ? menuAhead : nil)
        return cache.contains(start)
    }

    /// 服务器可能限制单次响应长度，传输中断也可能只收到前半段。只续取尚未收到的部分。
    func fetch(offset: Int64, length: Int, isCancelled: () -> Bool,
               onTask: @Sendable @escaping (URLSessionTask) -> Void,
               onBlock: (@Sendable (Int64, Data) -> Void)? = nil) -> Data? {
        let onBlock = offset == Self.blockStart(of: offset) ? onBlock : nil
        var data = Data()
        while data.count < length {
            lock.lock()
            let current = link
            lock.unlock()
            let next = offset + Int64(data.count)
            let remaining = length - data.count
            let partial = onBlock == nil ? Data() : data.suffix(data.count % Self.blockSize)
            var refreshing = false
            let response = Self.send(session: session, url: current.url, origin: originURL, headers: headers,
                                     offset: next, length: remaining, total: totalSize,
                                     isCancelled: isCancelled, onTask: onTask, onBlock: onBlock, partial: partial) { deadline in
                lock.lock(); defer { lock.unlock() }
                while current.refreshing {
                    guard !isCancelled(), ContinuousClock.now < deadline else { return nil }
                    _ = lock.wait(until: Date().addingTimeInterval(0.05))
                }
                guard !current.failed else { return nil }
                if current !== link { return link.url }
                current.refreshing = true
                refreshing = true
                return originURL
            }
            lock.lock()
            if refreshing {
                current.refreshing = false
                // 真正失败时同轮请求一起结束。领头的预读被取消时，仍需数据的请求可以接手。
                if current === link, response?.body.isEmpty != false, !isCancelled() {
                    current.failed = true
                    link = Link(current.url)
                }
                lock.broadcast()
            }
            guard let response, !response.body.isEmpty else { lock.unlock(); return nil }
            if route == nil { openingThroughput.include(response.throughput) }
            statistics.requests += response.attempts
            statistics.bytes += Int64(response.body.count)
            if let final = response.finalURL, current === link, refreshing || final != current.url {
                link = Link(final)
                statistics.resolves += 1
            }
            lock.unlock()
            if data.isEmpty { data = response.body } else { data.append(response.body) }
        }
        return data
    }

    /// 预读只要收到当前位置的块就能交给播放器，不必等整个窗口。
    func waitForBlock(at position: Int64, finished: DispatchGroup, cancelled: () -> Bool) {
        lock.lock(); defer { lock.unlock() }
        while !cache.contains(Self.blockStart(of: position)), !cancelled(),
              finished.wait(timeout: .now()) == .timedOut {
            _ = lock.wait(until: Date().addingTimeInterval(0.05))
        }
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
        guard let value, let space = value.firstIndex(of: " "), let dash = value.firstIndex(of: "-"), space < dash else { return nil }
        return Int64(value[value.index(after: space)..<dash])
    }

    /// URLSession 在同一条委托队列上按序调用，读取线程等完成信号后再接管数据。
    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        let offset: Int64
        let length: Int
        let total: Int64?
        let onBlock: (@Sendable (Int64, Data) -> Void)?
        var status: Int?
        var response: Response?
        var delivered = 0
        var partial = Data()

        init(offset: Int64, length: Int, total: Int64?, onBlock: (@Sendable (Int64, Data) -> Void)?) {
            self.offset = offset
            self.length = length
            self.total = total
            self.onBlock = onBlock
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            status = http?.statusCode
            let range = http?.value(forHTTPHeaderField: "Content-Range")
            guard status == 206, startOffset(fromContentRange: range) == offset,
                  let size = totalSize(fromContentRange: range), total == nil || size == total else {
                completionHandler(.cancel)
                return
            }
            self.response = Response(contentRange: range, body: Data(), finalURL: http?.url)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let count = response?.body.count, count + data.count <= length else {
                response = nil
                dataTask.cancel()
                return
            }
            response?.throughput.received(data.count)
            response?.body.append(data)
            guard let onBlock, let body = response?.body else { return }
            // 续传可能从块中间开始。先补齐上次的尾巴，后面的整块仍能边下边播。
            if !partial.isEmpty {
                let needed = blockSize - partial.count
                guard body.count >= needed else { return }
                partial.append(body.prefix(needed))
                onBlock(blockStart(of: offset), partial)
                partial = Data()
                delivered = needed
            }
            while delivered + blockSize <= body.count {
                onBlock(offset + Int64(delivered), body.subdata(in: delivered..<(delivered + blockSize)))
                delivered += blockSize
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error != nil && response?.body.isEmpty == true { status = nil; response = nil }
            done.signal()
        }
    }

    private static func send(session: URLSession, url: URL, origin: URL, headers: [String: String],
                             offset: Int64, length: Int, total: Int64? = nil, isCancelled: () -> Bool,
                             onTask: (URLSessionTask) -> Void,
                             onBlock: (@Sendable (Int64, Data) -> Void)? = nil, partial: Data = Data(),
                             refresh: (ContinuousClock.Instant) -> URL? = { _ in nil }) -> Response? {
        let deadline = ContinuousClock.now + retryBudget
        var target = url
        var triedRefresh = false
        var delay = Duration.milliseconds(200)
        var attempts = 0
        while !isCancelled(), ContinuousClock.now < deadline {
            attempts += 1
            var request = URLRequest(url: target)
            request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let transfer = Transfer(offset: offset, length: length, total: total, onBlock: onBlock)
            transfer.partial = partial
            let task = session.dataTask(with: request)
            task.delegate = transfer
            onTask(task)
            task.resume()
            while transfer.done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                if isCancelled() || ContinuousClock.now >= deadline {
                    task.cancel()
                    return nil
                }
            }
            guard !isCancelled() else { return nil }
            if var response = transfer.response {
                response.attempts = attempts
                return response
            }
            switch transfer.status {
            case 401, 403, 404:
                guard target != origin, !triedRefresh, let renewed = refresh(deadline) else { return nil }
                triedRefresh = true
                target = renewed
                continue
            case nil, 408, 429, 500, 502, 503, 504:
                if transfer.status == nil { target = origin }
            default:
                // 包括 416、忽略 Range 的 200 和范围不符的 206。
                return nil
            }
            let next = min(ContinuousClock.now + delay, deadline)
            while ContinuousClock.now < next {
                guard !isCancelled() else { return nil }
                Thread.sleep(forTimeInterval: min(0.05, max(0, ContinuousClock.now.duration(to: next) / .seconds(1))))
            }
            delay = min(delay * 2, .seconds(2))
        }
        return nil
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
    // 菜单进程把蓝光视频合并为每包 30 个扇区。
    static let menuPacketSize = 30 * 2048
    /// 引擎跳转时要等当前读取结束，窗口太大会拖慢跳转。4 MB 在 75 Mbps 下约 0.45 秒。
    static let maxWindow = 4 * 1024 * 1024

    let source: RemoteDiscSource
    private let lock = NSLock()
    private var position: Int64 = 0
    private var pendingRead: (start: Int64, data: Data)?
    private var lastFetchEnd: Int64 = -1
    private var window = DiscRangeReader.baseWindow
    private let probing: Bool
    /// 连续读到这个量就当作文件结束。光盘目录由零散小文件组成，不会碰到上限。
    private let probeLimit: Int64?
    private var sequentialBytes: Int64 = 0
    private(set) var reachedProbeLimit = false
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
    private var marksOpening = false
    private var detourEnd: Int64 = -1
    private var maxAhead: Int { menuVideo ? 3 : 2 }
    private let readsAhead: Bool
    private let prefetches: Bool
    private let yieldsToVideo: Bool
    private var aheads: [Ahead] = []

    private let cancelLock = NSLock()
    private var cancelGeneration = 0
    private var activeTask: URLSessionTask?

    static func open(url: URL, headers: [String: String], target: DiscAudioTarget? = nil) -> Task<RemoteDiscSource?, Never> {
        let warm = target == nil ? nil : DiscPrewarmStore.shared.take(url)
        return Task.detached(priority: .userInitiated) {
            let cached = await withTaskCancellationHandler {
                await warm?.value
            } onCancel: { warm?.cancel() }
            guard let source = cached ?? (try? RemoteDiscSource(url: url, headers: headers)) else { return nil }
            if !Task.isCancelled { source.probe(target: target ?? DiscAudioTarget(), prewarming: target == nil) }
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

    init(source: RemoteDiscSource, readsAhead: Bool = false, yieldsToVideo: Bool = false, probing: Bool = false,
         probeLimit: Int64? = nil) {
        self.source = source
        self.readsAhead = readsAhead
        // DVD 定位会前后试读多次。引擎自身已有连续缓存，再并行预取反而会堵住下一次试读。
        self.prefetches = readsAhead && !source.isStandardDefinition
        self.yieldsToVideo = yieldsToVideo
        self.probing = probing
        self.probeLimit = probeLimit
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        guard position < source.totalSize else { return 0 }
        if marksOpening && size == Self.menuPacketSize {
            // 切段后可能先读目录或图片。等它再读视频，就能趁播放缓存片头时补后面的数据。
            marksOpening = false
            detourEnd = -1
            let next = source.prepareMenuVideo(at: position)
            if !aheads.contains(where: { $0.start <= next && next < $0.end && !$0.isCancelled }) {
                cancelAheads()
                lastFetchEnd = next
                window = Self.baseWindow * 4
            }
        }
        if let probeLimit, sequentialBytes >= probeLimit {
            reachedProbeLimit = true
            return 0
        }
        guard let (data, offset) = cachedOrFetched(length: Int(size)) else { return -1 }
        let count = min(Int(size), data.count - offset, probeLimit.map { Int($0 - sequentialBytes) } ?? Int(size))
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
        sequentialBytes += Int64(count)
        return Int32(count)
    }

    /// 只有菜单进程开始送视频才预读，避免打开目录时为零散的小文件拉取整段数据。
    func beginMenuVideo() {
        lock.lock(); defer { lock.unlock() }
        menuVideo = !source.isStandardDefinition
        marksOpening = menuVideo
    }

    /// 等下一包所需的数据到齐再通知菜单进程取视频。等待期间菜单进程仍能处理按键。
    /// 只等用得到的块。等整段 4 MB 下载完，画面会在每段交界处断供。
    func scheduleMenuRead(size: Int, request: @escaping @Sendable () -> Void) {
        guard lock.try() else { request(); return }
        let first = position, last = min(position + Int64(size), source.totalSize) - 1
        let pending = aheads.filter { $0.start <= last && first < $0.end }
        lock.unlock()
        guard pending.contains(where: { $0.finished.wait(timeout: .now()) == .timedOut }) else { request(); return }
        DispatchQueue.global(qos: .userInitiated).async { [source] in
            for ahead in pending {
                for offset in [max(first, ahead.start), min(last, ahead.end - 1)] {
                    source.waitForBlock(at: offset, finished: ahead.finished) { ahead.isCancelled }
                }
            }
            request()
        }
    }

    private func cachedOrFetched(length requested: Int) -> (data: Data, offset: Int)? {
        if let pendingRead {
            let offset = Int(position - pendingRead.start)
            if pendingRead.data.indices.contains(offset) { return (pendingRead.data, offset) }
            self.pendingRead = nil
        }
        if let hit = source.cached(at: position, length: requested) {
            fetchAhead()
            return (hit, 0)
        }
        let generation = currentGeneration()
        if readsAhead {
            guard source.waitForMenu(at: position, cancelled: { currentGeneration() != generation }) else { return nil }
            // 等待时菜单或字幕可能已填好这个块。正片可以读缓存，仍把网络让给菜单。
            if let hit = source.cached(at: position, length: requested) {
                fetchAhead()
                return (hit, 0)
            }
        }
        let limitWindow = yieldsToVideo && source.waitForVideo(at: position) { currentGeneration() != generation }
        if yieldsToVideo {
            guard generation == currentGeneration() else { return nil }
            if let hit = source.cached(at: position, length: requested) { return (hit, 0) }
        }
        if let ahead = aheads.first(where: { $0.start <= position && position < $0.end }) {
            source.waitForBlock(at: position, finished: ahead.finished) { currentGeneration() != generation }
            guard currentGeneration() == generation else { return nil }
            if let hit = source.cached(at: position, length: requested) {
                fetchAhead()
                return (hit, 0)
            }
        }
        let start = RemoteDiscSource.blockStart(of: position)
        if marksOpening { return fetchDetour(at: start, generation: generation) }
        if menuVideo, lastFetchEnd >= 0, position != lastFetchEnd, start != lastFetchEnd {
            if start != detourEnd { return fetchDetour(at: start, generation: generation) }
            // 离开后又接着往下读，说明视频换了位置。
            window = Self.baseWindow
            lastFetchEnd = start
        }
        // 跳到了别处，之前提前下载的内容用不上了。
        cancelAheads()
        // 直接硬解的正片换位置后，读到第一块就启动并发预读。
        let initial = readsAhead && lastFetchEnd >= 0 && source.videoRoute == .accelerated
            ? Self.baseWindow * 4 : Self.baseWindow
        // 探测会在目录、片头和片尾之间来回跳，别为几次连续小读就等整块 4 MB。
        let maxWindow = probing ? Self.baseWindow * 4 : Self.maxWindow
        window = !limitWindow && (position == lastFetchEnd || start == lastFetchEnd)
            ? min(window * 4, maxWindow) : initial
        // 正片和菜单只同步取当前位置的一块，随后的大窗口交给并发预读。
        let demand = prefetches || menuVideo ? Self.baseWindow : window
        let length = Int(min(Int64(demand), source.totalSize - start))
        if readsAhead { source.noteVideoRequest() }
        guard let data = source.fetch(offset: start, length: length,
                                      isCancelled: { [self] in currentGeneration() != generation || (probing && Task.isCancelled) },
                                      onTask: { [self] task in setActiveTask(task) }) else { return nil }
        lastFetchEnd = start + Int64(data.count)
        if source.store(data, at: start) {
            fetchAhead()
        } else {
            // 磁盘写入失败时只读完当前网络请求，不重复下载同一段数据。
            pendingRead = (start, data)
        }
        let offset = Int(position - start)
        return offset < data.count ? (data, offset) : nil
    }

    /// 菜单程序会在播放途中读图片和字体。只取这一块，视频的预读照常进行。
    private func fetchDetour(at start: Int64, generation: Int) -> (data: Data, offset: Int)? {
        let length = Int(min(Int64(Self.baseWindow), source.totalSize - start))
        guard let data = source.fetch(offset: start, length: length,
                                      isCancelled: { [self] in currentGeneration() != generation },
                                      onTask: { [self] task in setActiveTask(task) }) else { return nil }
        detourEnd = start + Int64(data.count)
        if !source.store(data, at: start) { pendingRead = (start, data) }
        let offset = Int(position - start)
        return offset < data.count ? (data, offset) : nil
    }

    /// 连续读取时提前下载后面的数据，避免每读完一块都等一次网络往返。
    private func fetchAhead() {
        guard prefetches || menuVideo, !marksOpening, window > Self.baseWindow else { return }
        // 只有接着上次的位置往后读才算连续，回头读缓存里的旧内容不触发。
        if readsAhead && source.menuHasPriority { return }
        // 已经下载好的缓存和并发连接分开限制，避免刚点开菜单就排满连接。
        guard lastFetchEnd >= position else { return }
        // 把即将发出的整段也算进菜单预读额度，最小缓存档不能再多拉 4 MB。
        let limit = menuVideo ? source.menuPrefetchEnd(at: position, next: lastFetchEnd) - Int64(Self.maxWindow)
                              : position + Int64(maxAhead * Self.maxWindow)
        guard lastFetchEnd <= limit else { return }
        cancelLock.lock()
        aheads.removeAll { $0.finished.wait(timeout: .now()) == .success }
        cancelLock.unlock()
        while aheads.count < maxAhead, lastFetchEnd < source.totalSize, lastFetchEnd <= limit {
            window = min(window * 4, Self.maxWindow)
            let ahead = Ahead(start: lastFetchEnd, end: min(lastFetchEnd + Int64(window), source.totalSize))
            cancelLock.lock(); aheads.append(ahead); cancelLock.unlock()
            lastFetchEnd = ahead.end
            if readsAhead { source.noteVideoRequest() }
            source.retain()
            ahead.finished.enter()
            DispatchQueue.global(qos: .userInitiated).async { [source] in
                if let data = source.fetch(offset: ahead.start, length: Int(ahead.end - ahead.start),
                                           isCancelled: { ahead.isCancelled }, onTask: { ahead.setTask($0) },
                                           onBlock: { start, block in source.store(block, at: start) }) {
                    // 末块可能不足 256 KB，短响应拼接处也可能没有完整回调。
                    for offset in stride(from: 0, to: data.count, by: Self.baseWindow) {
                        let start = ahead.start + Int64(offset)
                        if !source.containsBlock(at: start) {
                            source.store(data.subdata(in: offset..<min(data.count, offset + Self.baseWindow)), at: start)
                        }
                    }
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
        case SEEK_CUR: target = position &+ offset
        case SEEK_END: target = source.totalSize &+ offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        // 内核每次读之前都会定位一次，位置没变仍算连续读取。
        if target != position { sequentialBytes = 0 }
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
