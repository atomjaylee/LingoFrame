import AetherEngine
import struct AetherEngine.SubtitleCue
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import LearningCore
import Metal
import Observation
import os
import PlaybackCore
import QuartzCore
import Synchronization

/// 保留引擎给出的错误类别，未知情况继续显示原始错误。
public enum PlaybackFailureReason: Sendable, Equatable {
    case network, accessDenied, missing, busy, unsupported, certificate, storage

    init?(_ info: PlaybackErrorInfo) {
        switch info.kind {
        case .sourceRefused:
            switch info.underlyingCode {
            case 401, 403: self = .accessDenied
            case 404: self = .missing
            case 429, 503: self = .busy
            default: return nil
            }
        case .sourceRateLimited: self = .busy
        case .sourceCertificateRejected: self = .certificate
        case .storageExhausted: self = .storage
        case .hlsFormatUnsupported, .dolbyVisionRequiresHardware, .demuxedAudioLiveUnsupported:
            self = .unsupported
        default:
            guard info.underlyingDomain == NSURLErrorDomain, let code = info.underlyingCode,
                  [URLError.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                   .notConnectedToInternet, .dnsLookupFailed].contains(where: { $0.rawValue == code }) else { return nil }
            self = .network
        }
    }
}

public struct NativeSubtitleImage: Identifiable, @unchecked Sendable {
    public let id: Int
    public let cgImage: CGImage
    public let position: CGRect
    public let canvasSize: CGSize

    public init(id: Int, cgImage: CGImage, position: CGRect, canvasSize: CGSize) {
        self.id = id
        self.cgImage = cgImage
        self.position = position
        self.canvasSize = canvasSize
    }

    public func frame(in videoRect: CGRect) -> CGRect {
        guard canvasSize.width > 0 else {
            return CGRect(
                x: videoRect.minX + position.minX * videoRect.width,
                y: videoRect.minY + position.minY * videoRect.height,
                width: position.width * videoRect.width,
                height: position.height * videoRect.height)
        }
        let scale = videoRect.width / canvasSize.width
        return CGRect(
            x: videoRect.minX + position.minX * canvasSize.width * scale,
            y: videoRect.midY + (position.minY * canvasSize.height - canvasSize.height / 2) * scale,
            width: position.width * canvasSize.width * scale,
            height: position.height * canvasSize.height * scale)
    }
}

/// 原盘里的一个标题。编号 0 是最长的正片。
public struct DiscTitleOption: Identifiable, Equatable, Sendable {
    public let id: Int
    public let duration: Double
}

public struct DiscChapterOption: Identifiable, Equatable, Sendable {
    public let id: Int
    public let start: Double
}

/// 直解视频使用源时间戳送显。断流时播放时钟可能空转，但画面不可能超过最后送出的帧。
struct DirectVideoFrames: Sendable {
    private(set) var generation: UInt64 = 0
    private var latest: Double?
    private var lastArrival = 0.0

    mutating func invalidate() { latest = nil }

    /// 返回是否进入新一代队列。清空后不再接收上一次播放迟到的帧。
    mutating func record(_ time: Double, generation: UInt64, now: Double) -> Bool {
        guard time.isFinite, generation >= self.generation else { return false }
        let changed = generation > self.generation
        guard changed || latest != nil || generation == 0 else { return false }
        self.generation = generation
        latest = max(0, time)
        lastArrival = now
        return changed
    }

    func sample(clock: Double, now: Double) -> (position: Double, waiting: Bool) {
        guard let latest, clock > latest + 0.08 else { return (clock, false) }
        return (latest, now - lastArrival >= 0.5 && clock - latest >= 0.4)
    }
}

/// 只统计引擎从片源读入的字节，避免把本机转发给系统播放器的速度当成网速。
struct SourceReadMeter {
    private var last: (bytes: Int64, time: Double)?

    mutating func sample(bytes: Int64?, now: Double) -> Double? {
        defer { last = bytes.map { ($0, now) } }
        guard let last, let bytes, bytes > 0, bytes >= last.bytes, now > last.time else { return nil }
        return Double(bytes - last.bytes) / (now - last.time)
    }
}

@MainActor
@Observable
public final class NativePlayerEngine: PlaybackCore.PlaybackEngine, SegmentPlayer, @unchecked Sendable {
    struct NativeCue: Sendable {
        var id: Int
        var startTime: Double
        var endTime: Double
        var text: String?
        var assEvent: String?
        var image: NativeSubtitleImage?
    }

    let backend: AetherEngine
    private let forReviewClip: Bool
    // 在加载时读取一次，换轨、跳转和原盘菜单都沿用本次选择。
    @ObservationIgnored private(set) var audioOutputMode = AudioOutputMode.compatible

    @ObservationIgnored private var playbackActivity: NSObjectProtocol?
    public private(set) var state: PlaybackCore.PlaybackState = .idle {
        didSet {
            guard state != oldValue else { return }
            if state == .playing {
                playbackActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Pixon playback")
            } else if let playbackActivity {
                ProcessInfo.processInfo.endActivity(playbackActivity)
                self.playbackActivity = nil
            }
        }
    }
    public var failureReason: PlaybackFailureReason? {
        guard state.isFailed, let info = backend.errorInfo else { return nil }
        if info.kind == .vodSourceFailed && remotePlayback { return .network }
        return PlaybackFailureReason(info)
    }
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var bufferedRanges: [BufferedRange] = []
    public private(set) var sourceBytesPerSecond: Double?
    @ObservationIgnored private var readMeter = SourceReadMeter()
    private var backendSeeking = false
    /// 直解的时钟到达目标后，暂停画面可能还在等新帧。此时仍向用户显示定位状态。
    public var isSeeking: Bool {
        backendSeeking || (followsDirectFrames && state.isActive && previousPictureGeneration != nil)
    }
    private var backendBuffering = false
    private var waitingForFrame = false
    public var isBuffering: Bool { backendBuffering || (state == .playing && waitingForFrame) }
    /// 起播后 AVPlayer 还没真正走起来的预滚阶段。引擎此时已把状态记为播放中，
    /// 这段等待也会被算作缓冲，界面应当把它当作加载而不是中途断粮。
    public private(set) var isPrerolling = false
    public private(set) var presentationSize: CGSize = .zero
    // 片源规格独立于屏幕的显示模式和实际输出的声道数。
    public private(set) var sourceVideoFormat: VideoFormat = .sdr
    public private(set) var sourceVideoCodec: String?
    public private(set) var sourceVideoFrameRate: Double?
    private var sourceAudioTracks: [TrackInfo] = []
    public var selectedAudioTrack: TrackInfo? { sourceAudioTracks.first { $0.id == selectedAudioID } }
    public private(set) var audioOptions: [TrackOption] = []
    public private(set) var selectedAudioID: Int?
    public private(set) var subtitleOptions: [TrackOption] = []
    public private(set) var selectedSubtitleID: Int?
    public private(set) var discTitles: [DiscTitleOption] = []
    public private(set) var selectedDiscTitleID: Int?
    public var isBluRay: Bool { backend.selectedDiscTitle?.playlist != nil }
    public private(set) var discChapters: [DiscChapterOption] = []
    public private(set) var videoDescription: String?
    public private(set) var nativeSubtitleDescription: String?
    private var subtitleText: String?
    private var subtitleImages: [NativeSubtitleImage] = []
    private nonisolated let videoFrames = Mutex(DirectVideoFrames())
    private nonisolated let keyframes = Mutex(KeyframeLanding())
    @ObservationIgnored private var followsDirectFrames = false
    @ObservationIgnored private var frameHold: Task<Void, Never>?
    private var previousPictureGeneration: UInt64?
    private var waitingForPicture: Bool { backendSeeking || previousPictureGeneration != nil }
    public var currentSubtitleText: String? { waitingForPicture ? nil : subtitleText }
    public var currentSubtitleImages: [NativeSubtitleImage] { waitingForPicture ? [] : subtitleImages }
    public private(set) var hasStyledSubtitleTrack = false
    public var usesOriginalSubtitleStyle = true {
        didSet {
            configureASSRenderer()
            updateSubtitle(at: subtitleTime)
        }
    }
    public private(set) var recognizedSubtitleCues: [RecognizedNativeSubtitleCue] = []
    public private(set) var recognizedCompanionSubtitleCues: [RecognizedNativeSubtitleCue] = []
    public private(set) var isRecognizingBitmapSubtitles = false
    public private(set) var startupMilliseconds: Double?
    public private(set) var startupStage = "未开始"

    /// 初次加载、跳到未缓存位置或播放中断粮时，界面都应明确告诉用户正在等待数据。
    public var isWaitingForMedia: Bool {
        // 内核会先进入播放状态，等画面开始走才结束预滚。两者之间不要收起加载提示。
        state == .loading || (state == .playing && isPrerolling) || isSeeking || isBuffering
    }

    public var rate: Double = 1 {
        didSet { backend.setRate(Float(rate)) }
    }

    public var volume: Float = 1 {
        didSet {
            if !(0...1).contains(volume) {
                volume = volume > 1 ? 1 : 0
                return
            }
            if !isMuted { backend.volume = volume }
        }
    }

    public var isMuted = false {
        didSet { backend.volume = isMuted ? 0 : volume }
    }

    public var absoluteTime: Double { currentTime }

    /// 切到花絮或菜单时，画面可能还停在跳转前。记住用户刚刚选中的正片位置。
    public var resumePosition: Double { pendingSkipTarget ?? seekTarget ?? currentTime }

    /// 当前播放的是影片本身。导演剪辑版等接近正片长度的标题也算，花絮不算。
    public var isPlayingFeature: Bool { selectedDiscTitleID.map(isFeature) ?? true }

    func isFeature(_ title: Int) -> Bool {
        guard title != 0, let main = discTitles.first(where: { $0.id == 0 }),
              let duration = discTitles.first(where: { $0.id == title })?.duration else { return true }
        return duration >= main.duration * 0.6
    }

    /// 正片正在使用的远程原盘，打开菜单时共用。
    @ObservationIgnored private var discSource: RemoteDiscSource?
    @ObservationIgnored private var audioMemory: AudioMemory?
    @ObservationIgnored private var discOptions: LoadOptions?

    private struct AudioChange {
        var id: Int
        var remember: Bool
        let title: Int?
        let tracks: [TrackInfo]
    }

    // 原生播放器可能在换轨完成后才发出临时的 0 秒。暂停位置保留到播放或主动跳转。
    @ObservationIgnored private var pausedAudioPosition: Double?
    @ObservationIgnored private var pendingAudio: AudioChange?
    var isChangingAudio: Bool { pendingAudio != nil }
    @ObservationIgnored private var audioRebuild: Task<Void, Never>?
    @ObservationIgnored private var discOpening: Task<RemoteDiscSource?, Never>?

    func shareDiscSource() -> RemoteDiscSource? {
        discSource?.retain()
        return discSource
    }

    private func keepDiscSource(_ source: RemoteDiscSource?) {
        source?.retain()
        discSource?.release()
        discSource = source
    }

    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private var nativeCues: [NativeCue] = []
    @ObservationIgnored private var learningNativeCues: [NativeCue] = []
    @ObservationIgnored private var nativeSubtitlesVisible = true
    @ObservationIgnored private var subtitleChosenManually = false
    @ObservationIgnored private var bitmapRecognitionEnabled = false {
        didSet { backend.maximumSubtitleAdvanceSeconds = bitmapRecognitionEnabled ? 60 : 0 }
    }
    @ObservationIgnored private var bitmapRecognitionLanguage: String?
    @ObservationIgnored private var bitmapRecognitionTrackID: Int?
    @ObservationIgnored private var activeLearningSubtitleID: Int?
    @ObservationIgnored private var companionSubtitleID: Int?
    @ObservationIgnored private var cachedCompanionSubtitleID: Int?
    @ObservationIgnored private var companionSubtitleLanguage: String?
    @ObservationIgnored private var recognizedCompanionCueIDs: Set<Int> = []
    @ObservationIgnored private var learningScanPositions: [Int: Double] = [:]
    @ObservationIgnored private var recognizedBitmapCueIDs: Set<Int> = []
    @ObservationIgnored private var bitmapRecognitionGeneration: UInt64 = 0
    @ObservationIgnored private var bitmapRecognitionTask: Task<Void, Never>?
    @ObservationIgnored private var lastError: String?
    @ObservationIgnored private var assRenderer: ASSRenderQueue?
    @ObservationIgnored private var primaryMapping: Task<Void, Never>?
    @ObservationIgnored private var secondaryMapping: Task<Void, Never>?
    @ObservationIgnored private var assTrackID: Int?
    @ObservationIgnored private var assHeader: String?
    @ObservationIgnored private var assRenderSize: CGSize = .zero
    @ObservationIgnored private var assTimer: AnyCancellable?
    @ObservationIgnored private var subtitleClockSampleTime = CACurrentMediaTime()
    @ObservationIgnored private var pausedSubtitleTime: Double?
    @ObservationIgnored private var segmentGeneration: UInt64 = 0
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var pendingSkipTarget: Double?
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var remotePlayback = false
    @ObservationIgnored private var hardwarePreferred = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var startupStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var startupGeneration: UInt64?
    @ObservationIgnored private var startupContext = "直接加载"
    @ObservationIgnored private let log = Logger(subsystem: "app.elenglish", category: "startup")

    public init(forReviewClip: Bool = false) throws {
        self.forReviewClip = forReviewClip
        backend = try AetherEngine()
        // 普通播放跟随画面取字幕。默认提前一分钟读字幕，会把同一段远程视频再下载一次。
        backend.maximumSubtitleAdvanceSeconds = 0
        bindState()
    }

    /// 从用户发起播放时开始计时；冷启动会包含媒体服务请求，预热启动只包含播放器加载。
    public func beginStartupMeasurement(context: String) {
        startupStartedAt = .now
        startupGeneration = nil
        startupMilliseconds = nil
        startupStage = "准备片源"
        startupContext = context
    }

    // RX 560 上 1080p H.264 和 4K HEVC 均可能只有每秒十余帧，多核解码能跟上原盘帧率。
    nonisolated static func prefersDiscHardwareDecode(hdVideo: Bool, gpu: String? = MTLCreateSystemDefaultDevice()?.name,
                                                      processors: Int = ProcessInfo.processInfo.activeProcessorCount) -> Bool {
        !(hdVideo && gpu == "AMD Radeon RX 560" && processors >= 12)
    }

    public func load(_ source: PlaybackSource) async throws {
        try await load(source, preferDirectVideo: false)
    }

    public typealias SubtitleFile = (request: URLRequest, name: String?, language: String?, isForced: Bool)

    private func load(_ source: PlaybackSource, preferDirectVideo: Bool, memory: AudioMemory? = nil,
                      preferredAudioID: Int? = nil, title: Int? = nil, subtitles: [SubtitleFile] = []) async throws {
        try Task.checkCancellation()
        invalidatePlaybackTasks()
        audioMemory = memory
        discOptions = nil
        let generation = loadGeneration
        if startupStartedAt == nil { beginStartupMeasurement(context: "直接加载") }
        // 保留会话在起播前设置的识别开关，只清理上一段字幕的识别结果。
        resetBitmapSubtitleRecognition(disable: false)
        nativeCues = []
        learningNativeCues = []
        activeLearningSubtitleID = nil
        learningScanPositions = [:]
        lastError = nil
        hardwarePreferred = false
        subtitleChosenManually = false
        resetASSRenderer()
        remotePlayback = !source.url.isFileURL
        audioOutputMode = .current()
        state = .loading
        let url = source.url
        let folder = url.isFileURL ? await Task.detached { LocalDiscFolder(url) }.value : nil
        let discReader = await discReader(for: source, title: title ?? 0)
        // 预热或扫描目录时可能已经关窗或换片，旧任务不能再启动共用的播放器。
        guard generation == loadGeneration, !Task.isCancelled else {
            discReader?.close()
            throw CancellationError()
        }
        keepDiscSource(discReader?.source)
        // 引擎会让外部片长盖过光盘目录里的片长，切换标题后也一直沿用，所以原盘不传。
        let isDisc = folder != nil || DiscRangeReader.handles(url)
        let direct = preferDirectVideo && remotePlayback && !isDisc
        followsDirectFrames = direct && !forReviewClip
        let route = discReader.map { $0.source.videoRoute ?? .software } ?? .native
        var options = LoadOptions(
            httpHeaders: source.httpHeaders,
            audioBridgeMode: audioOutputMode.bridgeMode,
            preserveASSMarkup: true,
            declaredDurationSeconds: isDisc ? nil : source.durationHint,
            progressiveSegmentDelivery: true,
            autoplay: source.autoplay,
            preferredDecodePath: direct || route != .native ? .software : .automatic,
            escalatesToSoftwarePath: true)
        // 先注册所有外挂，再和片内字幕一起选择，避免先打开一条用不到的字幕。
        options.externalSubtitles = subtitles.compactMap { file in
            guard let url = file.request.url else { return nil }
            return ExternalSubtitleTrack(url: url, name: file.name, language: file.language,
                                         isForced: file.isForced, httpHeaders: file.request.allHTTPHeaderFields)
        }
        // 只调整原盘直接读取时的解码方式，保留原生路线和杜比视界的选择。
        options.softwarePathHardwareDecode = direct || (route == .accelerated &&
            Self.prefersDiscHardwareDecode(hdVideo: discReader?.source.allowsMulticoreDecode == true))
        // 播放内核在加载时确定缓存容量，切换设置不重启当前影片。
        let cacheLimit = PlaybackCacheLimit.current()
        discReader?.source.setCacheLimit(cacheLimit)
        cacheLimit.apply(to: &options, remoteDisc: remotePlayback && isDisc)
        // 默认只向前读约 40 秒。远程正片用内核允许的最长预读窗口，仍受上述磁盘额度限制。
        if remotePlayback && !forReviewClip { options.forwardBufferSegments = .max }
        // 续播读完索引就要跳到断点。缩短首次请求，避免把带宽继续用在片头。
        options.boundsResumedHeadFetch = remotePlayback && !isDisc && (source.startAt ?? 0) > 0
        // 和预探测读同样多，数据还在块缓存里，不用再下载一遍。
        if let discReader {
            options.probesize = discReader.source.probeBytes
        }
        // 首段下载完才能出画面，切短一些可以少等。
        if remotePlayback && !isDisc { options.vodSegmentDuration = 1 }
        // 进度条只在点击时按需取已有的缓存帧。
        if remotePlayback { options.generatesBackgroundScrubPreviews = false }
        do {
            if let discReader {
                discOptions = options
                try await loadDisc(discReader, position: source.startAt, options: options, audioID: discReader.source.audioID,
                                   title: title, anchor: discReader.source.needsAudioAnchor, generation: generation)
            } else if let folder {
                try await backend.load(source: .custom(folder), startPosition: source.startAt, options: options)
            } else {
                do {
                    try await backend.load(url: url, startPosition: source.startAt, options: options,
                                           audioSourceStreamIndex: preferredAudioID.flatMap(Int32.init(exactly:)),
                                           discTitleID: title)
                } catch AetherEngineError.dolbyVisionUnplayableOnSoftwarePath where direct {
                    // 服务器可能把杜比视界误标为 SDR，以片内信息为准。
                    guard generation == loadGeneration, !Task.isCancelled else { throw CancellationError() }
                    options.preferredDecodePath = .automatic
                    options.softwarePathHardwareDecode = false
                    try await backend.load(url: url, startPosition: source.startAt, options: options,
                                           audioSourceStreamIndex: preferredAudioID.flatMap(Int32.init(exactly:)),
                                           discTitleID: title)
                }
            }
            guard generation == loadGeneration, !Task.isCancelled else { throw CancellationError() }
            hardwarePreferred = options.softwarePathHardwareDecode
            restoreSubtitle()
            configureASSRenderer(force: true)
            startLearningSubtitleChannel()
            if source.autoplay { startWhenBuffered(openingVideo: !isDisc) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { throw CancellationError() }
            lastError = error.localizedDescription
            state = .failed(error.localizedDescription)
            startupStage = "加载失败"
            startupStartedAt = nil
            throw error
        }
    }

    // 有的蓝光画面从非零时间戳开始，首包音频又晚几秒。让画面先定位，避免内核用
    // 第一包音频重新定义影片起点，导致换轨时进度条跳到原盘的绝对时间。
    private func loadDisc(_ reader: DiscRangeReader, position: Double?, options: LoadOptions, audioID: Int?,
                          title: Int?, anchor: Bool, generation: UInt64) async throws {
        var loading = options
        if anchor { loading.autoplay = false }
        try await backend.load(source: .custom(reader), startPosition: anchor ? nil : position, options: loading,
                               audioSourceStreamIndex: audioID.flatMap(Int32.init(exactly:)), discTitleID: title)
        guard anchor else { return }
        guard generation == loadGeneration, !Task.isCancelled else { throw CancellationError() }
        await backend.seek(to: position ?? 0, exact: true)
        guard generation == loadGeneration, !Task.isCancelled else { throw CancellationError() }
        if state.isFailed { throw DiscRangeError.unavailable }
        if options.autoplay { backend.play() }
    }

    /// 远程 ISO 走自己的读取器，只解析一次跳转。打不开时返回 nil，由引擎按普通地址处理。
    private func discReader(for source: PlaybackSource, title: Int) async -> DiscRangeReader? {
        let url = source.url
        guard !url.isFileURL, DiscRangeReader.handles(url), !Task.isCancelled else { return nil }
        let target = audioMemory?.discTarget(title: title) ?? DiscAudioTarget(title: title)
        let opening = DiscRangeReader.open(url: url, headers: source.httpHeaders, target: target)
        discOpening = opening
        let disc = await withTaskCancellationHandler {
            await opening.value
        } onCancel: {
            opening.cancel()
        }
        if discOpening == opening { discOpening = nil }
        return disc.map { DiscRangeReader(source: $0, readsAhead: true) }
    }

    public func load(url: URL, id: String? = nil, startAt: Double? = nil, autoplay: Bool = true,
                     durationHint: Double? = nil, httpHeaders: [String: String] = [:],
                     preferDirectVideo: Bool = false, memory: AudioMemory? = nil,
                     preferredAudioID: Int? = nil, discTitleID: Int? = nil, subtitles: [SubtitleFile] = []) async throws {
        try await load(PlaybackSource(id: id ?? url.absoluteString, url: url, startAt: startAt,
                                      durationHint: durationHint, httpHeaders: httpHeaders,
                                      autoplay: autoplay), preferDirectVideo: preferDirectVideo, memory: memory,
                       preferredAudioID: preferredAudioID, title: discTitleID, subtitles: subtitles)
    }

    /// 预热多少秒的片源。引擎按 4 秒切段，AVPlayer 要等第一段写完、第二段开始才起播，
    /// 预热不够这么多就会在首帧之后停在「正在缓冲」。
    nonisolated static let prewarmSeconds: Double = 8
    /// 引擎的预热缓存总共只收 64 MB（头部加尾部），单次留出尾部的余量。
    nonisolated static let maximumPrewarmBytes = 56 * 1024 * 1024
    /// 和引擎默认的预热字节数一致。
    nonisolated static let minimumPrewarmBytes = 8 * 1024 * 1024

    /// 按码率换算预热字节数：码率未知时用引擎默认的 8 MB，4K 高码率片源最多 56 MB。
    nonisolated static func prewarmByteBudget(bitrate: Int?) -> Int {
        let minimum = minimumPrewarmBytes
        guard let bitrate, bitrate > 0 else { return minimum }
        let bytes = Int(Double(bitrate) * prewarmSeconds / 8)
        return min(max(bytes, minimum), maximumPrewarmBytes)
    }

    /// 续播只读一小段片头，原盘留到点击后再扫描。
    public nonisolated static func prewarmResume(url: URL, httpHeaders: [String: String]) async {
        guard !url.isFileURL, !DiscRangeReader.handles(url) else { return }
        _ = await AetherEngine.prewarm(url: url, httpHeaders: httpHeaders, byteBudget: 1024 * 1024)
    }

    /// 详情页先提交一小段，用户提前点击时取消后续大请求也不会丢掉片头。
    public nonisolated static func prewarmOpening(url: URL, httpHeaders: [String: String]) async {
        if !DiscRangeReader.handles(url) {
            let head = await AetherEngine.prewarm(url: url, httpHeaders: httpHeaders, byteBudget: 512 * 1024)
            guard !Task.isCancelled, head.isWarm, let size = head.contentLength, size > head.retainedBytes else { return }
        }
        await prewarm(url: url, httpHeaders: httpHeaders)
    }

    @discardableResult
    public nonisolated static func prewarm(url: URL, httpHeaders: [String: String] = [:], bitrate: Int? = nil) async -> Bool {
        if DiscRangeReader.handles(url) { return await DiscRangeReader.prewarm(url: url, headers: httpHeaders) }
        _ = await AetherEngine.prewarm(url: url, httpHeaders: httpHeaders,
                                       byteBudget: prewarmByteBudget(bitrate: bitrate))
        return AetherEngine.isPrewarmed(url: url)
    }

    public nonisolated static func isPrewarmed(url: URL) -> Bool {
        DiscRangeReader.handles(url) ? DiscPrewarmStore.shared.isReady(url) : AetherEngine.isPrewarmed(url: url)
    }

    public func play() {
        frameHold?.cancel()
        frameHold = nil
        pausedAudioPosition = nil
        backend.play()
    }
    public func pause() {
        if let frameHold {
            frameHold.cancel()
            self.frameHold = nil
            state = .paused
        }
        let pendingPicture = followsDirectFrames && state == .playing ? previousPictureGeneration : nil
        let generation = seekGeneration
        let position = resumePosition
        backend.pause()
        // 跳转时钟已落地、目标帧尚未送显时暂停，直解线程可能停在旧画面。
        // 仅在同一次定位仍未出图时补一次暂停定位，不启动播放，也不抢后续操作。
        guard let pendingPicture else { return }
        Task { [weak self] in
            try await Task.sleep(for: .milliseconds(300))
            guard let self, self.seekGeneration == generation, state == .paused,
                  !backendSeeking, previousPictureGeneration == pendingPicture else { return }
            await seek(to: position, exact: true)
        }
    }

    /// 断流时底层有时仍让时钟前进。仅在内核没有自己停表、也没有可播放数据时暂缓，
    /// 避免恢复后赶播。用户暂停、手动定位和切片都优先于自动恢复。
    private func holdForMissingVideo() {
        guard frameHold == nil, state == .playing, !backendBuffering, !isPrerolling,
              duration > currentTime + 1, !hasData(aheadOf: currentTime) else { return }
        let frozen = currentTime
        frameHold = Task { [weak self] in
            // 某些片源不公布缓存范围，不能一直停在这里等它。
            for _ in 0..<75 {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self else { return }
                if currentTime > frozen + 0.1 || hasData(aheadOf: frozen) { break }
            }
            guard let self, !Task.isCancelled else { return }
            frameHold = nil
            if state == .playing { backend.play() }
        }
        backend.pause()
    }

    private func hasData(aheadOf position: Double) -> Bool {
        bufferedRanges.contains { $0.lowerBound <= position && $0.upperBound >= position + 0.75 }
    }

    /// 句末停只固定字幕的取样时刻，不回退视频或改变续播位置。
    public func pauseAtSentenceEnd(_ end: Double) {
        let offset = externalSubtitleSelected || followsDirectFrames ? 0 : backend.sourceTime - currentTime
        pausedSubtitleTime = max(0, end - 0.001) + offset
        pause()
        updateSubtitle(at: subtitleTime)
    }

    /// 起播和跳转后各催一次。缓冲够用且系统仅在防卡顿时才播放，后续卡顿交还系统处理。
    private func startWhenBuffered(openingVideo: Bool = false, cachedClick: Bool = false) {
        startTask?.cancel()
        guard remotePlayback else { return }
        let began = ContinuousClock.now
        let landing = cachedClick && rate == 1 ? backend.currentAVPlayer?.currentTime() : nil
        // 普通远程视频先让系统优先准备第一秒。只改本次起播，不改变磁盘缓存和跳转的余量。
        let player = backend.currentAVPlayer
        let openingItem = openingVideo && player?.isExternalPlaybackActive == false ? player?.currentItem : nil
        let originalBuffer = openingItem?.preferredForwardBufferDuration ?? 0
        if originalBuffer > 1 { openingItem?.preferredForwardBufferDuration = 1 }
        startTask = Task { [weak self] in
            defer {
                if originalBuffer > 1 { openingItem?.preferredForwardBufferDuration = originalBuffer }
            }
            var prompted = false
            while began.duration(to: .now) < .seconds(15) {
                let early = landing != nil && began.duration(to: .now) < .milliseconds(350)
                do { try await Task.sleep(for: .milliseconds(early ? 6 : 50)) } catch { return }
                guard let self, !Task.isCancelled, let player = backend.currentAVPlayer else { return }
                if state == .loading || isSeeking { continue }
                guard state == .playing else { return }
                if player.timeControlStatus == .playing {
                    if openingItem != nil && isPrerolling { continue }
                    if early, let landing { Self.resumeCachedClick(player, at: landing) }
                    return
                }
                // 已缓存的片段仍要等目标画面解码完成，提前催播会错过音画就绪的时机。
                if early || prompted { continue }
                // 首帧已出现且缓冲有数据时，item.status 仍可能是 unknown，等到 ready 已经错过起播时机。
                guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      player.reasonForWaitingToPlay == .toMinimizeStalls,
                      let item = player.currentItem, item.status != .failed, !item.isPlaybackBufferEmpty else { continue }
                // 前半秒内就攒够 0.75 秒说明下载比播放快。慢线路和原盘保留原来的缓冲余量。
                let fast = began.duration(to: .now) <= .milliseconds(500)
                let minimum = discSource != nil ? 2.0 : (fast ? 0.75 : 1.25)
                guard Self.bufferedSeconds(of: item) >= minimum * max(1, rate) else { continue }
                player.playImmediately(atRate: Float(rate))
                guard openingItem != nil else { return }
                prompted = true
            }
        }
    }

    /// 系统已就绪但画面还停在落点时，缩短音画同步播放前的等待。播放已推进时不干预。
    private static func resumeCachedClick(_ player: AVPlayer, at landing: CMTime) {
        guard player.rate == 1, !player.isExternalPlaybackActive, player.automaticallyWaitsToMinimizeStalling,
              let item = player.currentItem, item.status == .readyToPlay,
              bufferedSeconds(of: item) >= 1, player.currentTime() == landing else { return }
        // 指定起播时刻前必须暂时关闭自动等待。调用后立即恢复，后续缺数据仍由系统缓冲。
        player.automaticallyWaitsToMinimizeStalling = false
        defer { player.automaticallyWaitsToMinimizeStalling = true }
        // 先清除原定的启动时刻，否则同速设置会被忽略。沿用已定位的时间，不发起第二次跳转。
        player.pause()
        let start = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 35, timescale: 1000)
        player.setRate(1, time: .invalid, atHostTime: start)
    }

    private static func bufferedSeconds(of item: AVPlayerItem) -> Double {
        let now = item.currentTime()
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            if range.containsTime(now) { return (range.end - now).seconds }
        }
        return 0
    }

    private func invalidatePlaybackTasks() {
        readMeter = SourceReadMeter()
        sourceBytesPerSecond = nil
        primaryMapping?.cancel()
        secondaryMapping?.cancel()
        pausedAudioPosition = nil
        pendingAudio = nil
        audioRebuild?.cancel()
        audioRebuild = nil
        discOpening?.cancel()
        discOpening = nil
        loadGeneration &+= 1
        seekGeneration &+= 1
        followsDirectFrames = false
        frameHold?.cancel()
        frameHold = nil
        videoFrames.withLock { $0.invalidate() }
        keyframes.withLock { $0.reset() }
        waitingForFrame = false
        previousPictureGeneration = nil
        pausedSubtitleTime = nil
        pendingSkipTarget = nil
        seekTarget = nil
        startTask?.cancel()
        cancelSegment()
    }

    public func stop() {
        invalidatePlaybackTasks()
        resetBitmapSubtitleRecognition(disable: true)
        backend.stop()
        state = .idle
        keepDiscSource(nil)
        discOptions = nil
        audioMemory = nil
        resetASSRenderer()
    }

    /// 切换原盘标题并等到可以播放。切换会从头打开新标题，音轨和字幕列表随之更新。
    @discardableResult
    public func selectDiscTitle(_ id: Int) async -> Bool {
        guard let expected = discTitles.first(where: { $0.id == id })?.duration else { return false }
        if selectedDiscTitleID == id { return true }
        invalidatePlaybackTasks()
        let generation = loadGeneration
        resetBitmapSubtitleRecognition(disable: false)
        resetASSRenderer()
        backend.selectTitle(id: id)
        for _ in 0..<600 {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            guard generation == loadGeneration else { return false }
            if case .failed = state { return false }
            if state == .idle { return false }
            // 标题编号先于时长更新，两者都到位后跳转才不会被旧时长截断。
            if selectedDiscTitleID == id, state == .playing || state == .paused,
               expected > 0 ? abs(duration - expected) < 1 : duration > 0 {
                configureASSRenderer(force: true)
                startLearningSubtitleChannel()
                subtitleChosenManually = false
                restoreSubtitle()
                let choices = audioMemory?.choices(title: id) ?? []
                let tracks = backend.audioTracks.map(AudioMemory.Track.init)
                if let saved = choices.lazy.compactMap({ $0.match(in: tracks) }).first,
                   saved != backend.activeAudioTrackIndex {
                    selectAudio(saved, remember: false)
                }
                return true
            }
        }
        return false
    }

    public func selectDiscChapter(_ id: Int) {
        pausedAudioPosition = nil
        seekGeneration &+= 1
        pendingSkipTarget = nil
        seekTarget = nil
        backend.selectChapter(id: id)
    }

    public func togglePlay() {
        state == .playing ? pause() : play()
    }

    /// 只在进度条手势中就近选帧。续播、字幕和固定步长快进仍直接调用 seek。
    public func scrub(to seconds: Double, dragged: Bool) async {
        if !dragged, state == .playing, let landing = cachedLanding(near: seconds) {
            await seek(to: landing, exact: false)
        } else if abs(seconds - currentTime) >= 30,
           !bufferedRanges.contains(where: { $0.lowerBound <= seconds && seconds < $0.upperBound }),
           let title = backend.selectedDiscTitle,
           let landing = discSource?.scrubLanding(at: seconds, title: title) {
            await seek(to: landing, exact: true)
        } else {
            await seek(to: seconds, exact: dragged)
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) async {
        guard !Task.isCancelled else { return }
        if frameHold != nil { play() }
        pausedAudioPosition = nil
        pendingSkipTarget = nil
        startTask?.cancel()
        seekGeneration &+= 1
        let generation = seekGeneration
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        seekTarget = target
        defer { if generation == seekGeneration && !isSeeking { seekTarget = nil } }

        // 蓝光和普通视频直接复用缓存，避免先解码预览图再跳到片段开头。DVD 保持原有行为。
        let dvd = backend.selectedDiscTitle?.titleSet != nil
        let cached = bufferedRanges.contains { $0.lowerBound <= target && target < $0.upperBound }
        if dvd, !exact, cached,
           backend.supportsCacheBackedStills,
           let preview = await backend.scrubPreviewFrame(
               atSeconds: target, refined: false, maxWidth: 16,
               isCancelled: { Task.isCancelled }
           ), generation == seekGeneration, !Task.isCancelled,
           preview.validRange?.contains(target) == true {
            await backend.seek(to: preview.actualSeconds)
            if generation == seekGeneration { startWhenBuffered() }
            return
        }

        guard generation == seekGeneration, !Task.isCancelled else { return }
        let cachedClick = !dvd && !exact && cached && state == .playing
        await backend.seek(to: target, exact: !dvd || exact)
        if generation == seekGeneration { startWhenBuffered(cachedClick: cachedClick) }
    }

    /// 点按缓存区时，落点离前一个关键帧太远就改到最近的关键帧。原盘有自己的时间轴和跳转规则。
    private func cachedLanding(near target: Double) -> Double? {
        guard backend.selectedDiscTitle == nil, backend.currentAVPlayer != nil,
              let range = bufferedRanges.first(where: { $0.lowerBound <= target && target < $0.upperBound }) else { return nil }
        let pixelRate = presentationSize.width * presentationSize.height * (sourceVideoFrameRate ?? 24)
        return keyframes.withLock {
            $0.landing(at: target, from: currentTime, duration: duration, pixelRate: pixelRate,
                       cached: range.lowerBound...range.upperBound)
        }
    }

    public func skip(by seconds: Double) {
        // 连按时累加还未执行的步长。用户随后直接拖动进度条时，以拖动位置为准。
        let target = max(0, resumePosition + seconds)
        let scheduled = pendingSkipTarget != nil
        pendingSkipTarget = duration > 0 ? min(target, duration) : target
        guard !scheduled else { return }
        let generation = seekGeneration
        Task { [weak self] in
            guard let self, generation == seekGeneration, let target = pendingSkipTarget else { return }
            await seek(to: target, exact: true)
        }
    }

    public func selectAudio(_ id: Int) { selectAudio(id, remember: true) }

    func selectAudio(_ id: Int, remember: Bool) {
        // 重建期间内核会清空轨道列表。沿用第一次点击前的列表，只保留最后一次选择。
        let tracks = pendingAudio?.tracks ?? backend.audioTracks
        guard tracks.contains(where: { $0.id == id }) else { return }
        selectedAudioID = id
        if pendingAudio != nil {
            pendingAudio?.id = id
            pendingAudio?.remember = remember
            return
        }
        if state == .paused { pausedAudioPosition = resumePosition }
        pendingAudio = AudioChange(id: id, remember: remember, title: selectedDiscTitleID, tracks: tracks)
        let generation = loadGeneration
        audioRebuild = Task { [weak self] in
            guard let self, generation == loadGeneration, !Task.isCancelled else { return }
            defer {
                if generation == loadGeneration {
                    pendingAudio = nil
                    audioRebuild = nil
                    selectedAudioID = backend.activeAudioTrackIndex
                }
            }
            while let pick = pendingAudio, let track = pick.tracks.first(where: { $0.id == pick.id }) {
                if backend.activeAudioTrackIndex != pick.id {
                    let incomplete = !DiscAudioTarget.complete(track)
                    let lostPosition = pausedAudioPosition.map { abs(backend.currentTime - $0) > 0.5 } ?? false
                    if incomplete || lostPosition, let source = discSource, let options = discOptions {
                        await rebuildAudio(pick.id, source: source, options: options,
                                           incomplete: incomplete, generation: generation)
                    } else {
                        backend.selectAudioTrack(index: pick.id)
                        guard await waitForAudio(pick.id, generation: generation) else { return }
                    }
                }
                guard generation == loadGeneration, !Task.isCancelled, !state.isFailed else { return }
                if pendingAudio?.id != pick.id { continue }
                guard backend.activeAudioTrackIndex == pick.id, state.isActive else { return }
                if pendingAudio?.remember == true {
                    audioMemory?.save(id: pick.id, tracks: pick.tracks.map(AudioMemory.Track.init), title: pick.title)
                }
                return
            }
        }
    }

    private func waitForAudio(_ id: Int, generation: UInt64) async -> Bool {
        // 内核的普通换轨接口只提交请求，等播放会话恢复之后才能处理下一次点击。
        for _ in 0..<1200 {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            guard generation == loadGeneration, !state.isFailed else { return false }
            guard backend.activeAudioTrackIndex == id, state.isActive else { continue }
            return true
        }
        return false
    }

    // 一次打开同时换线路和音轨。分开调用内核的两个切换接口会连续重建两次。
    private func rebuildAudio(_ id: Int, source: RemoteDiscSource, options: LoadOptions,
                              incomplete: Bool, generation: UInt64) async {
        let position = pausedAudioPosition ?? resumePosition
        let title = pendingAudio?.title ?? selectedDiscTitleID
        let subtitle = selectedSubtitleID
        let wasPlaying = state != .paused
        let previous = backend.activeAudioTrackIndex
        let nativeOnly = DiscAudioTarget.requiresNative(profile: backend.sourceDVProfile,
                                                        compatibility: backend.sourceDVBLCompatID)
        var next = options
        next.autoplay = wasPlaying
        if incomplete {
            next.preferredDecodePath = nativeOnly ? .automatic : .software
            next.softwarePathHardwareDecode = !nativeOnly && Self.prefersDiscHardwareDecode(hdVideo: source.allowsMulticoreDecode)
            if nativeOnly { next.probesize = nil }
        }
        for restoring in [false, true] {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            if restoring {
                next = options
                next.autoplay = wasPlaying
            }
            let wanted = restoring ? previous : id
            source.retain()
            let reader = DiscRangeReader(source: source, readsAhead: true)
            do {
                try await loadDisc(reader, position: position, options: next, audioID: wanted,
                                   title: title, anchor: incomplete && !nativeOnly && !restoring, generation: generation)
                guard generation == loadGeneration, !Task.isCancelled else { return }
                if !restoring, backend.activeAudioTrackIndex != id { continue }
                discOptions = next
                hardwarePreferred = next.softwarePathHardwareDecode
                applySubtitle(subtitle)
                startLearningSubtitleChannel()
                if next.autoplay { startWhenBuffered() }
                return
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                if restoring { state = .failed(error.localizedDescription) }
            }
        }
    }

    /// 外挂字幕由内核分配独立编号，和内嵌字幕共用选择、关闭及样式切换逻辑。
    public func addExternalSubtitle(_ request: URLRequest, name: String?, language: String?, isForced: Bool = false) {
        guard let url = request.url else { return }
        let track = ExternalSubtitleTrack(url: url, name: name, language: language,
                                          isForced: isForced, httpHeaders: request.allHTTPHeaderFields)
        discOptions?.externalSubtitles.append(track)
        backend.addExternalSubtitleTrack(track)
        if !subtitleChosenManually { restoreSubtitle() }
    }

    private func restoreSubtitle() {
        let tracks = backend.subtitleTracks
        let id: Int?
        if let audioMemory {
            id = audioMemory.subtitleID(in: tracks, title: selectedDiscTitleID)
        } else {
            id = SubtitleChoice.pick(tracks)
        }
        if id != selectedSubtitleID { applySubtitle(id) }
    }

    public func selectSubtitle(_ id: Int?) { selectSubtitle(id, remember: true) }

    func selectSubtitle(_ id: Int?, remember: Bool) {
        if remember {
            subtitleChosenManually = true
            audioMemory?.saveSubtitle(id, tracks: backend.subtitleTracks, title: selectedDiscTitleID)
        }
        applySubtitle(id)
    }

    private func applySubtitle(_ id: Int?) {
        if id != selectedSubtitleID {
            pausedSubtitleTime = nil
            if bitmapRecognitionTrackID == nil { resetBitmapSubtitleRecognition(disable: false) }
            primaryMapping?.cancel()
            nativeCues = []
            subtitleText = nil
            subtitleImages = []
        }
        selectedSubtitleID = id
        if let id { backend.selectSubtitleTrack(index: id) }
        else { backend.clearSubtitle() }
        configureASSRenderer()
        updateSubtitle(at: subtitleTime)
    }

    /// 图形字幕没有文本流时，按需启用本机 OCR；默认关闭，避免普通观影承担识别开销。
    public func setBitmapSubtitleRecognitionEnabled(_ enabled: Bool, language: String? = nil, trackID: Int? = nil) {
        guard enabled else {
            pauseBitmapSubtitleRecognition()
            resetBitmapSubtitleRecognition(disable: true)
            return
        }
        if bitmapRecognitionTrackID != trackID {
            pauseBitmapSubtitleRecognition()
            resetBitmapSubtitleRecognition(disable: false)
        }
        bitmapRecognitionTrackID = trackID
        bitmapRecognitionEnabled = true
        bitmapRecognitionLanguage = language
        startLearningSubtitleChannel()
        mergeDecodedTextSubtitleCues()
        scheduleBitmapSubtitleRecognition()
    }

    /// 学习窗口关闭时停止识别和独立取轨，保留结果供下次打开复用。
    public func pauseBitmapSubtitleRecognition() {
        bitmapRecognitionEnabled = false
        bitmapRecognitionGeneration &+= 1
        bitmapRecognitionTask?.cancel()
        bitmapRecognitionTask = nil
        isRecognizingBitmapSubtitles = false
        if activeLearningSubtitleID != nil { backend.clearSecondarySubtitle() }
        activeLearningSubtitleID = nil
    }

    /// 学习双语共用独立取轨通道，轮流补齐播放位置附近的原文和中文，视频轨保持不变。
    public func setLearningCompanionSubtitle(_ id: Int?, language: String? = nil) {
        guard companionSubtitleID != id else { return }
        let wasCompanion = activeLearningSubtitleID == companionSubtitleID && companionSubtitleID != nil
        companionSubtitleID = id
        companionSubtitleLanguage = language
        if let id, cachedCompanionSubtitleID != id {
            recognizedCompanionSubtitleCues = []
            recognizedCompanionCueIDs = []
            cachedCompanionSubtitleID = id
        }
        if let id { learningScanPositions[id] = nil }
        if wasCompanion {
            bitmapRecognitionGeneration &+= 1
            bitmapRecognitionTask?.cancel()
            bitmapRecognitionTask = nil
            isRecognizingBitmapSubtitles = false
            activeLearningSubtitleID = nil
            startLearningSubtitleChannel()
        } else {
            advanceLearningSubtitleChannel()
        }
    }

    private func startLearningSubtitleChannel() {
        guard bitmapRecognitionEnabled, let id = bitmapRecognitionTrackID,
              subtitleOptions.contains(where: { $0.id == id }),
              activeLearningSubtitleID == nil || !backend.isSecondarySubtitleActive else { return }
        activeLearningSubtitleID = id
        backend.selectSecondarySubtitleTrack(index: id)
    }

    private var recognizingCompanion: Bool {
        companionSubtitleID != nil && activeLearningSubtitleID == companionSubtitleID
    }

    private func advanceLearningSubtitleChannel() {
        guard bitmapRecognitionEnabled, !isRecognizingBitmapSubtitles, !learningNativeCues.isEmpty,
              let primary = bitmapRecognitionTrackID, let companion = companionSubtitleID,
              let active = activeLearningSubtitleID else { return }
        learningScanPositions[active] = currentTime
        let next = active == primary ? companion : primary
        if let position = learningScanPositions[next], abs(currentTime - position) < 8 { return }
        activeLearningSubtitleID = next
        backend.selectSecondarySubtitleTrack(index: next)
    }

    // 外挂文件从进度条零点计时，内嵌字幕跟随片源时间（蓝光可能从 600 秒开始）。
    private var externalSubtitleSelected: Bool {
        guard let selectedSubtitleID else { return false }
        return backend.subtitleTracks.first { $0.id == selectedSubtitleID }?.isExternal == true
    }

    /// 外挂字幕按毫秒计时，正好从片尾开始的下一句没有对应的画面。
    static func externalSubtitleTime(_ time: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, time >= duration else { return time }
        return max(0, duration - 0.001)
    }

    private var subtitleTime: Double {
        if let pausedSubtitleTime { return pausedSubtitleTime }
        if externalSubtitleSelected { return Self.externalSubtitleTime(currentTime, duration: duration) }
        return followsDirectFrames ? currentTime : backend.sourceTime
    }

    public func setNativeSubtitlesVisible(_ visible: Bool) {
        if visible != nativeSubtitlesVisible { assRenderer?.invalidateFrame() }
        nativeSubtitlesVisible = visible
        updateSubtitle(at: subtitleTime)
        updateASSTimer()
    }

    /// 按实际视频显示区域生成字幕图片，窗口缩放时保留原字幕相对视频的位置。
    public func setSubtitleRenderSize(_ size: CGSize) {
        guard assRenderSize != size else { return }
        assRenderer?.invalidateFrame()
        assRenderSize = size
        updateSubtitle(at: subtitleTime)
    }

    private func resetASSRenderer() {
        assTimer?.cancel()
        assTimer = nil
        assRenderer = nil
        assTrackID = nil
        assHeader = nil
        subtitleImages = []
        subtitleText = nil
    }

    private func configureASSRenderer(force: Bool = false) {
        let track = backend.subtitleTracks.first { $0.id == selectedSubtitleID }
        hasStyledSubtitleTrack = track.map { ["ass", "ssa"].contains($0.codec.lowercased()) } ?? false
        guard usesOriginalSubtitleStyle, hasStyledSubtitleTrack, let track,
              let header = track.assHeader ?? backend.sidecarASSHeader else {
            if assRenderer != nil { resetASSRenderer() }
            return
        }
        guard force || assTrackID != track.id || assHeader != header else { return }
        resetASSRenderer()
        assTrackID = track.id
        assHeader = header
        assRenderer = ASSRenderQueue(header: header, fonts: backend.fontAttachments) { [weak self] image in
            self?.subtitleImages = image.map { [$0] } ?? []
        }
        assRenderer?.cues = backend.subtitleCues
        renderASS(at: subtitleTime)
        updateASSTimer()
    }

    private func renderASS(at time: Double) {
        guard nativeSubtitlesVisible, let assRenderer, !isSeeking else { return }
        let size = assRenderSize == .zero ? presentationSize : assRenderSize
        assRenderer.render(at: time, size: size)
    }

    private func updateASSTimer() {
        let runs = assRenderer != nil && nativeSubtitlesVisible && state == .playing && !isSeeking && !isBuffering
        guard runs else {
            assTimer?.cancel()
            assTimer = nil
            renderASS(at: subtitleTime)
            return
        }
        guard assTimer == nil else { return }
        assTimer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            let elapsed = min(0.12, max(0, CACurrentMediaTime() - subtitleClockSampleTime))
            renderASS(at: subtitleTime + elapsed * rate)
        }
    }

    /// 直接播放时 libavcodec 可以调用 VideoToolbox。内核的 SW 标签只识别独立硬解器，不能证明走了软解。
    static func decoderDescription(path: PlaybackBackend, codec: String?, decoder: String?, hardwarePreferred: Bool) -> String {
        if path == .software, hardwarePreferred, let codec, ["h264", "hevc"].contains(codec.lowercased()),
           decoder?.hasSuffix("(SW)") == true {
            return "Apple 直接播放 / \(codec.uppercased())（硬解优先，实际方式未确认）"
        }
        return "Apple \(path.rawValue) / \(decoder ?? "检测中")"
    }

    public func diagnostics() -> PlaybackDiagnostics {
        let telemetry = backend.liveTelemetry
        return PlaybackDiagnostics(
            indicatedBitrate: backend.sourceVideoBitrate > 0 ? Double(backend.sourceVideoBitrate) : nil,
            observedBitrate: telemetry?.networkThroughputMbps.map { $0 * 1_000_000 },
            droppedFrames: telemetry?.droppedFrameCount,
            playbackType: Self.decoderDescription(path: backend.playbackBackend, codec: backend.sourceVideoCodecName,
                                                  decoder: backend.activeVideoDecoder, hardwarePreferred: hardwarePreferred),
            lastError: lastError,
            startupMilliseconds: startupMilliseconds,
            startupStage: startupStage)
    }

    public func play(_ range: TimeRange, rate: Double) async throws {
        try Task.checkCancellation()
        cancelSegment()
        let generation = segmentGeneration
        let previousRate = self.rate
        defer {
            if generation == segmentGeneration, self.rate != previousRate {
                self.rate = previousRate
            }
        }
        await seek(to: range.start.seconds, exact: true)
        guard generation == segmentGeneration else { throw CancellationError() }
        self.rate = rate
        play()
        try await withTaskCancellationHandler {
            while generation == segmentGeneration, currentTime < range.end.seconds {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
            guard generation == segmentGeneration else { throw CancellationError() }
            pause()
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, generation == segmentGeneration else { return }
                self.pause()
            }
        }
    }

    private func cancelSegment() {
        segmentGeneration &+= 1
    }

    @ObservationIgnored private var menuLabels: [Int: String] = [:]
    @ObservationIgnored private var readingMenuLabels = false

    func readMenuLabels(_ image: CGImage) {
        guard !readingMenuLabels, let title = backend.selectedDiscTitle,
              !title.streams.contains(where: { $0.kind == .subtitle && menuLabels[$0.pid] != nil }),
              let file = DiscMenuLabels.cacheFile(title) else { return }
        readingMenuLabels = true
        Task { [weak self] in
            let labels = await Task.detached(priority: .utility) {
                DiscMenuLabels.recognize(image, title: title, file: file)
            }.value
            guard let self else { return }
            readingMenuLabels = false
            guard backend.selectedDiscTitle == title, !labels.isEmpty else { return }
            updateTrackNames(title, labels: labels)
        }
    }

    private func updateTrackNames(_ title: TitleInfo?, labels: [Int: String]) {
        menuLabels = labels
        if pendingAudio == nil || !backend.audioTracks.isEmpty {
            audioOptions = TrackNames.options(backend.audioTracks, kind: .audio, streams: title?.streams ?? [], labels: labels)
        }
        subtitleOptions = TrackNames.options(backend.subtitleTracks, kind: .subtitle, streams: title?.streams ?? [], labels: labels)
        nativeSubtitleDescription = subtitleOptions.first { $0.id == selectedSubtitleID }?.title
    }

    private func bindState() {
        backend.diagnostics.$liveTelemetry.sink { [weak self] snapshot in
            guard let self, remotePlayback else { return }
            sourceBytesPerSecond = readMeter.sample(bytes: snapshot?.demuxerBytesFetched, now: CACurrentMediaTime())
        }.store(in: &cancellables)

        backend.$state.sink { [weak self] value in
            guard let self else { return }
            switch value {
            case .idle: state = .idle
            case .loading: state = .loading
            case .playing:
                pausedAudioPosition = nil
                state = .playing
                if pausedSubtitleTime != nil {
                    pausedSubtitleTime = nil
                    updateSubtitle(at: subtitleTime)
                }
            case .paused:
                if frameHold == nil { state = .paused }
            case .seeking: break
            case .ended: state = .ended
            case .error(let message): state = .failed(message); lastError = message
            }
            updateASSTimer()
        }.store(in: &cancellables)

        backend.$discTitles.sink { [weak self] titles in
            self?.discTitles = titles.map { DiscTitleOption(id: $0.id, duration: $0.durationSeconds) }
        }.store(in: &cancellables)
        backend.$selectedDiscTitle.sink { [weak self] title in
            self?.selectedDiscTitleID = title?.id
            self?.updateTrackNames(title, labels: title.flatMap(DiscMenuLabels.cacheFile).map(DiscMenuLabels.read) ?? [:])
        }.store(in: &cancellables)
        backend.$discChapters.sink { [weak self] chapters in
            self?.discChapters = chapters.map { DiscChapterOption(id: $0.id, start: $0.startSeconds) }
        }.store(in: &cancellables)

        backend.$startupProgress.compactMap { $0 }.sink { [weak self] progress in
            guard let self, let started = startupStartedAt else { return }
            if startupGeneration == nil { startupGeneration = progress.generation }
            guard startupGeneration == progress.generation else { return }
            let elapsed = Self.milliseconds(started.duration(to: .now))
            startupStage = Self.stageTitle(progress.stage)
            log.info("起播 \(self.startupContext, privacy: .public) \(self.startupStage, privacy: .public) \(elapsed, format: .fixed(precision: 0))ms")
            if progress.isComplete {
                startupMilliseconds = elapsed
                startupStartedAt = nil
                #if DEBUG
                NSLog("起播完成 %@ %.0fms", startupContext, elapsed)
                #endif
            }
        }.store(in: &cancellables)

        backend.clock.$currentTime.sink { [weak self] value in
            guard let self else { return }
            let sample = followsDirectFrames && !waitingForPicture && (state == .playing || state == .paused)
                ? videoFrames.withLock { $0.sample(clock: value, now: CACurrentMediaTime()) } : nil
            currentTime = pausedAudioPosition ?? sample?.position ?? value
            if waitingForFrame != (sample?.waiting == true) {
                waitingForFrame = sample?.waiting == true
                if waitingForFrame { holdForMissingVideo() }
                updateASSTimer()
            }
            advanceLearningSubtitleChannel()
            if externalSubtitleSelected || followsDirectFrames {
                subtitleClockSampleTime = CACurrentMediaTime()
                updateSubtitle(at: subtitleTime)
            }
        }.store(in: &cancellables)
        backend.clock.$sourceTime.sink { [weak self] time in
            guard let self, !externalSubtitleSelected, !followsDirectFrames else { return }
            subtitleClockSampleTime = CACurrentMediaTime()
            updateSubtitle(at: time)
        }.store(in: &cancellables)

        backend.$duration.sink { [weak self] in self?.duration = $0 }.store(in: &cancellables)
        // 直接播放的时钟会先跳到目标，旧画面要等新帧送到显示层才被替换。
        // 每次清空解码队列后只通知主线程一次，不让逐帧回调刷新界面。
        backend.setSoftwareVideoFrameTimeObserver { [weak self] frame in
            guard let self, videoFrames.withLock({
                $0.record(frame.presentation.seconds, generation: frame.generation, now: CACurrentMediaTime())
            }) else { return }
            Task { @MainActor [weak self] in
                guard let self, let previousPictureGeneration, frame.generation > previousPictureGeneration else { return }
                self.previousPictureGeneration = nil
                self.updateASSTimer()
            }
        }
        backend.setNativeVideoFrameTimeObserver { [weak self] frame in
            guard frame.isKeyframe, let self else { return }
            keyframes.withLock { $0.record(frame.item.seconds, epoch: frame.epoch) }
        }
        backend.seekEvents.sink { [weak self] event in
            guard let self, case .began = event.outcome else { return }
            pausedSubtitleTime = nil
            waitingForFrame = false
            previousPictureGeneration = backend.softwarePresentationTimebase == nil ? nil : videoFrames.withLock { $0.generation }
        }.store(in: &cancellables)
        backend.$isSeeking.removeDuplicates().sink { [weak self] seeking in
            if seeking {
                self?.assRenderer?.invalidateFrame()
                if self?.assRenderer != nil { self?.subtitleImages = [] }
            }
            self?.backendSeeking = seeking
            if !seeking { self?.seekTarget = nil }
            self?.updateASSTimer()
        }.store(in: &cancellables)
        backend.$isBuffering.removeDuplicates().sink { [weak self] in self?.backendBuffering = $0; self?.updateASSTimer() }.store(in: &cancellables)
        backend.$playbackPhase.map { $0 == .loading }.removeDuplicates()
            .sink { [weak self] in self?.isPrerolling = $0 }.store(in: &cancellables)
        backend.$residentRanges.sink { [weak self] ranges in
            self?.bufferedRanges = ranges.map { BufferedRange(lowerBound: $0.lowerBound, upperBound: $0.upperBound) }
        }.store(in: &cancellables)
        backend.$sourceVideoFormat.removeDuplicates().sink { [weak self] in
            self?.sourceVideoFormat = $0
        }.store(in: &cancellables)
        backend.$sourceVideoFrameRate.removeDuplicates().sink { [weak self] in
            self?.sourceVideoFrameRate = $0
        }.store(in: &cancellables)
        Publishers.CombineLatest3(backend.$sourceVideoWidth, backend.$sourceVideoHeight,
                                  backend.$sourceVideoCodecName)
            .sink { [weak self] width, height, codec in
                guard let self else { return }
                let displayWidth = Double(width) * backend.sourceVideoPixelAspectRatio
                presentationSize = width > 0 && height > 0 ? CGSize(width: displayWidth, height: Double(height)) : .zero
                sourceVideoCodec = codec
                videoDescription = codec.map { "\($0.uppercased()) \(width)×\(height)" }
            }.store(in: &cancellables)
        backend.$audioTracks.sink { [weak self] tracks in
            guard let self else { return }
            if tracks.isEmpty, pendingAudio != nil { return }
            sourceAudioTracks = tracks
            audioOptions = TrackNames.options(tracks, kind: .audio, streams: backend.selectedDiscTitle?.streams ?? [], labels: menuLabels)
        }.store(in: &cancellables)
        backend.$subtitleTracks.sink { [weak self] tracks in
            guard let self else { return }
            subtitleOptions = TrackNames.options(tracks, kind: .subtitle, streams: backend.selectedDiscTitle?.streams ?? [], labels: menuLabels)
            nativeSubtitleDescription = subtitleOptions.first { $0.id == selectedSubtitleID }?.title
            startLearningSubtitleChannel()
            configureASSRenderer()
        }.store(in: &cancellables)
        backend.$activeAudioTrackIndex.sink { [weak self] id in
            guard let self, pendingAudio == nil else { return }
            selectedAudioID = id
        }.store(in: &cancellables)
        backend.$activeSubtitleTrackIndex.sink { [weak self] id in
            guard let self else { return }
            selectedSubtitleID = id
            nativeSubtitleDescription = subtitleOptions.first(where: { $0.id == id })?.title
            configureASSRenderer()
        }.store(in: &cancellables)
        backend.$sidecarASSHeader.sink { [weak self] _ in
            Task { @MainActor in self?.configureASSRenderer() }
        }.store(in: &cancellables)
        backend.$subtitleCues.sink { [weak self] cues in
            self?.receiveCues(cues, learning: false)
        }.store(in: &cancellables)
        backend.$secondarySubtitleCues.sink { [weak self] cues in
            self?.receiveCues(cues, learning: true)
        }.store(in: &cancellables)
    }

    private func receiveCues(_ cues: [SubtitleCue], learning: Bool) {
        let id = learning ? activeLearningSubtitleID : selectedSubtitleID
        let isASS = backend.subtitleTracks.contains { $0.id == id && ["ass", "ssa"].contains($0.codec.lowercased()) }
        let previous = learning ? learningNativeCues : nativeCues
        if learning {
            secondaryMapping?.cancel()
        } else {
            primaryMapping?.cancel()
            assRenderer?.cues = cues
        }
        // 大文件的原样渲染和学习文本提取互不等待。小批增量保留同步更新，避免切轨时短暂显示旧对白。
        if isASS && cues.count > 256 {
            if learning {
                // 等新轨道的文本备好再继续轮换，避免把上一轨的对白合入当前语言。
                learningNativeCues = []
            } else {
                renderASS(at: subtitleTime)
            }
            let task = Task { [weak self] in
                let mapped = await Self.mapASS(cues, previous: previous)
                guard let self, !Task.isCancelled, id == (learning ? activeLearningSubtitleID : selectedSubtitleID) else { return }
                applyCues(mapped, learning: learning)
            }
            if learning { secondaryMapping = task } else { primaryMapping = task }
        } else {
            applyCues(Self.mapCues(cues, isASS: isASS, previous: previous), learning: learning)
        }
    }

    @concurrent
    private static func mapASS(_ cues: [SubtitleCue], previous: [NativeCue]) async -> [NativeCue] {
        mapCues(cues, isASS: true, previous: previous)
    }

    nonisolated static func mapCues(_ cues: [SubtitleCue], isASS: Bool, previous: [NativeCue]) -> [NativeCue] {
        var mapped: [NativeCue] = []
        mapped.reserveCapacity(cues.count)
        var byID: [Int: Int]?
        for (index, cue) in cues.enumerated() {
            if isASS, cues.count > 256, index.isMultiple(of: 256), Task.isCancelled { return [] }
            let event = isASS ? cue.text : nil
            if let event, !previous.isEmpty {
                // 正常追加按下标复用。跳转导致前插时，改按 ID 找回原对白，仍需核对原文和时间。
                if byID == nil, index < previous.count, previous[index].id != cue.id {
                    byID = [:]
                    for i in previous.indices { byID?[previous[i].id] = i }
                }
                let i = byID?[cue.id] ?? index
                if previous.indices.contains(i) {
                    let old = previous[i]
                    if old.id == cue.id, old.startTime == cue.startTime, old.endTime == cue.endTime, old.assEvent == event {
                        mapped.append(old)
                        continue
                    }
                }
            }
            let image: NativeSubtitleImage? = if case .image(let value) = cue.body {
                NativeSubtitleImage(id: cue.id, cgImage: value.cgImage, position: value.position, canvasSize: value.canvasSize)
            } else { nil }
            let text = event.map(SubtitleParser.plainASSDialogue) ?? cue.text
            mapped.append(NativeCue(id: cue.id, startTime: cue.startTime, endTime: cue.endTime,
                                    text: text, assEvent: event, image: image))
        }
        return mapped
    }

    private func applyCues(_ mapped: [NativeCue], learning: Bool) {
        if learning { learningNativeCues = mapped }
        else {
            nativeCues = mapped
            updateSubtitle(at: subtitleTime)
        }
        mergeDecodedTextSubtitleCues()
        scheduleBitmapSubtitleRecognition()
        advanceLearningSubtitleChannel()
    }

    /// Emby 偶尔把可解码的文本轨标成图形轨；内核已经拿到文字时直接复用，不再多跑 OCR。
    private func mergeDecodedTextSubtitleCues() {
        guard bitmapRecognitionEnabled else { return }
        let companion = recognizingCompanion
        let existing = companion ? recognizedCompanionSubtitleCues : recognizedSubtitleCues
        var merged = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for cue in bitmapRecognitionTrackID == nil ? nativeCues : learningNativeCues {
            guard let text = cue.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            merged[cue.id] = RecognizedNativeSubtitleCue(
                id: cue.id, startTime: cue.startTime, endTime: cue.endTime, text: text)
            if companion { recognizedCompanionCueIDs.insert(cue.id) }
            else { recognizedBitmapCueIDs.insert(cue.id) }
        }
        let result = merged.values.sorted { $0.startTime < $1.startTime }
        if companion {
            if result != recognizedCompanionSubtitleCues { recognizedCompanionSubtitleCues = result }
        } else if result != recognizedSubtitleCues { recognizedSubtitleCues = result }
    }

    private func scheduleBitmapSubtitleRecognition() {
        guard bitmapRecognitionEnabled, !isRecognizingBitmapSubtitles else { return }
        let now = currentTime
        let companion = recognizingCompanion
        let completed = companion ? recognizedCompanionCueIDs : recognizedBitmapCueIDs
        // 重新取轨会给同一句字幕分配新 ID，按时间复用识别结果，避免反复识别同一张字幕图。
        let cached = companion ? recognizedCompanionSubtitleCues : recognizedSubtitleCues
        let recognizedStarts = Set(cached.map { Int64(($0.startTime * 1_000).rounded()) })
        let pending = (bitmapRecognitionTrackID == nil ? nativeCues : learningNativeCues)
            .filter { $0.image != nil && !completed.contains($0.id)
                && !recognizedStarts.contains(Int64(($0.startTime * 1_000).rounded())) }
            .sorted {
                let aFuture = $0.endTime >= now
                let bFuture = $1.endTime >= now
                if aFuture != bFuture { return aFuture }
                return abs($0.startTime - now) < abs($1.startTime - now)
            }
        guard !pending.isEmpty else { return }
        bitmapRecognitionGeneration &+= 1
        let generation = bitmapRecognitionGeneration
        let language = companion ? companionSubtitleLanguage : bitmapRecognitionLanguage
        isRecognizingBitmapSubtitles = true
        bitmapRecognitionTask = Task { [weak self] in
            guard let self else { return }
            for cue in pending {
                guard !Task.isCancelled, generation == bitmapRecognitionGeneration,
                      let image = cue.image?.cgImage else { break }
                let text = await BitmapSubtitleRecognizer.recognize(image, language: language)
                guard !Task.isCancelled, generation == bitmapRecognitionGeneration else { break }
                if companion { recognizedCompanionCueIDs.insert(cue.id) }
                else { recognizedBitmapCueIDs.insert(cue.id) }
                guard let text else { continue }
                let item = RecognizedNativeSubtitleCue(
                    id: cue.id, startTime: cue.startTime, endTime: cue.endTime, text: text)
                if companion {
                    let index = recognizedCompanionSubtitleCues.firstIndex { $0.startTime > item.startTime }
                        ?? recognizedCompanionSubtitleCues.endIndex
                    recognizedCompanionSubtitleCues.insert(item, at: index)
                } else {
                    let index = recognizedSubtitleCues.firstIndex { $0.startTime > item.startTime }
                        ?? recognizedSubtitleCues.endIndex
                    recognizedSubtitleCues.insert(item, at: index)
                }
            }
            guard generation == bitmapRecognitionGeneration else { return }
            isRecognizingBitmapSubtitles = false
            bitmapRecognitionTask = nil
            scheduleBitmapSubtitleRecognition()
            advanceLearningSubtitleChannel()
        }
    }

    private func resetBitmapSubtitleRecognition(disable: Bool) {
        bitmapRecognitionGeneration &+= 1
        bitmapRecognitionTask?.cancel()
        bitmapRecognitionTask = nil
        recognizedBitmapCueIDs.removeAll()
        recognizedSubtitleCues = []
        recognizedCompanionSubtitleCues = []
        recognizedCompanionCueIDs = []
        learningScanPositions = [:]
        isRecognizingBitmapSubtitles = false
        if disable {
            bitmapRecognitionEnabled = false
            bitmapRecognitionLanguage = nil
            bitmapRecognitionTrackID = nil
            activeLearningSubtitleID = nil
            companionSubtitleID = nil
            cachedCompanionSubtitleID = nil
            companionSubtitleLanguage = nil
        }
    }

    private func updateSubtitle(at time: Double) {
        let time = pausedSubtitleTime ?? time
        guard nativeSubtitlesVisible else {
            if subtitleText != nil { subtitleText = nil }
            if !subtitleImages.isEmpty { subtitleImages = [] }
            return
        }
        if assRenderer != nil {
            subtitleText = nil
            renderASS(at: time)
            return
        }
        let active = nativeCues.filter { $0.startTime <= time && time < $0.endTime }
        let joined = active.compactMap(\.text).joined(separator: "\n")
        let text = joined.isEmpty ? nil : joined
        if subtitleText != text { subtitleText = text }
        let images = active.compactMap(\.image)
        if subtitleImages.map(\.id) != images.map(\.id) {
            subtitleImages = images
        }
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1_000_000_000_000_000
    }

    private nonisolated static func stageTitle(_ stage: StartupStage) -> String {
        switch stage {
        case .connecting: "连接片源"
        case .openingContainer: "打开容器"
        case .analyzingStreams: "分析轨道"
        case .preparingDisplay: "准备显示"
        case .selectingRoute: "选择播放路线"
        case .buildingSession: "建立播放会话"
        case .preparingPlayback: "准备播放"
        case .awaitingFirstFrame: "等待首帧"
        case .presenting: "首帧已显示"
        }
    }
}
