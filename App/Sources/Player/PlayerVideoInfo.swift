import Foundation
import MediaServerKit
import PlaybackKit

/// 播放窗口只读取当前版本的元数据，不请求其他片源，也不参与解码或轨道选择。
struct PlayerVideoInfo {
    let kind: String?
    let resolution: String?
    let codec: String?
    let frameRate: String?
    let range: MediaSummary.DynamicRange?
    let audio: Audio?

    struct Audio: Equatable {
        enum Format: String {
            case atmos = "杜比全景声", digital = "Dolby Digital", digitalPlus = "Dolby Digital+"
            case trueHD = "Dolby TrueHD", dts = "DTS", dtsX = "DTS:X"
        }

        let format: Format
        var channels: String?

        var title: String { [format.rawValue, channels].compactMap { $0 }.joined(separator: " ") }
    }

    /// 播放接口可能省略路径。只用同一版本补全，绝不从播放直链拼标题。
    static func fileName(for item: EmbyItem, source: MediaSourceInfo) -> String? {
        let detail = item.mediaSources?.first { $0.id == source.id }
        for value in [source.path, detail?.path, source.name, detail?.name] {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            let path = value.contains("://") ? URLComponents(string: value)?.path : value.components(separatedBy: "?").first
            guard let name = path?.components(separatedBy: CharacterSet(charactersIn: "/\\")).last else { continue }
            // Emby 也会把「4K HEVC · DD+ 5.1」用作版本名。
            let ext = (name as NSString).pathExtension
            if ext.contains(where: \.isLetter), ext.allSatisfy({ $0.isLetter || $0.isNumber }) { return name }
        }
        return nil
    }

    static func readSpeed(_ bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond else { return nil }
        if bytesPerSecond == 0 { return "0 MB/s" }
        if bytesPerSecond < 1_000_000 { return String(format: "%.0f KB/s", bytesPerSecond / 1_000) }
        return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
    }

    static func frameRateText(_ rate: Double?) -> String? {
        guard let rate, rate.isFinite, rate > 0 else { return nil }
        return String(format: "%.0f 帧", rate.rounded(.up))
    }

    var description: String {
        [kind, resolution, codec, frameRate, range?.title, audio?.title]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var videoLine: String {
        let specs = [resolution, codec, frameRate].compactMap { $0 }
        if specs.isEmpty, range == nil, audio == nil { return kind ?? "" }
        return specs.joined(separator: " · ")
    }

    @MainActor init(session: PlaybackSession) {
        let engine = session.engine
        let range: MediaSummary.DynamicRange? = switch engine.sourceVideoFormat {
        case .dolbyVision: .dolbyVision(profile: nil)
        case .hdr10Plus: .hdr10Plus
        case .hdr10: .hdr10
        case .hlg: .hlg
        case .sdr: nil
        }
        let track = engine.selectedAudioTrack
        let nativeAudio = track.flatMap {
            Self.audioFormat(codec: $0.codec, channels: $0.channels, atmos: $0.isAtmos, dtsX: $0.isDTSX,
                             labels: [$0.profile, $0.name])
        }
        self.init(kind: session.item?.kind, source: session.stream?.mediaSource, disc: session.hasDiscMenu,
                  bluRay: session.hasDiscMenu && engine.isBluRay, fileExtension: session.localURL?.pathExtension,
                  size: engine.presentationSize, audioID: engine.selectedAudioID, nativeRange: range,
                  nativeAudio: nativeAudio, nativeCodec: engine.sourceVideoCodec, nativeFrameRate: engine.sourceVideoFrameRate)
    }

    init(kind: EmbyItem.Kind?, source: MediaSourceInfo?, disc: Bool = false, bluRay: Bool = false,
         fileExtension: String? = nil, size: CGSize = .zero, audioID: Int? = nil,
         nativeRange: MediaSummary.DynamicRange? = nil, nativeAudio: Audio? = nil, nativeCodec: String? = nil,
         nativeFrameRate: Double? = nil) {
        let format = (source?.container ?? fileExtension)?.uppercased()
        if disc {
            self.kind = bluRay ? "蓝光原盘" : format == "DVD" ? "DVD" : "原盘"
        } else {
            self.kind = switch kind {
            case .movie: "电影"
            case .episode, .series: "剧集"
            default: format?.isEmpty == false ? format : nil
            }
        }
        let summary = MediaSummary(source: source)
        // 使用片源标称帧率，倍速和掉帧都不改变这里的数值。
        frameRate = Self.frameRateText(nativeFrameRate) ?? Self.frameRateText(source?.videoStream?.averageFrameRate)
        let width = source?.videoStream?.width.map { CGFloat($0) } ?? size.width
        if width.isFinite && width >= 7200 {
            resolution = "8K"
        } else if let resolution = summary.resolution {
            self.resolution = resolution
        } else if size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 {
            if size.width >= 3200 || size.height >= 2000 { resolution = "4K" }
            else if size.width >= 1800 || size.height >= 1000 { resolution = "1080p" }
            else if size.width >= 1200 || size.height >= 700 { resolution = "720p" }
            else { resolution = "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))" }
        } else {
            resolution = nil
        }
        codec = switch summary.videoCodec ?? nativeCodec?.uppercased() {
        case "H264", "AVC", "AVC1": "H.264"
        case "H265", "HEVC", "HVC1", "HEV1": "HEVC"
        case nil, "": self.kind == format || disc ? nil : format
        case let value: value
        }
        // 双层片源可能同时带有 HDR10 兼容层。只显示一项，保留服务器给出的杜比档位。
        let ranges = [summary.dynamicRange, nativeRange].compactMap { $0 }
        range = ranges.first { if case .dolbyVision = $0 { true } else { false } }
            ?? ranges.first { $0 == .hdr10Plus } ?? ranges.first { $0 != .sdr }

        // 切换音轨后不能沿用默认音轨的全景声标识。原盘的轨道编号由当前标题决定。
        let stream = audioID.flatMap { id in source?.audioStreams.first { $0.index == id && $0.isExternal != true } }
        let serverAudio = stream.flatMap {
            Self.audioFormat(codec: $0.codec, channels: $0.channels, labels: [$0.profile, $0.title, $0.displayTitle])
        }
        if disc || nativeAudio?.format == .atmos || nativeAudio?.format == .dtsX { audio = nativeAudio }
        else { audio = serverAudio ?? nativeAudio }
    }

    private static func audioFormat(codec: String?, channels: Int?, atmos: Bool = false, dtsX: Bool = false,
                                    labels: [String?]) -> Audio? {
        let text = labels.compactMap { $0 }.joined(separator: " ").lowercased()
        if atmos || text.contains("atmos") || text.contains("全景声") { return Audio(format: .atmos) }
        if dtsX || text.contains("dts:x") || text.contains("dts-x") { return Audio(format: .dtsX) }
        let format: Audio.Format
        switch codec?.lowercased() {
        case "truehd": format = .trueHD
        case "ac3": format = .digital
        case "eac3": format = .digitalPlus
        case "dts", "dca": format = .dts
        default: return nil
        }
        return Audio(format: format, channels: channels == 8 ? "7.1" : channels == 6 ? "5.1" : nil)
    }
}

extension MediaSummary.DynamicRange {
    /// 版本卡和播放窗口共用同一套小标识。
    var logo: (asset: String, size: CGSize)? {
        switch self {
        case .dolbyVision: ("DolbyVision", CGSize(width: 81, height: 12))
        case .hdr10Plus: ("HDR10Plus", CGSize(width: 45, height: 16))
        case .hdr10: ("HDR10", CGSize(width: 45, height: 16))
        default: nil
        }
    }
}
