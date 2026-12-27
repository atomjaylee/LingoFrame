import CryptoKit
import Foundation
import LearningCore
import MediaServerKit
import Observation
import os
import PlaybackKit
@preconcurrency import Translation

/// 真正播放时复用提前获取的片源信息和片头。
struct PreparedPlayback {
    var serverID: String
    var item: EmbyItem
    var stream: ResolvedStream
    var startAt: Double?
    var isPrewarmed: Bool
    var openingTask: Task<Void, Never>?
    var preparedAt: ContinuousClock.Instant = .now

    // 预热下一集最多提前五分钟。超过这个窗口后重新获取直链和续播位置。
    var isFresh: Bool { preparedAt.duration(to: .now) < .seconds(300) }

    static func fetch(_ client: EmbyClient, serverID: String, itemID: String) async throws -> Self {
        async let itemRequest = client.item(itemID)
        async let infoRequest = client.playbackInfo(itemID: itemID, profile: .native)
        let (item, info) = try await (itemRequest, infoRequest)
        let stream = try client.resolveOriginalStream(itemID: itemID, info: info)
        return Self(serverID: serverID, item: item, stream: stream,
                    startAt: item.resumePositionSeconds, isPrewarmed: false)
    }
}

/// 历史记录只保留最近几项的片源和片头，点击后才打开播放器。
@MainActor
final class ResumeHistory {
    static let limit = 4
    private var entries: [PreparedPlayback] = []

    func entry(serverID: String, itemID: String) -> PreparedPlayback? {
        entries.first { $0.isFresh && $0.serverID == serverID && $0.item.id == itemID }
    }

    func store(_ entry: PreparedPlayback) {
        entries.removeAll { !$0.isFresh || ($0.serverID == entry.serverID && $0.item.id == entry.item.id) }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast().openingTask?.cancel() }
    }

    func take(_ request: PlayRequest) -> PreparedPlayback? {
        guard case .emby(let server, let id, _) = request else { return nil }
        let match = entry(serverID: server, itemID: id)
        entries.removeAll { !$0.isFresh || ($0.serverID == server && $0.item.id == id) }
        return match
    }
}

/// 打开播放窗口的请求。作为窗口的值，必须可编码。
enum PlayRequest: Codable, Hashable {
    case emby(serverID: String, itemID: String, resume: Bool)
    case local(URL)
    case study(serverID: String, itemID: String, position: Double?)

    var resource: (serverID: String, itemID: String)? {
        switch self {
        case .emby(let server, let item, _), .study(let server, let item, _): (server, item)
        case .local: nil
        }
    }
}

enum BluRayStart: String {
    case feature, menu
    static let defaultsKey = "disc.bluRayStart"
}

private actor SubtitleCueCache {
    static let shared = SubtitleCueCache()
    private var inFlight: [URL: Task<[SubtitleCue]?, Never>] = [:]

    func cues(file: URL, loader: @escaping @Sendable () async -> String?) async -> [SubtitleCue]? {
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            let cached = SubtitleParser.parse(text)
            if !cached.isEmpty { return cached }
        }
        if let task = inFlight[file] { return await task.value }
        let task = Task { () -> [SubtitleCue]? in
            guard let text = await loader() else { return nil }
            let parsed = SubtitleParser.parse(text)
            guard !parsed.isEmpty else { return [] }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: file, atomically: true, encoding: .utf8)
            return parsed
        }
        inFlight[file] = task
        let result = await task.value
        inFlight[file] = nil
        return result
    }
}

/// 每批译文单独一行，追加时不重写整集。写入中断只丢失未完成的那一批。
actor TranslationCache {
    static let shared = TranslationCache()

    func read(_ file: URL) -> [SubtitleCue: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        var result: [SubtitleCue: String] = [:]
        let decoder = JSONDecoder()
        for line in data.split(separator: 10) {
            if let batch = try? decoder.decode([SubtitleCue: String].self, from: Data(line)) {
                result.merge(batch) { _, latest in latest }
            }
        }
        return result
    }

    func append(_ batch: [SubtitleCue: String], to file: URL) {
        guard !batch.isEmpty, let data = try? JSONEncoder().encode(batch) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        guard (try? handle.seekToEnd()) != nil else { return }
        try? handle.write(contentsOf: Data([10]) + data)
    }
}

struct SeekFeedback: Equatable {
    enum Direction: Equatable { case backward, forward }
    var direction: Direction
    var seconds: Int
}

/// 一个播放窗口的会话：把 Emby 条目解析成播放地址，交给播放内核，并向 Emby 上报播放进度。
@MainActor
@Observable
final class PlaybackSession {
    let engine: NativePlayerEngine
    let client: EmbyClient?
    let serverID: String?

    private(set) var item: EmbyItem?
    private(set) var stream: ResolvedStream?
    private(set) var siblings: [EmbyItem] = []
    private var nextSeason: [EmbyItem] = []
    private var previousFinale: EmbyItem?
    private(set) var localURL: URL?
    private(set) var discMenu: DiscMenuPlayer?
    private(set) var openingDiscMenu = false
    @ObservationIgnored private var suspendedMenu: DiscMenuPlayer?
    var hasDiscMenu: Bool {
        stream?.isDisc == true || localURL?.pathExtension.lowercased() == "iso" || isDiscFolder
    }
    private var isDiscFolder = false
    /// 看花絮时上报的仍是影片位置，避免把花絮进度记到影片上。
    @ObservationIgnored private var featurePosition: (title: Int, seconds: Double, duration: Double)?

    private(set) var errorMessage: String?
    private var requestFailure: PlaybackFailureReason?
    var failureReason: PlaybackFailureReason? { requestFailure ?? engine.failureReason }

    static func playbackErrorText(_ message: String) -> String {
        switch message {
        case "Playback source could not resume at the requested position.":
            "暂时无法从上次的位置继续播放，请重试。"
        case "Source has no video stream":
            "这个片源没有视频画面，请更换片源。"
        default: message
        }
    }

    var waitingForRemoteMedia: Bool {
        stream != nil && (engine.isSeeking || (engine.isBuffering && !engine.isPrerolling))
    }

    /// 这次播放的准备方式，诊断用：直接加载或详情页预热复用。
    private(set) var playMode = ""
    /// 学习窗口可用的原字幕轨，包含可直接读取的文字和需要识别的图片字幕。
    private(set) var subtitleOptions: [SubtitleOption] = []
    /// 主字幕（一般是英文）和副字幕（一般是中文）。
    private(set) var primarySubtitle: SubtitleOption?
    private(set) var secondarySubtitle: SubtitleOption?
    private(set) var primaryCues: [SubtitleCue] = []
    private(set) var secondaryCues: [SubtitleCue] = []
    private(set) var isLearningPanelVisible = false
    private var bitmapLearningSubtitle: SubtitleOption?
    var learningPrimarySubtitle: SubtitleOption? { primarySubtitle ?? bitmapLearningSubtitle }
    /// 学习功能以英文字幕为主，没有时不提供入口。
    var hasEnglishSubtitle: Bool { subtitleOptions.contains(where: \.isEnglish) }
    /// 没有可用字幕时的说明，比如「这个片源只有图形字幕」。
    private(set) var subtitleNote: String?
    private(set) var translationNote: String?
    private let learningDefaults: UserDefaults
    private static let modeKey = "learning.subtitleMode"
    var subtitleMode: SubtitleMode {
        didSet {
            guard oldValue != subtitleMode else { return }
            learningDefaults.set(subtitleMode.rawValue, forKey: Self.modeKey)
            if subtitleMode != .bilingual { translationNote = nil }
            updateLearningActivity()
        }
    }
    /// 当前句在主字幕里的序号，每 0.1 秒按播放位置更新，只有换句时才变。
    private(set) var currentLine: Int?
    /// 学习面板高亮的句子序号：句间空档保持在上一句，仅在句子边界变化时更新，避免界面高频读取播放时钟。
    private(set) var activeLine: Int?
    /// 单句循环：每句重复几遍再进入下一句（关 / 3 遍 / 5 遍 / 一直）。换集时保留。
    var loopMode: LoopMode = .off {
        didSet { loopPass = 1 }
    }
    var loopEnabled: Bool { loopMode != .off }
    var loopTimes: Int { loopMode.times }
    private(set) var loopPass = 1
    /// 每句播完自动暂停，方便跟读或回想。
    var pauseAfterSentence = false
    @ObservationIgnored private var pausedAfterLine: Int?
    /// 快捷键操作的短暂提示，比如「速度 0.75×」。
    private(set) var hud: String?
    /// 快进快退使用画面左右两侧的独立反馈，不和普通状态提示混在一起。
    private(set) var seekFeedback: SeekFeedback?

    @ObservationIgnored private var reporter: Task<Void, Never>?
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var hudTask: Task<Void, Never>?
    @ObservationIgnored private var seekFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var usesBitmapSubtitleRecognition = false
    @ObservationIgnored private var lastRecognizedBitmapCueID: Int?
    @ObservationIgnored private var lastRecognizedBitmapCueCount = 0
    @ObservationIgnored private var lastCompanionCueID: Int?
    @ObservationIgnored private var lastCompanionCueCount = 0
    private var translatedCues: [SubtitleCue: String] = [:]
    @ObservationIgnored private var reportedStart = false
    @ObservationIgnored private var lastRequest: PlayRequest?
    @ObservationIgnored private var restartPosition: Double?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var jumpGeneration: UInt64 = 0
    @ObservationIgnored private var episodesTask: Task<Void, Never>?
    @ObservationIgnored private var nextPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var preparedNext: PreparedPlayback?
    private let profile = DeviceProfile.native
    private let log = Logger(subsystem: "app.elenglish", category: "session")

    init(client: EmbyClient?, serverID: String?, engine: NativePlayerEngine, learningDefaults: UserDefaults = .standard) {
        self.learningDefaults = learningDefaults
        self.subtitleMode = learningDefaults.string(forKey: Self.modeKey).flatMap(SubtitleMode.init(rawValue:)) ?? .bilingual
        self.client = client
        self.serverID = serverID
        self.engine = engine
    }

    var nextItem: EmbyItem? {
        guard let item, let i = siblings.firstIndex(where: { $0.id == item.id }) else { return nil }
        return i + 1 < siblings.count ? siblings[i + 1] : nextSeason.first
    }

    /// 从学习中心、笔记本或日历进入的播放只记在学位置。正常观影中打开字幕面板仍按观影上报。
    private var isStudyPlayback: Bool {
        if case .study = lastRequest { return true }
        return false
    }

    /// 仅普通观影可直接唤回。学习、原盘菜单和花絮各自保留原来的进入方式。
    func isWatching(serverID: String, itemID: String) -> Bool {
        self.serverID == serverID && item?.id == itemID && !isStudyPlayback
            && engine.state.isActive && engine.isPlayingFeature && discMenu == nil && !openingDiscMenu
    }

    // MARK: 开始与结束

    func start(_ request: PlayRequest, prepared: PreparedPlayback? = nil) async {
        defer { if prepared?.stream.isDisc == false { prepared?.openingTask?.cancel() } }
        if case .study(let server, let id, let position) = request,
           serverID == server, item?.id == id, engine.state.isActive {
            // 同一部正片复用播放器时，先用跳转前的位置结束观影上报。
            if reportedStart {
                reporter?.cancel()
                reporter = nil
                send(.stopped)
                reportedStart = false
            }
            lastRequest = request
            if let position {
                jump(to: position, line: primaryCues.index(at: MediaTime(seconds: position)))
            } else if engine.state == .paused {
                togglePlay()
            }
            return
        }
        await load(request, prepared: prepared, from: nil)
    }

    func retry() async {
        guard let lastRequest else { return }
        // 重试期间如果连条目信息都没拿到，下一次仍保留最初的断点。
        let position = engine.isPlayingFeature ? engine.resumePosition : (featurePosition?.seconds ?? engine.resumePosition)
        await load(lastRequest, from: position.isFinite && position > 0 ? position : restartPosition)
    }

    func replay(from position: Double = 0) async {
        guard engine.state == .ended, let lastRequest else { return }
        await load(lastRequest, from: max(0, position))
    }

    /// 只在进度条上合并音视频时间戳之间的微小接缝。跳转和连播仍使用内核的原始区间。
    static func scrubberRanges(_ ranges: [BufferedRange], duration: Double) -> [BufferedRange] {
        guard duration.isFinite, duration > 0 else { return [] }
        let seamTolerance = 0.05
        var result: [BufferedRange] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let start = max(0, range.lowerBound)
            let end = min(duration, range.upperBound)
            guard start < end else { continue }
            if let last = result.last, start <= last.upperBound + seamTolerance {
                result[result.count - 1].upperBound = max(last.upperBound, end)
            } else {
                result.append(BufferedRange(lowerBound: start, upperBound: end))
            }
        }
        return result
    }

    func scrub(to position: Double, dragged: Bool) async {
        if engine.state == .ended {
            await replay(from: position)
        } else {
            resetSentenceTracking()
            await engine.scrub(to: position, dragged: dragged)
        }
    }

    func play(itemID: String, resume: Bool) async {
        guard let serverID else { errorMessage = "请先登录 Emby"; return }
        let prepared = preparedNext?.item.id == itemID ? preparedNext : nil
        if isStudyPlayback {
            // 选集和从头播放需要重载，不能走同一影片内点击学习记录的逐句跳转。
            await load(.study(serverID: serverID, itemID: itemID, position: resume ? nil : 0),
                       prepared: prepared, from: nil)
        } else {
            await start(.emby(serverID: serverID, itemID: itemID, resume: resume), prepared: prepared)
        }
    }

    private func load(_ request: PlayRequest, prepared: PreparedPlayback? = nil, from position: Double?) async {
        let generation = beginLoad()
        // 同季换集先用已有条目切换按钮，完整详情和进度仍以新请求为准。
        let crossing = !nextSeason.isEmpty && nextSeason.first?.id == request.resource?.itemID
        let season = crossing ? nextSeason : siblings
        // 只保留本次跨季的来路，不为直接打开新一季额外查询整部剧。
        let finale = crossing ? item : previousFinale
        let target = season.first { $0.id == request.resource?.itemID }
        finishCurrent()
        guard generation == loadGeneration else { return }
        if let target {
            item = target
            siblings = season
            previousFinale = finale
        }
        lastRequest = request
        restartPosition = position
        errorMessage = nil
        requestFailure = nil
        let itemID: String
        let resume: Bool
        var studyPosition: Double?
        let studying: Bool
        switch request {
        case .local(let url):
            engine.beginStartupMeasurement(context: "本地文件")
            localURL = url
            isDiscFolder = LocalDiscFolder.root(of: url) != nil
            subtitleNote = "本地视频暂不支持逐句学习，请从资源库打开带字幕的影片"
            do {
                try await loadVideo(url: url, generation: generation, start: position, allowMenu: position == nil)
                observePlayback(generation: generation)
            } catch {
                guard generation == loadGeneration else { return }
                errorMessage = error.localizedDescription
            }
            return
        case .study(_, let id, let seconds):
            itemID = id
            resume = true
            studying = true
            studyPosition = seconds
        case .emby(_, let id, let shouldResume):
            itemID = id
            resume = shouldResume
            studying = false
        }
        guard let client else { errorMessage = "请先登录 Emby"; return }
        let hit = prepared.flatMap { $0.isFresh && $0.item.id == itemID && $0.serverID == serverID ? $0 : nil }
        let mode = hit.map { $0.isPrewarmed ? "预热命中" : "元数据命中" }
        engine.beginStartupMeasurement(context: "Emby " + (mode ?? "冷启动"))
        do {
            let item: EmbyItem
            let stream: ResolvedStream
            if let hit {
                item = hit.item
                self.item = item
                stream = hit.stream
            } else {
                async let itemRequest = client.item(itemID)
                async let infoRequest = client.playbackInfo(itemID: itemID, profile: profile)
                let (loaded, info) = try await (itemRequest, infoRequest)
                guard generation == loadGeneration else { return }
                item = loaded
                self.item = item
                stream = try client.resolveOriginalStream(itemID: itemID, info: info)
            }
            self.stream = stream
            if item.seasonId != target?.seasonId || item.seriesId != target?.seriesId {
                siblings = []
                previousFinale = nil
            }
            refreshEpisodes(for: item, generation: generation)
            let start = position ?? studyPosition ?? (resume ? hit?.startAt ?? item.resumePositionSeconds : nil)
            loadSubtitles(source: stream.mediaSource)
            playMode = (stream.prefersDirectVideo ? "直接解码" : "Apple 原生显示管线") + (mode.map { "（\($0)）" } ?? "")
            log.info("播放 \(itemID, privacy: .public) 路线 \(self.playMode, privacy: .public)")
            try await loadVideo(url: stream.url, generation: generation, start: start,
                                allowMenu: !studying && position == nil)
            guard generation == loadGeneration else { return }
            observePlayback(generation: generation)
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = error.localizedDescription
            if let error = error as? EmbyError {
                switch error {
                case .unauthorized: requestFailure = .accessDenied
                case .network: requestFailure = .network
                case .http(404, _), .noPlayableSource: requestFailure = .missing
                case .http(429, _), .http(503, _): requestFailure = .busy
                case .serverConversionUnavailable: requestFailure = .unsupported
                default: break
                }
            }
        }
    }

    private func refreshEpisodes(for item: EmbyItem, generation: UInt64) {
        guard let client, item.kind == .episode, let seriesID = item.seriesId else { return }
        // 换集时先让服务器写完上一集的进度。只等待列表，当前集仍立即起播。
        let previousReport = Self.pendingReport
        episodesTask = Task { [weak self] in
            await previousReport?.value
            guard !Task.isCancelled else { return }
            let loaded = try? await client.episodes(of: seriesID, season: item.seasonId)
            guard let self, !Task.isCancelled, generation == loadGeneration else { return }
            if let loaded, loaded.contains(where: { $0.id == item.id }) { siblings = loaded }
            if siblings.last?.id == item.id {
                let following = try? await client.nextSeason(after: item)
                guard !Task.isCancelled, generation == loadGeneration else { return }
                nextSeason = following ?? []
            }
            if errorMessage == nil { prepareNextItem(generation: generation) }
        }
    }

    /// 本地、媒体库和预热入口共用。先静默准备正片，确认是蓝光后才打开菜单。
    private func loadVideo(url: URL, generation: UInt64, start: Double? = nil, allowMenu: Bool = true) async throws {
        let menuFirst = allowMenu && hasDiscMenu &&
            UserDefaults.standard.string(forKey: BluRayStart.defaultsKey) == BluRayStart.menu.rawValue
        openingDiscMenu = menuFirst
        defer { if generation == loadGeneration { openingDiscMenu = false } }
        var memory: AudioMemory?
        var audioID: Int?
        var subtitles: [NativePlayerEngine.SubtitleFile] = []
        if let serverID, let item, let stream {
            let saved = AudioMemory(account: serverID, item: item.id, series: item.seriesId,
                                    sourceID: stream.mediaSource.id)
            memory = saved
            subtitles = client?.externalSubtitleRequests(itemID: item.id, source: stream.mediaSource).map {
                ($0.request, $0.stream.displayTitle ?? $0.stream.title, $0.stream.language, $0.stream.isForced == true)
            } ?? []
            if !stream.isDisc {
                let tracks = stream.mediaSource.audioStreams.compactMap { track -> AudioMemory.Track? in
                    guard let id = track.index, id >= 0, track.isExternal != true else { return nil }
                    return AudioMemory.Track(id: id, language: track.language, codec: track.codec)
                }
                audioID = saved.preferredID(in: tracks) ?? Self.defaultAudio(of: stream.mediaSource)?.index
            }
        } else if url.isFileURL {
            memory = AudioMemory(account: url.standardizedFileURL.path, item: "local", series: nil)
        }
        try await engine.load(url: url, id: item?.id, startAt: start, autoplay: !menuFirst,
                              durationHint: durationHint, httpHeaders: client?.playbackHTTPHeaders ?? [:],
                              preferDirectVideo: stream?.prefersDirectVideo ?? false, memory: memory,
                              preferredAudioID: audioID, discTitleID: savedDiscTitle(at: start), subtitles: subtitles)
        guard generation == loadGeneration, !Task.isCancelled else { return }
        guard menuFirst else { return }
        while generation == loadGeneration && engine.state == .loading {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard generation == loadGeneration, !Task.isCancelled, engine.state.isActive else { return }
        if engine.isBluRay { openDiscMenu(atStartup: true) }
        else { engine.play() }
    }

    private var durationHint: Double? {
        if let stream, stream.isDisc, let ticks = stream.mediaSource.runTimeTicks, ticks > 0 {
            return Ticks.seconds(ticks)
        }
        guard let ticks = item?.runTimeTicks, ticks > 0 else { return nil }
        return Ticks.seconds(ticks)
    }

    private func beginLoad() -> UInt64 {
        loadGeneration &+= 1
        jumpGeneration &+= 1
        return loadGeneration
    }

    static func defaultAudio(of source: MediaSourceInfo) -> MediaStream? {
        source.audioStreams.first { $0.index == source.defaultAudioStreamIndex }
            ?? source.audioStreams.first { $0.isDefault == true }
            ?? source.audioStreams.first
    }

    /// 关闭窗口时上报停止并释放播放器。
    func close() {
        _ = beginLoad()
        finishCurrent()
        lastRequest = nil
    }

    /// 播放到结尾：立即上报停止（Emby 会据此把这一集标记为已看）。
    private func handleEnded() {
        if !engine.isPlayingFeature, let featurePosition {
            // 花絮播完回到影片原来的位置，不算看完影片。
            selectDiscTitle(featurePosition.title)
            return
        }
        if !isStudyPlayback, let discTitleKey { UserDefaults.standard.removeObject(forKey: discTitleKey) }
        reporter?.cancel()
        reporter = nil
        guard reportedStart else { return }
        let stopped = makeReport(.stopped, ended: true)
        reportedStart = false
        if let stopped { enqueue(stopped, as: .stopped) }
    }

    private func finishCurrent() {
        openingDiscMenu = false
        let wasInMenu = discMenu?.atStartup == true
        discMenu?.stop()
        discMenu = nil
        suspendedMenu?.stop()
        suspendedMenu = nil
        let startedDisc = !wasInMenu && stream?.isDisc == true && engine.state.isActive
        reporter?.cancel()
        reporter = nil
        let stopped = reportedStart || startedDisc ? makeReport(.stopped, ended: engine.state == .ended && engine.isPlayingFeature) : nil
        reportedStart = false
        engine.stop()
        item = nil
        siblings = []
        nextSeason = []
        previousFinale = nil
        episodesTask?.cancel()
        episodesTask = nil
        stream = nil
        localURL = nil
        isDiscFolder = false
        featurePosition = nil
        subtitleTask?.cancel()
        ticker?.cancel()
        nextPreparationTask?.cancel()
        seekFeedbackTask?.cancel()
        nextPreparationTask = nil
        seekFeedbackTask = nil
        preparedNext = nil
        seekFeedback = nil
        ticker = nil
        resetSentenceTracking()
        subtitleOptions = []
        primarySubtitle = nil
        secondarySubtitle = nil
        primaryCues = []
        secondaryCues = []
        bitmapLearningSubtitle = nil
        usesBitmapSubtitleRecognition = false
        lastRecognizedBitmapCueID = nil
        subtitleNote = nil
        translationNote = nil
        translatedCues = [:]
        if let stopped { enqueue(stopped, as: .stopped) }
    }

    /// 剩余多少秒时开始准备下一集。太早会白取直链、占用起播带宽，直链也可能在用到之前过期。
    private static let nextPreparationLeadSeconds: Double = 5 * 60

    /// 当前集至少还能连续播放十秒，或已经缓存到片尾，才把带宽让给下一集。
    static func hasBufferForNextItem(_ ranges: [BufferedRange], at time: Double, duration: Double, rate: Double) -> Bool {
        guard time < duration else { return false }
        let target = min(duration, time + 10 * max(1, rate))
        return ranges.contains { $0.lowerBound <= time && $0.upperBound >= target }
    }

    private var canPrepareNextItem: Bool {
        let duration = engine.duration > 0 ? engine.duration : (durationHint ?? 0)
        return engine.state == .playing && !engine.isWaitingForMedia
            && duration - engine.currentTime <= Self.nextPreparationLeadSeconds
            && Self.hasBufferForNextItem(engine.bufferedRanges, at: engine.currentTime, duration: duration, rate: engine.rate)
    }

    /// 当前集快播完时提前解析下一集，并利用空闲网络连接按码率预取开头约 8 秒。
    private func prepareNextItem(generation: UInt64) {
        nextPreparationTask?.cancel()
        preparedNext = nil
        guard let client = client?.forPreloading(), let serverID, let next = nextItem else { return }
        nextPreparationTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, generation == self.loadGeneration else { return }
                if self.canPrepareNextItem { break }
            }
            guard let self, !Task.isCancelled, generation == self.loadGeneration else { return }
            do {
                async let itemRequest = client.item(next.id)
                async let infoRequest = client.playbackInfo(itemID: next.id,
                                                            startSeconds: next.resumePositionSeconds,
                                                            profile: profile)
                let (item, info) = try await (itemRequest, infoRequest)
                guard !Task.isCancelled, generation == loadGeneration else { return }
                let stream = try client.resolveOriginalStream(itemID: item.id, info: info)
                preparedNext = PreparedPlayback(serverID: serverID, item: item, stream: stream,
                                                startAt: item.resumePositionSeconds, isPrewarmed: false)
                guard canPrepareNextItem else { return }
                let warmed = await NativePlayerEngine.prewarm(url: stream.url, httpHeaders: client.playbackHTTPHeaders,
                                                             bitrate: stream.mediaSource.bitrate)
                guard !Task.isCancelled, generation == loadGeneration,
                      preparedNext?.item.id == item.id else { return }
                preparedNext?.isPrewarmed = warmed
                log.info("下一集准备完成 \(item.id, privacy: .public) 预热 \(warmed, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                log.debug("下一集准备失败 \(next.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: 字幕

    /// 详情页与学习窗口共用选轨规则，只读片源信息，不下载字幕。
    nonisolated static func learningSubtitles(from source: MediaSourceInfo) -> (options: [SubtitleOption], primary: SubtitleOption?) {
        let options = learningSubtitleOptions(from: source)
        let english = options.filter(\.isEnglish)
        let primary = english.first { $0.isText && !$0.title.lowercased().contains("sdh") }
            ?? english.first(where: \.isText) ?? english.first ?? options.first
        return (options, primary)
    }

    /// 只准备学习字幕的选项，识别和读取等到学习窗口打开后再启动。
    private func loadSubtitles(source: MediaSourceInfo) {
        engine.setNativeSubtitlesVisible(true)
        let (options, primary) = Self.learningSubtitles(from: source)
        subtitleOptions = options
        primarySubtitle = primary?.isText == true ? primary : nil
        bitmapLearningSubtitle = primary?.isText == false ? primary : nil
        secondarySubtitle = nil
        updateLearningActivity()
    }

    func performLearningCommand(_ command: CommandID) -> Bool {
        guard isLearningPanelVisible else { return false }
        switch command {
        case .toggleLoop:
            guard isLearningActive, !primaryCues.isEmpty else { return false }
            toggleLoop()
        case .toggleTranslation:
            subtitleMode = subtitleMode == .bilingual ? .primaryOnly : .bilingual
        case .cycleDisplay:
            let modes = SubtitleMode.allCases
            subtitleMode = modes[(modes.firstIndex(of: subtitleMode)! + 1) % modes.count]
        default: return false
        }
        return true
    }

    func setLearningPanelVisible(_ visible: Bool) {
        guard isLearningPanelVisible != visible else { return }
        isLearningPanelVisible = visible
        updateLearningActivity()
    }

    private var isLearningActive: Bool { isLearningPanelVisible && subtitleMode != .off }

    private func updateLearningActivity() {
        guard isLearningActive else {
            subtitleTask?.cancel()
            engine.pauseBitmapSubtitleRecognition()
            return
        }
        guard let item, let stream else { return }
        let primary = primarySubtitle
        if primary == nil {
            if let bitmap = bitmapLearningSubtitle {
                enableBitmapSubtitleRecognition(language: bitmap.language)
            } else {
                subtitleNote = "这个片源没有字幕"
            }
        } else if primaryCues.isEmpty {
            disableBitmapSubtitleRecognition()
            subtitleNote = "正在读取字幕…"
            selectSubtitles(primary: primary, secondary: secondarySubtitle, itemID: item.id, sourceID: stream.mediaSource.id)
        } else if let secondary = secondarySubtitle, secondary.isText, secondaryCues.isEmpty {
            selectSubtitles(primary: primary, secondary: secondary, itemID: item.id, sourceID: stream.mediaSource.id)
        }
        if subtitleMode == .bilingual { prepareBilingualSubtitles() }
        if subtitleMode == .bilingual, let secondary = secondarySubtitle, !secondary.isText,
           let primary = learningPrimarySubtitle {
            if !usesBitmapSubtitleRecognition { enableBitmapSubtitleRecognition(language: primary.language) }
            engine.setLearningCompanionSubtitle(secondary.id, language: secondary.language)
        } else {
            engine.setLearningCompanionSubtitle(nil)
        }
    }

    func selectPrimarySubtitle(_ option: SubtitleOption?) {
        guard let item, let stream else { return }
        if option != learningPrimarySubtitle {
            resetSentenceTracking()
            primaryCues = []
            translatedCues = [:]
            disableBitmapSubtitleRecognition()
        }
        bitmapLearningSubtitle = option?.isText == false ? option : nil
        selectSubtitles(primary: option?.isText == true ? option : nil, secondary: secondarySubtitle,
                        itemID: item.id, sourceID: stream.mediaSource.id)
        updateLearningActivity()
    }

    func selectSecondarySubtitle(_ option: SubtitleOption?) {
        guard let item, let stream else { return }
        selectSubtitles(primary: primarySubtitle, secondary: option, itemID: item.id, sourceID: stream.mediaSource.id)
        if option != nil { subtitleMode = .bilingual }
        else if subtitleMode == .bilingual { subtitleMode = .primaryOnly }
        updateLearningActivity()
    }

    private func prepareBilingualSubtitles() {
        guard isLearningActive, secondarySubtitle == nil, let item, let stream else { return }
        let chinese = subtitleOptions.filter { $0.isChinese && $0 != learningPrimarySubtitle }
        if let chinese = chinese.first(where: \.isText) ?? chinese.first {
            translationNote = chinese.isText ? "正在读取原片中文字幕…" : "正在识别原片中文字幕…"
            selectSubtitles(primary: primarySubtitle, secondary: chinese,
                            itemID: item.id, sourceID: stream.mediaSource.id)
        } else {
            translationNote = "等待英文字幕后生成中文…"
        }
    }

    var needsSystemTranslation: Bool {
        let isEnglish = primarySubtitle?.isEnglish ?? bitmapLearningSubtitle?.isEnglish ?? false
        return isLearningActive && subtitleMode == .bilingual && secondarySubtitle == nil && isEnglish && !primaryCues.isEmpty
    }

    var systemTranslationID: String? {
        needsSystemTranslation ? "\(loadGeneration)|\(primarySubtitle?.id ?? bitmapLearningSubtitle?.id ?? -1)" : nil
    }

    var translationCacheURL: URL? {
        guard let client, let item, let stream, let track = learningPrimarySubtitle else { return nil }
        return Self.subtitleCacheFile(account: client.account, itemID: item.id, sourceID: stream.mediaSource.id,
                                      streamIndex: track.id).appendingPathExtension("en-zh-Hans.v1.jsonl")
    }

    /// 先还原缓存，再按需启动系统翻译。图片字幕会随播放继续增加。
    func prepareSystemTranslation() async -> Bool {
        guard let id = systemTranslationID, let file = translationCacheURL else { return false }
        let saved = await TranslationCache.shared.read(file)
        guard !Task.isCancelled, id == systemTranslationID else { return false }
        translatedCues.merge(saved) { current, _ in current }
        translationNote = nil
        return primarySubtitle == nil || primaryCues.contains { translatedCues[$0] == nil }
    }

    /// 英文轨没有配套中文时按句翻译，优先当前句及附近句子，并沿用原时间轴。
    func translateSubtitles(using translator: TranslationSession) async {
        guard let id = systemTranslationID, let file = translationCacheURL else { return }
        var additions: [SubtitleCue: String] = [:]
        defer {
            if !additions.isEmpty { Task { [additions] in await TranslationCache.shared.append(additions, to: file) } }
        }
        translationNote = "正在准备中文翻译，首次使用可能需要下载语言包…"
        do {
            while !Task.isCancelled, id == systemTranslationID {
                let anchor = activeLine.flatMap { primaryCues.indices.contains($0) ? $0 : nil } ?? 0
                let pending = primaryCues.indices.filter { translatedCues[primaryCues[$0]] == nil }
                    .sorted { abs($0 - anchor) < abs($1 - anchor) }.prefix(8)
                if pending.isEmpty {
                    translationNote = nil
                    if primarySubtitle != nil { return }
                    try await Task.sleep(for: .milliseconds(300))
                    continue
                }
                translationNote = "正在生成中文字幕…"
                let batch = Dictionary(uniqueKeysWithValues: pending.map { (String($0), primaryCues[$0]) })
                let requests = pending.map {
                    TranslationSession.Request(sourceText: primaryCues[$0].text, clientIdentifier: String($0))
                }
                for try await response in translator.translate(batch: requests) {
                    guard !Task.isCancelled, id == systemTranslationID else { return }
                    guard let key = response.clientIdentifier, let cue = batch[key], primaryCues.contains(cue) else { continue }
                    translatedCues[cue] = response.targetText
                    additions[cue] = response.targetText
                }
                await TranslationCache.shared.append(additions, to: file)
                additions.removeAll()
            }
        } catch {
            guard !Task.isCancelled, id == systemTranslationID else { return }
            translationNote = "中文翻译未完成，请切回英文后再试"
            log.error("系统字幕翻译失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    func translation(for cue: SubtitleCue) -> String? {
        // 系统译文和英文逐句对应，不能用时间重叠去匹配持续时间较长的图形字幕。
        if secondarySubtitle == nil { return translatedCues[cue] }
        if secondarySubtitle?.isText == false {
            return secondaryCues.filter { $0.range.overlaps(cue.range) }
                .min { abs($0.range.start.ms - cue.range.start.ms) < abs($1.range.start.ms - cue.range.start.ms) }?.text
        }
        return secondaryCues.filter { $0.range.overlaps(cue.range) }
            .max { $0.range.overlapDuration(with: cue.range) < $1.range.overlapDuration(with: cue.range) }?.text
    }

    func selectPlaybackSubtitle(_ id: Int?) {
        engine.selectSubtitle(id)
    }

    private nonisolated static func normalizedSubtitleLanguage(_ language: String?) -> String? {
        guard let value = language?.lowercased() else { return nil }
        if value == "eng" || value == "en" || value.hasPrefix("en-") { return "en" }
        if ["chi", "zho", "zh", "chs", "cht"].contains(value) || value.hasPrefix("zh-") { return "zh" }
        return value
    }

    private func enableBitmapSubtitleRecognition(language: String?) {
        usesBitmapSubtitleRecognition = true
        lastRecognizedBitmapCueID = nil
        subtitleNote = "正在识别图形字幕…"
        engine.setBitmapSubtitleRecognitionEnabled(true, language: language, trackID: learningPrimarySubtitle?.id)
        startTicker()
    }

    private func disableBitmapSubtitleRecognition() {
        guard usesBitmapSubtitleRecognition else { return }
        usesBitmapSubtitleRecognition = false
        lastRecognizedBitmapCueID = nil
        engine.setBitmapSubtitleRecognitionEnabled(false)
    }

    private func selectSubtitles(primary: SubtitleOption?, secondary: SubtitleOption?, itemID: String, sourceID: String) {
        if primary != primarySubtitle {
            translatedCues = [:]
            primaryCues = []
        }
        if secondary != secondarySubtitle {
            secondaryCues = []
            lastCompanionCueID = nil
            lastCompanionCueCount = 0
        }
        primarySubtitle = primary
        secondarySubtitle = secondary
        subtitleTask?.cancel()
        guard isLearningActive else { return }
        subtitleTask = Task { [weak self] in
            guard let self, let client = self.client else { return }
            async let p = Self.fetchCues(client, itemID, sourceID, primary)
            async let s = Self.fetchCues(client, itemID, sourceID, secondary)
            let (primaryResult, secondaryResult) = await (p, s)
            guard !Task.isCancelled else { return }
            if primary != nil { self.primaryCues = primaryResult ?? [] }
            if secondary?.isText == true {
                self.secondaryCues = secondaryResult ?? []
                self.translationNote = self.secondaryCues.isEmpty ? "中文字幕读取失败，请在字幕设置中换一条" : nil
            }
            if primary != nil {
                self.subtitleNote = primaryResult == nil ? "学习字幕读取失败，视频原字幕不受影响"
                    : primaryResult?.isEmpty == true ? "学习字幕无法解析，视频原字幕不受影响" : nil
            }
            self.log.info("字幕 主 \(self.primaryCues.count) 条 副 \(self.secondaryCues.count) 条")
            self.startTicker()
        }
    }

    private nonisolated static func fetchCues(_ client: EmbyClient, _ itemID: String, _ sourceID: String,
                                              _ option: SubtitleOption?) async -> [SubtitleCue]? {
        guard let option, option.isText else { return [] }
        let file = subtitleCacheFile(account: client.account, itemID: itemID, sourceID: sourceID, streamIndex: option.id)
        return await SubtitleCueCache.shared.cues(file: file) {
            try? await client.subtitleText(itemID: itemID, mediaSourceID: sourceID, streamIndex: option.id)
        }
    }

    nonisolated static func prefetchSubtitles(client: EmbyClient, itemID: String, source: MediaSourceInfo) async {
        let options = textSubtitleOptions(from: source)
        let english = options.first { $0.isEnglish }
        _ = await fetchCues(client, itemID, source.id, english ?? options.first)
    }

    private nonisolated static func textSubtitleOptions(from source: MediaSourceInfo) -> [SubtitleOption] {
        learningSubtitleOptions(from: source).filter(\.isText)
    }

    private nonisolated static func learningSubtitleOptions(from source: MediaSourceInfo) -> [SubtitleOption] {
        let textCodecs: Set<String> = ["srt", "subrip", "ass", "ssa", "vtt", "webvtt", "mov_text", "tx3g"]
        return source.subtitleStreams.compactMap { stream in
            guard let index = stream.index, stream.isForced != true else { return nil }
            let codec = stream.codec?.lowercased() ?? ""
            return SubtitleOption(id: index, title: stream.displayTitle ?? stream.title ?? stream.language ?? "字幕 \(index)",
                                  language: stream.language, isText: stream.isTextSubtitleStream ?? textCodecs.contains(codec), isForced: false)
        }
    }

    private nonisolated static func subtitleCacheFile(account: EmbyAccount, itemID: String, sourceID: String, streamIndex: Int) -> URL {
        // 不同媒体库可能使用相同的条目编号和流编号。
        let server = account.serverID ?? account.serverURL.absoluteString
        let key = "\(server)|\(account.userID)|\(itemID)|\(sourceID)|\(streamIndex)"
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".srt"
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ELEnglish/Subtitles", isDirectory: true)
            .appendingPathComponent(name)
    }

    // MARK: 句子

    private var now: MediaTime { MediaTime(seconds: engine.absoluteTime) }

    /// 手动定位或换轨后，不能把旧句的结束误当成循环或暂停的触发点。
    private func resetSentenceTracking() {
        currentLine = nil
        activeLine = nil
        pausedAfterLine = nil
        loopPass = 1
    }

    /// 跟踪当前句，并负责单句循环：到句尾就跳回句首，满 loopTimes 遍后继续往下播。
    private func startTicker() {
        ticker?.cancel()
        guard !primaryCues.isEmpty || !secondaryCues.isEmpty || usesBitmapSubtitleRecognition else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isLearningActive, self.usesBitmapSubtitleRecognition { self.syncRecognizedBitmapSubtitles() }
                if self.isLearningActive, self.subtitleMode == .bilingual { self.syncCompanionSubtitles() }
                if self.engine.isSeeking {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let t = self.now
                let looping = self.isLearningActive && self.loopEnabled
                if looping, let line = self.currentLine, self.primaryCues.indices.contains(line),
                   self.engine.state == .playing, t >= self.primaryCues[line].range.end {
                    if self.loopPass < self.loopTimes {
                        self.loopPass += 1
                        await self.engine.seek(to: self.primaryCues[line].range.start.seconds, exact: true)
                        continue
                    }
                    self.loopPass = 1
                    // 句间空档里 currentLine 会保留上一句，不清掉的话下一拍又从第 1 遍开始循环。
                    self.currentLine = nil
                }
                var heldLine = self.isLearningActive && self.engine.state == .paused ? self.pausedAfterLine : nil
                if self.isLearningActive, !self.loopEnabled, self.pauseAfterSentence, let line = self.currentLine,
                   self.primaryCues.indices.contains(line), self.pausedAfterLine != line,
                   self.engine.state == .playing, t >= self.primaryCues[line].range.end {
                    self.pausedAfterLine = line
                    heldLine = line
                    self.engine.pauseAtSentenceEnd(self.primaryCues[line].range.end.seconds)
                }
                // 两句紧挨时暂停点已在下一句，仍要让“重播本句”指向刚听完的那句。
                let index = heldLine ?? self.primaryCues.index(at: t) ?? (looping ? self.currentLine : nil)
                if index != self.currentLine {
                    #if DEBUG
                    NSLog("当前句 %@ 时间 %.1f", index.map(String.init) ?? "-", t.seconds)
                    #endif
                    self.currentLine = index
                    self.pausedAfterLine = nil
                    if !looping { self.loopPass = 1 }
                }
                let active = index
                    ?? self.primaryCues.latestIndex(atOrBefore: t)
                    ?? self.primaryCues.indices.first
                if active != self.activeLine { self.activeLine = active }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private static func mergeRecognized(_ recognized: [RecognizedNativeSubtitleCue],
                                        into existing: [SubtitleCue]) -> [SubtitleCue] {
        var merged = Dictionary(existing.map { (SentenceID.derive(start: $0.range.start, text: $0.text), $0) },
                                uniquingKeysWith: { _, latest in latest })
        for cue in recognized {
            let range = TimeRange(start: MediaTime(seconds: cue.startTime), end: MediaTime(seconds: cue.endTime))
            merged[SentenceID.derive(start: range.start, text: cue.text)] = SubtitleCue(range: range, text: cue.text)
        }
        var sorted = merged.values.sorted { $0.range.start < $1.range.start }
        for i in sorted.indices {
            let next = i + 1 < sorted.count ? sorted[i + 1].range.start : nil
            sorted[i].range = sorted[i].range.learningRange(next: next)
        }
        return sorted
    }

    private func syncRecognizedBitmapSubtitles() {
        guard primarySubtitle == nil else { return }
        let recognized = engine.recognizedSubtitleCues
        if recognized.isEmpty {
            subtitleNote = engine.isRecognizingBitmapSubtitles ? "正在识别图形字幕…" : "等待下一句字幕…"
            return
        }
        guard recognized.last?.id != lastRecognizedBitmapCueID || recognized.count != lastRecognizedBitmapCueCount else { return }
        lastRecognizedBitmapCueID = recognized.last?.id
        lastRecognizedBitmapCueCount = recognized.count
        primaryCues = Self.mergeRecognized(recognized, into: primaryCues)
        if primaryCues.isEmpty {
            subtitleNote = engine.isRecognizingBitmapSubtitles ? "正在识别图形字幕…" : "等待下一句图形字幕…"
        } else {
            subtitleNote = nil
        }
    }

    private func syncCompanionSubtitles() {
        guard secondarySubtitle?.isText == false else { return }
        let recognized = engine.recognizedCompanionSubtitleCues
        guard !recognized.isEmpty,
              recognized.last?.id != lastCompanionCueID || recognized.count != lastCompanionCueCount else { return }
        lastCompanionCueID = recognized.last?.id
        lastCompanionCueCount = recognized.count
        secondaryCues = Self.mergeRecognized(recognized, into: secondaryCues)
        translationNote = nil
    }

    /// 当前句；两句之间的空档里算作上一句。
    private var anchorLine: Int? {
        if let currentLine, primaryCues.indices.contains(currentLine) { return currentLine }
        return primaryCues.latestIndex(atOrBefore: now)
    }

    func jump(toLine index: Int) {
        guard primaryCues.indices.contains(index) else { return }
        jump(to: primaryCues[index].range.start.seconds, line: index)
    }

    private func jump(to position: Double, line: Int?) {
        jumpGeneration &+= 1
        let generation = jumpGeneration
        currentLine = line
        activeLine = line
        loopPass = 1
        pausedAfterLine = nil
        Task {
            guard generation == jumpGeneration else { return }
            if engine.state == .ended { return await replay(from: position) }
            await engine.seek(to: position, exact: true)
            guard generation == jumpGeneration else { return }
            if engine.state != .playing { engine.play() }
        }
    }

    func previousSentence() {
        guard let line = anchorLine else { return seek(by: -5) }
        // 句子刚开头时回到上一句，否则回到本句开头。
        let started = now.ms - primaryCues[line].range.start.ms
        jump(toLine: started > 1200 ? line : max(line - 1, 0))
    }

    func nextSentence() {
        guard !primaryCues.isEmpty else { return seek(by: 5) }
        if let pausedAfterLine, engine.state == .paused {
            jump(toLine: min(pausedAfterLine + 1, primaryCues.count - 1))
            return
        }
        let t = now
        let next = primaryCues.firstIndex { $0.range.start > t } ?? primaryCues.count - 1
        jump(toLine: next)
    }

    func replaySentence() {
        guard let line = anchorLine else { return seek(by: -5) }
        jump(toLine: line)
    }

    /// 快捷键用：在「关」和「3 遍」之间切换。
    func toggleLoop() {
        loopMode = loopEnabled ? .off : .three
        flash(loopEnabled ? "单句循环 \(loopTimes) 遍" : "关闭单句循环")
    }

    var previousItem: EmbyItem? {
        guard let item, let i = siblings.firstIndex(where: { $0.id == item.id }) else { return nil }
        return i > 0 ? siblings[i - 1] : previousFinale
    }

    // MARK: 控制

    func openDiscMenu(atStartup: Bool = false) {
        guard hasDiscMenu, discMenu == nil, let url = stream?.url ?? localURL,
              engine.state.isActive else { return }
        if let menu = suspendedMenu {
            suspendedMenu = nil
            if menu.reopen() {
                discMenu = menu
                return
            }
            menu.stop()
        }
        let menu = DiscMenuPlayer(primary: engine, atStartup: atStartup) { [weak self] message in
            if let menu = self?.discMenu, menu.suspended { self?.suspendedMenu = menu }
            self?.discMenu = nil
            self?.rememberDiscTitle()
            if let message { self?.flash(message) }
        }
        discMenu = menu
        menu.start(url: url, headers: client?.playbackHTTPHeaders ?? [:])
    }

    // MARK: 原盘标题

    /// 用户选择的影片版本按片源保存，续播时回到同一版本。
    private var discTitleKey: String? {
        guard let serverID, let stream, stream.isDisc else { return nil }
        return "disc.title.\(serverID).\(stream.mediaSource.id)"
    }

    private func rememberDiscTitle() {
        guard !isStudyPlayback, let discTitleKey, let title = engine.selectedDiscTitleID, engine.isPlayingFeature else { return }
        if title == 0 { UserDefaults.standard.removeObject(forKey: discTitleKey) }
        else { UserDefaults.standard.set(title, forKey: discTitleKey) }
    }

    // 第一次打开就指定续播版本，让探测和音轨记忆都对准实际播放的标题。
    private func savedDiscTitle(at start: Double?) -> Int? {
        guard let discTitleKey else { return nil }
        guard let start, start > 0 else {
            if !isStudyPlayback { UserDefaults.standard.removeObject(forKey: discTitleKey) }
            return nil
        }
        let title = UserDefaults.standard.integer(forKey: discTitleKey)
        return title > 0 ? title : nil
    }

    func selectDiscTitle(_ id: Int) {
        guard id != engine.selectedDiscTitleID else { return }
        jumpGeneration &+= 1
        let generation = jumpGeneration
        let resume = featurePosition?.title == id ? featurePosition?.seconds : nil
        Task { await openDiscTitle(id, at: resume, generation: generation) }
    }

    private func openDiscTitle(_ id: Int, at position: Double?, generation: UInt64) async {
        guard generation == jumpGeneration else { return }
        if engine.isPlayingFeature, let current = engine.selectedDiscTitleID {
            let duration = engine.discTitles.first { $0.id == current }?.duration ?? engine.duration
            featurePosition = (current, engine.resumePosition, duration)
        }
        guard await engine.selectDiscTitle(id) else {
            if generation == jumpGeneration { flash("无法打开所选标题") }
            return
        }
        guard generation == jumpGeneration else { return }
        if let position, position > 0 { await engine.seek(to: position, exact: true) }
        guard generation == jumpGeneration else { return }
        engine.play()
        rememberDiscTitle()
    }

    func togglePlay() {
        if engine.state == .ended {
            Task { await replay() }
            return
        }
        let willPause = engine.state == .playing
        engine.togglePlay()
        if reportedStart {
            send(.progress(event: willPause ? "Pause" : "Unpause", paused: willPause))
        }
    }

    func seek(by seconds: Double) {
        if engine.state == .ended {
            let target = engine.currentTime + seconds
            if seconds < 0 { Task { await replay(from: target) } }
            return
        }
        resetSentenceTracking()
        engine.skip(by: seconds)
        let direction: SeekFeedback.Direction = seconds < 0 ? .backward : .forward
        let amount = max(1, Int(abs(seconds).rounded()))
        if let current = seekFeedback, current.direction == direction {
            seekFeedback = SeekFeedback(direction: direction, seconds: current.seconds + amount)
        } else {
            seekFeedback = SeekFeedback(direction: direction, seconds: amount)
        }
        seekFeedbackTask?.cancel()
        seekFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(850))
            guard !Task.isCancelled else { return }
            self?.seekFeedback = nil
            self?.seekFeedbackTask = nil
        }
    }

    static let rateSteps: [Double] = [0.5, 0.6, 0.7, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]

    func stepRate(up: Bool) {
        let steps = Self.rateSteps
        let next = up ? steps.first { $0 > engine.rate + 0.001 } : steps.last { $0 < engine.rate - 0.001 }
        setRate(next ?? engine.rate)
    }

    func setRate(_ rate: Double) {
        engine.rate = rate
        flash(String(format: "速度 %g×", rate))
    }

    func changeVolume(by delta: Float) {
        setVolume(engine.volume + delta)
        flash("音量 \(Int((engine.volume * 100).rounded()))%")
    }

    func setVolume(_ volume: Float) {
        engine.volume = min(max(volume, 0), 1)
        engine.isMuted = false
        Self.saveAudio(of: engine)
    }

    func toggleMute() {
        engine.isMuted.toggle()
        Self.saveAudio(of: engine)
        flash(engine.isMuted ? "静音" : "取消静音")
    }

    // MARK: 音量偏好

    private static let volumeKey = "player.volume"
    private static let mutedKey = "player.muted"

    /// 重启 App 后沿用上次的音量和静音状态。
    static func restoreAudio(of engine: NativePlayerEngine) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: volumeKey) != nil { engine.volume = defaults.float(forKey: volumeKey) }
        engine.isMuted = defaults.bool(forKey: mutedKey)
    }

    private static func saveAudio(of engine: NativePlayerEngine) {
        UserDefaults.standard.set(engine.volume, forKey: volumeKey)
        UserDefaults.standard.set(engine.isMuted, forKey: mutedKey)
    }

    func flash(_ message: String) {
        hud = message
        hudTask?.cancel()
        hudTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.hud = nil
        }
    }

    // MARK: 上报

    private enum Report {
        case start
        case progress(event: String?, paused: Bool? = nil)
        case stopped
    }

    /// 播完、切换片源和关窗都由会话处理，不依赖窗口是否在显示。
    private func observePlayback(generation: UInt64) {
        guard generation == loadGeneration else { return }
        let state = withObservationTracking {
            engine.state
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePlayback(generation: generation) }
        }
        if state == .ended { handleEnded(); return }
        if state.isFailed { reporter?.cancel(); return }
        guard !isStudyPlayback, state == .playing, client != nil, !reportedStart else { return }
        reportedStart = true
        send(.start)
        reporter = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.loadGeneration == generation, self.reportedStart else { return }
                self.send(.progress(event: "TimeUpdate"))
            }
        }
    }

    private func send(_ kind: Report) {
        guard let report = makeReport(kind) else { return }
        enqueue(report, as: kind)
    }

    /// 共用播放器的开始和停止严格按序发送。前一条还在路上时，最多保留一条待发进度。
    private(set) static var pendingReport: Task<Void, Never>?
    @ObservationIgnored private var queuedProgress: (PlaybackReport, Report)?

    private func enqueue(_ report: PlaybackReport, as kind: Report) {
        if case .progress = kind {
            let alreadyQueued = queuedProgress != nil
            queuedProgress = (report, kind)
            if alreadyQueued { return }
        } else if case .stopped = kind {
            queuedProgress = nil
        }
        let previous = Self.pendingReport
        let generation = loadGeneration
        Self.pendingReport = Task {
            await previous?.value
            if case .progress = kind {
                guard generation == loadGeneration, reportedStart, let latest = queuedProgress else { return }
                queuedProgress = nil
                await transmit(latest.0, as: latest.1)
            } else {
                await transmit(report, as: kind)
            }
        }
    }

    private func makeReport(_ kind: Report, ended: Bool = false) -> PlaybackReport? {
        guard !isStudyPlayback, let item, let stream else { return nil }
        var paused = engine.state != .playing
        var event: String?
        if case .progress(let e, let p) = kind {
            event = e
            if let p { paused = p }
        }
        let extra = engine.isPlayingFeature ? nil : featurePosition
        let duration = extra?.duration
            ?? (engine.duration.isFinite && engine.duration > 0 ? engine.duration : durationHint)
        // 连按快进后立即关窗时，播放时钟还停在旧帧。仅停止上报采用已选定的续播位置。
        let position = if case .stopped = kind { engine.resumePosition } else { engine.absoluteTime }
        let report = PlaybackReport(
            itemId: item.id, mediaSourceId: stream.mediaSource.id, playSessionId: stream.playSessionID,
            positionSeconds: extra?.seconds ?? position,
            isPaused: paused, isMuted: engine.isMuted, playMethod: stream.method, playbackRate: engine.rate,
            eventName: event, durationSeconds: stream.isDisc ? duration : nil)
        if case .start = kind { return report }
        client?.saveDiscProgress(report, stream: stream, ended: ended)
        return report
    }

    /// 停止上报结束后刷新「继续观看」，离线时也能读到本机原盘进度。
    static let watchProgressDidChange = Notification.Name("PlaybackSession.watchProgressDidChange")

    private func transmit(_ report: PlaybackReport, as kind: Report) async {
        guard let client else { return }
        // 整次上报（包括重试和原盘进度修正）共用一个时限，避免慢请求挡住下一部的开始。
        let sending = Task {
            try await sendReport(report, as: kind, client: client)
        }
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(1500))
            sending.cancel()
        }
        defer { timeout.cancel() }
        do {
            try await sending.value
        } catch {
            log.error("进度上报失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func sendReport(_ report: PlaybackReport, as kind: Report, client: EmbyClient) async throws {
        switch kind {
        case .start: try await client.reportPlaybackStart(report)
        case .progress: try await client.reportPlaybackProgress(report)
        case .stopped:
            defer { NotificationCenter.default.post(name: Self.watchProgressDidChange, object: nil) }
            try await client.reportPlaybackStopped(report)
        }
    }
}

extension TimeRange {
    /// 部分图形字幕用 UInt32.max 毫秒表示结束时间未知。下一句尚未出现时先给四秒。
    func learningRange(next: MediaTime? = nil) -> TimeRange {
        guard end.seconds - start.seconds >= Double(UInt32.max - 1) / 1000 else { return self }
        let limit = start + MediaTime(ms: 4000)
        return TimeRange(start: start, end: next.flatMap { $0 > start ? min($0, limit) : nil } ?? limit)
    }
}

/// 一条可选的字幕轨。
struct SubtitleOption: Identifiable, Hashable, Sendable {
    /// 片源里的流序号。
    let id: Int
    let title: String
    let language: String?
    let isText: Bool
    let isForced: Bool

    var isEnglish: Bool {
        // “und”表示语言未标注，和没有语言字段一样只能看标题。
        guard let l = language?.lowercased(), l != "und" else { return title.lowercased().contains("english") }
        return l == "eng" || l == "en" || l.hasPrefix("en-")
    }

    var isChinese: Bool {
        guard let l = language?.lowercased() else { return title.contains("中") }
        return ["chi", "zho", "zh", "chs", "cht"].contains(l) || l.hasPrefix("zh-")
    }
}

/// 学习窗口的显示方式，不改变播放器选择的原字幕。
enum SubtitleMode: String, CaseIterable, Identifiable {
    case bilingual = "双语"
    case primaryOnly = "仅英文"
    case blurPrimary = "遮挡英文"
    case off = "关闭"

    var id: String { rawValue }

    /// 分段控件里用的短名字。
    var short: String {
        switch self {
        case .bilingual: "双语"
        case .primaryOnly: "英文"
        case .blurPrimary: "遮挡"
        case .off: "隐藏"
        }
    }
}

enum LoopMode: String, CaseIterable, Identifiable {
    case off = "关", three = "3 遍", five = "5 遍", forever = "一直"

    var id: String { rawValue }

    var times: Int {
        switch self {
        case .off: 1
        case .three: 3
        case .five: 5
        case .forever: .max
        }
    }
}
