import AetherEngine
import CryptoKit
import Foundation
import Vision

/// 蓝光播放列表只标语言，简繁、双语和特效等名称有时只画在设置页里。
enum DiscMenuLabels {
    static func cacheFile(_ title: TitleInfo) -> URL? {
        guard let playlist = title.playlist, !title.clips.isEmpty, !title.streams.isEmpty else { return nil }
        let clips = title.clips.map { "\($0.clipID):\($0.inTicks):\($0.outTicks)" }
        let streams = title.streams.map { "\($0.pid):\($0.codingType):\($0.language ?? "")" }
        let key = ([playlist] + clips + streams).joined(separator: "|")
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.cachesDirectory.appending(path: "ELEnglish/DiscTracks/menu-\(hash).json")
    }

    static func read(_ file: URL) -> [Int: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([Int: String].self, from: data)) ?? [:]
    }

    static func recognize(_ image: CGImage, title: TitleInfo, file: URL) -> [Int: String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [:] }
        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { (observation.boundingBox, $0.string) }
        }
        let labels = match(menuRows(lines), streams: title.streams)
        guard !labels.isEmpty else { return [:] }
        let merged = read(file).merging(labels) { _, new in new }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(merged).write(to: file, options: .atomic)
        return merged
    }

    static func menuRows(_ lines: [(CGRect, String)]) -> [String] {
        guard let heading = lines.first(where: { isHeading($0.1) }) else { return [] }
        // 高亮全景声等选项时，盘面会在音轨标题上方显示多行格式说明。
        let top = lines.first { ["AUDIO", "音轨", "音频", "配音"].contains($0.1.uppercased()) }?.0.midY ?? 1
        // 同一列的文字可能带有勾选框，横坐标略有出入。先分栏，再从上往下读。
        func ordered(_ rows: [(CGRect, String)]) -> [String] {
            var columns: [[(CGRect, String)]] = []
            for row in rows.sorted(by: { $0.0.minX < $1.0.minX }) {
                if let first = columns.last?.first, row.0.minX - first.0.minX < 0.04 {
                    columns[columns.count - 1].append(row)
                } else { columns.append([row]) }
            }
            return columns.flatMap { $0.sorted { $0.0.midY > $1.0.midY }.map(\.1) }
        }
        let above = ordered(lines.filter { $0.0.midY > heading.0.midY && $0.0.midY < top })
        let below = ordered(lines.filter { $0.0.midY < heading.0.midY })
        return above + [heading.1] + below
    }

    private static func isHeading(_ line: String) -> Bool {
        ["SUBTITLES", "SUBTITLE", "字幕", "字幕设置"].contains(line.uppercased())
    }

    static func match(_ rows: [String], streams: [DiscStreamInfo]) -> [Int: String] {
        guard let split = rows.firstIndex(where: isHeading) else { return [:] }
        var result: [Int: String] = [:]
        let chinese = streams.filter { ["zho", "chi", "zh"].contains($0.language ?? "") }
        let subtitles = chinese.filter { $0.kind == .subtitle }
        let subtitleRows = rows.dropFirst(split + 1)
        func chineseName(_ row: String) -> String? {
            let text = row.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? row
            let clean = text.filter { $0.unicodeScalars.first?.properties.isIdeographic == true }.drop(while: { $0 == "口" })
            guard (2...14).contains(clean.count),
                  ["简", "繁", "国语", "粤语", "普通话", "中文", "中字", "图形"].contains(where: clean.hasPrefix)
            else { return nil }
            return String(clean)
        }
        // 不完整的设置页（例如翻页或漏识别）不能按出现顺序给同语言的轨道套名字。
        let names = subtitleRows.compactMap(chineseName)
        let allSubs = streams.filter { $0.kind == .subtitle }
        // 用异语言的条目交叉检查排版顺序，防止把横向排列的菜单当作纵向读取。
        let aligned = [("ENGLISH", "eng"), ("JAPANESE", "jpn"), ("KOREAN", "kor")].allSatisfy { word, code in
            guard let row = subtitleRows.firstIndex(where: { $0.uppercased().contains(word) }),
                  let index = allSubs.firstIndex(where: { $0.language == code }) else { return true }
            return subtitleRows[..<row].compactMap(chineseName).count == allSubs[..<index].filter(subtitles.contains).count
        }
        if aligned, names.count == subtitles.count, Set(names).count == names.count {
            for (stream, name) in zip(subtitles, names) { result[stream.pid] = name }
        }
        let audio = streams.filter { $0.kind == .audio }
        let audioRows = rows.prefix(split).map { $0.uppercased() }.filter { text in
            ["DOLBY", "DTS", "TRUEHD", "PCM", "AUDIO DESCRIPTION", "COMMENTARY"].contains(where: text.contains)
        }
        for (index, text) in audioRows.enumerated() {
            if audioRows.count == audio.count, audio[index].language == "eng" {
                if text.contains("ENGLISH"), text.contains("AUDIO DESCRIPTION") {
                    result[audio[index].pid] = "英语 · 口述影像"
                } else if text.contains("COMMENTARY") {
                    result[audio[index].pid] = "英语 · 评论音轨"
                }
            }
            guard let language = ["普通话", "普通話", "国语", "國語", "粤语", "粵語"].first(where: text.contains),
                  let format = ["TRUEHD", "DTS", "DOLBY DIGITAL"].first(where: text.contains) else { continue }
            let codec = format == "DOLBY DIGITAL" ? "ac3" : format.lowercased()
            let matches = chinese.filter { $0.kind == .audio && $0.codec == codec }
            if matches.count == 1, audioRows.filter({ $0.contains(format) && $0.contains(language) }).count == 1 {
                result[matches[0].pid] = language.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false)
            }
        }
        return result
    }
}
