/// 蓝光 CLPI 的主视频入口时间。只用于进度条，解析不完整就沿用引擎的精确定位。
struct DiscScrubIndex: Sendable {
    private let times: [Double]

    init?(_ data: [UInt8]) {
        func word(_ offset: Int) -> Int {
            Int(data[offset]) << 8 | Int(data[offset + 1])
        }
        func long(_ offset: Int) -> Int {
            word(offset) << 16 | word(offset + 2)
        }
        guard data.count >= 20, data.starts(with: "HDMV".utf8) else { return nil }
        let cpi = long(16)
        guard cpi >= 20, cpi + 8 <= data.count else { return nil }
        let end = cpi + 4 + long(cpi)
        let map = cpi + 6
        let tracks = Int(data[map + 1])
        guard end <= data.count, map + 2 + tracks * 12 <= end,
              let track = stride(from: map + 2, to: map + 2 + tracks * 12, by: 12)
                .first(where: { word($0) == 0x1011 }) else { return nil }

        let coarseCount = (long(track + 2) >> 2) & 0xffff
        let fineCount = long(track + 4) & 0x3ffff
        let table = map + long(track + 8)
        let coarse = table + 4
        guard coarseCount > 0, fineCount > 0, coarse + coarseCount * 8 <= end else { return nil }
        let fine = table + long(table)
        guard fine >= coarse + coarseCount * 8, fine + fineCount * 4 <= end else { return nil }

        // 每组粗索引给出时间高位和首条细索引。时间单位是 1/45000 秒。
        var result: [Double] = []
        for group in 0..<coarseCount {
            let entry = coarse + group * 8
            let high = long(entry)
            let stop = group + 1 == coarseCount ? fineCount : long(entry + 8) >> 14
            guard high >> 14 == result.count, stop > result.count, stop <= fineCount else { return nil }
            for i in result.count..<stop {
                let low = (long(fine + 4 * i) >> 17) & 0x7ff
                let ticks = ((high & 0x3ffe) << 18) | (low << 8)
                let time = Double(ticks) / 45_000
                guard time > (result.last ?? -1) else { return nil }
                result.append(time)
            }
        }
        times = result
    }

    func landing(at target: Double, start: Double, duration: Double) -> Double? {
        guard let first = times.first, let last = times.last,
              abs(first - start) < 0.01, (0...2).contains(start + duration - last) else { return nil }
        let time = start + target
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < time { lo = mid + 1 } else { hi = mid }
        }
        let nearby = times[max(0, lo - 1)..<min(lo + 1, times.count)]
        guard let closest = nearby.min(by: { abs($0 - time) < abs($1 - time) }) else { return nil }
        // 往后一个时钟刻度，避免浮点换算舍入后落回前一组画面。
        let landing = closest - start + 1 / 45_000.0
        guard landing > 0, landing < duration, abs(landing - target) <= 0.5 else { return nil }
        return landing
    }
}
