import AetherEngine
import Foundation
import PlaybackCore

enum TrackNames {
    private static let locale = Locale(identifier: "zh_CN")

    @MainActor static func options(_ tracks: [TrackInfo], kind: DiscStreamInfo.Kind,
                                   streams: [DiscStreamInfo] = [], labels: [Int: String] = [:]) -> [TrackOption] {
        let group = streams.filter { $0.kind == kind }
        var byID: [Int: String] = [:]
        for (index, stream) in group.enumerated() {
            if let label = labels[stream.pid],
               let id = DiscMenuPlayer.trackID(number: index + 1, streams: group, tracks: tracks) {
                byID[id] = label
            }
        }
        // 部分蓝光的 TrueHD 解码后会额外列出一条同语言的 AC-3 兼容音轨。
        if kind == .audio, !group.isEmpty, tracks.count > group.count {
            let companions = zip(tracks, tracks.dropFirst()).filter {
                $0.codec == "truehd" && $1.codec == "ac3" && $0.language == $1.language
            }
            if tracks.count == group.count + companions.count {
                for (main, extra) in companions {
                    byID[extra.id] = (byID[main.id] ?? languageName(main, audio: true)) + " · 兼容音轨"
                }
            }
        }
        var options = tracks.map { track in
            let text = title(track, audio: kind == .audio, label: byID[track.id])
            return TrackOption(id: track.id, title: text, language: track.language)
        }
        let groups = Dictionary(grouping: options.indices, by: { options[$0].title })
        for indices in groups.values where indices.count > 1 {
            for (number, index) in indices.enumerated() { options[index].title += "（\(number + 1)）" }
        }
        return options
    }

    private static func languageName(_ track: TrackInfo, audio: Bool) -> String {
        let code = track.language?.lowercased() ?? "und"
        let language = Locale.Language(identifier: code).languageCode?.identifier ?? code
        if language != "und", let name = locale.localizedString(forLanguageCode: language) { return name }
        return audio ? "音轨" : "字幕"
    }

    private static func title(_ track: TrackInfo, audio: Bool, label: String?) -> String {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 保留封装内的自定义标题，只替换内核拼出来的语言代码和 Track 编号。
        let code = track.language?.uppercased() ?? "UND"
        if !name.isEmpty, name.uppercased() != code, name != "\(code) (\(track.codec))",
           name != "Track \(track.id) (\(track.codec))" { return name }
        if !audio, let label { return label }
        var parts = [label ?? languageName(track, audio: audio)]
        if track.isCommentary, label == nil { parts.append(audio ? "评论音轨" : "评论字幕") }
        if track.isVisualImpaired, label == nil { parts.append("口述影像") }
        if track.isHearingImpaired { parts.append("听障辅助") }
        if track.isForced { parts.append("强制") }
        var format = ["pgssub": "PGS", "hdmv_pgs_subtitle": "PGS", "subrip": "SRT", "dvdsub": "VobSub",
                      "ac3": "AC-3", "eac3": "E-AC-3", "truehd": "TrueHD", "dca": "DTS"][track.codec]
            ?? track.codec.uppercased()
        if audio {
            if track.isAtmos || track.profile?.contains("Atmos") == true { format = "Dolby Atmos" }
            else if track.isDTSX { format = "DTS:X" }
            else if let profile = track.profile, profile.hasPrefix("DTS-HD") { format = profile }
            if let channels = [1: "单声道", 2: "立体声", 6: "5.1", 8: "7.1"][track.channels] {
                format += " " + channels
            }
        }
        if !format.isEmpty { parts.append(format) }
        return parts.joined(separator: " · ")
    }
}
