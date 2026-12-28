import Foundation
import MediaServerKit
import PlaybackKit

/// 播放窗口只读取当前版本的元数据，不请求其他片源，也不参与解码或轨道选择。
struct PlayerVideoInfo {
    enum Display: String, CaseIterable {
        case hidden, text, logo
        static let key = "player.videoInfoDisplay"
        var title: String {
            switch self {
            case .hidden: "隐藏"
            case .text: "文字"
            case .logo: "Logo"
            }
        }
    }

    let kind: String?
    let resolution: String?
    let codec: String?
    let range: MediaSummary.DynamicRange?
    let audio: String?

    static func readSpeed(_ bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond else { return nil }
        if bytesPerSecond == 0 { return "0 MB/s" }
        if bytesPerSecond < 1_000_000 { return String(format: "%.0f KB/s", bytesPerSecond / 1_000) }
        return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
    }

    var description: String {
        [kind, resolution, range?.title, audio == "Dolby Atmos" ? "杜比全景声" : audio, codec]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var compactDescription: String {
        let color = range.map { if case .dolbyVision = $0 { "杜比视界" } else { $0.title } }
        let sound = audio == "Dolby Atmos" ? "杜比全景声" : audio
        let parts = [resolution, color, sound].compactMap { $0 }
        return parts.isEmpty ? description : parts.joined(separator: " · ")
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
                  nativeAudio: nativeAudio, nativeCodec: engine.sourceVideoCodec)
    }

    init(kind: EmbyItem.Kind?, source: MediaSourceInfo?, disc: Bool = false, bluRay: Bool = false,
         fileExtension: String? = nil, size: CGSize = .zero, audioID: Int? = nil,
         nativeRange: MediaSummary.DynamicRange? = nil, nativeAudio: String? = nil, nativeCodec: String? = nil) {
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
        if disc || nativeAudio == "Dolby Atmos" || nativeAudio == "DTS:X" { audio = nativeAudio }
        else { audio = serverAudio ?? nativeAudio }
    }

    private static func audioFormat(codec: String?, channels: Int?, atmos: Bool = false, dtsX: Bool = false,
                                    labels: [String?]) -> String? {
        let text = labels.compactMap { $0 }.joined(separator: " ").lowercased()
        if atmos || text.contains("atmos") || text.contains("全景声") { return "Dolby Atmos" }
        if dtsX || text.contains("dts:x") || text.contains("dts-x") { return "DTS:X" }
        let name: String
        switch codec?.lowercased() {
        case "truehd": name = "TrueHD"
        case "ac3": name = "DD"
        case "eac3": name = "DD+"
        case "dts", "dca": name = "DTS"
        default: return nil
        }
        return name + (channels == 8 ? " 7.1" : channels == 6 ? " 5.1" : "")
    }
}

extension MediaSummary.DynamicRange {
    /// 版本卡和播放窗口共用同一套小标识。
    var logo: (asset: String, size: CGSize)? {
        switch self {
        case .dolbyVision: ("DolbyVision", CGSize(width: 81, height: 12))
        case .hdr10Plus: ("HDR10Plus", CGSize(width: 63, height: 14))
        default: nil
        }
    }
}
