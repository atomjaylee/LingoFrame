import Foundation

/// 文本字幕解析。Emby 能把内嵌和外挂的文本字幕（SRT、ASS、SSA、VTT）统一转成 SRT 输出，这里只需要解析 SRT 和 VTT。
public enum SubtitleParser {
    /// 内核保留的 ASS 事件含有样式字段，学习窗口只取最后的对白文字。
    public static func plainASSDialogue(_ event: String) -> String {
        event.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            let text = fields.count == 9 && Int(fields[0]) != nil ? String(fields[8]) : String(line)
            return clean(text)
        }.joined(separator: "\n")
    }

    /// 解析 SRT 或 WebVTT 文本。去掉 HTML 标签和 ASS 样式代码，合并多行，跳过空字幕，按开始时间排序。
    public static func parse(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }),
                  let range = parseTiming(lines[timingIndex]) else { continue }
            let body = lines[(timingIndex + 1)...].map(clean).filter { !$0.isEmpty }.joined(separator: "\n")
            guard !body.isEmpty else { continue }
            cues.append(SubtitleCue(range: range, text: body))
        }
        return cues.sorted { $0.range.start < $1.range.start }
    }

    /// 「00:01:02,345 --> 00:01:04,000」或 VTT 的「01:02.345 --> 01:04.000 align:start」。
    static func parseTiming(_ line: String) -> TimeRange? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = parseTime(parts[0]),
              let end = parseTime(parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first ?? "")
        else { return nil }
        return TimeRange(startMs: start, endMs: end)
    }

    static func parseTime(_ raw: String) -> Int64? {
        let value = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let fields = value.split(separator: ":")
        guard (2...3).contains(fields.count), let last = fields.last else { return nil }
        let seconds = Double(last) ?? -1
        let minutes = Int64(fields[fields.count - 2]) ?? -1
        let hours = fields.count == 3 ? Int64(fields[0]) ?? -1 : 0
        guard seconds >= 0, minutes >= 0, hours >= 0 else { return nil }
        return (hours * 3600 + minutes * 60) * 1000 + Int64((seconds * 1000).rounded())
    }

    /// 标记都是 ASCII，直接压缩 UTF-8 字节。先去 HTML 再去 ASS，保留未闭合标记和空的 <>。
    static func clean(_ line: String) -> String {
        var bytes = Array(line.utf8)
        var read = 0, write = 0
        var tag: Int?
        while read < bytes.count {
            var byte = bytes[read]
            read += 1
            if byte == UInt8(ascii: "\\"), read < bytes.count,
               bytes[read] == UInt8(ascii: "N") || bytes[read] == UInt8(ascii: "n") {
                byte = UInt8(ascii: "\n")
                read += 1
            }
            if byte == UInt8(ascii: "<"), tag == nil { tag = write }
            if byte == UInt8(ascii: ">"), let start = tag {
                tag = nil
                if write > start + 1 {
                    write = start
                    continue
                }
            }
            bytes[write] = byte
            write += 1
        }
        let end = write
        write = 0
        var overrideStart: Int?
        for index in 0..<end {
            let byte = bytes[index]
            if byte == UInt8(ascii: "{"), overrideStart == nil { overrideStart = write }
            if byte == UInt8(ascii: "}"), let start = overrideStart {
                write = start
                overrideStart = nil
                continue
            }
            bytes[write] = byte
            write += 1
        }
        var s = String(decoding: bytes.prefix(write), as: UTF8.self)
        if s.utf8.contains(UInt8(ascii: "&")) {
            s = s.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
        }
        return s.trimmingCharacters(in: .whitespaces)
    }
}

extension Array where Element == SubtitleCue {
    /// 时间点所在的字幕，二分查找。重叠时取开始最晚的一条。
    public func cue(at time: MediaTime) -> SubtitleCue? {
        index(at: time).map { self[$0] }
    }

    public func index(at time: MediaTime) -> Int? {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].range.start <= time { low = mid + 1 } else { high = mid }
        }
        var i = low - 1
        while i >= 0 {
            if self[i].range.contains(time) { return i }
            if time.ms - self[i].range.start.ms > 30_000 { break }
            i -= 1
        }
        return nil
    }

    /// 开始时间不晚于 time 的最后一条字幕（两句之间的空档里指向刚播完的上一句），二分查找。
    public func latestIndex(atOrBefore time: MediaTime) -> Int? {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].range.start <= time { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }
}
