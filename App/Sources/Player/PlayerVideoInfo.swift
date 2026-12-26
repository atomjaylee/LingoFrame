import Foundation
import MediaServerKit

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

    init(kind: EmbyItem.Kind?, source: MediaSourceInfo?, disc: Bool = false, bluRay: Bool = false,
         fileExtension: String? = nil, size: CGSize = .zero) {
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
        if let resolution = summary.resolution {
            self.resolution = resolution
        } else if size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 {
            resolution = "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
        } else {
            resolution = nil
        }
        codec = switch summary.videoCodec {
        case "H264", "AVC", "AVC1": "H.264"
        case "H265", "HEVC", "HVC1", "HEV1": "HEVC"
        case nil, "": self.kind == format || disc ? nil : format
        case let value: value
        }
        // 缺少色彩信息时 MediaSummary 会给出 SDR 缺省值，不额外显示猜测的标识。
        range = summary.dynamicRange == .sdr ? nil : summary.dynamicRange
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
