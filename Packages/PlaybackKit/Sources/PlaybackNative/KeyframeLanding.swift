import Foundation

/// 精确定位要从前一个关键帧一路解码到落点。4K 60 帧、关键帧相隔 10 秒的片子，数据全在本地也要等四秒。
/// 记下内核写入缓存时报告的关键帧，点按缓存区时就近落点，画面可以立刻接上。
struct KeyframeLanding: Sendable {
    /// 按时间升序，单位是播放器时间轴上的秒。
    private(set) var times: [Double] = []
    private var epoch: UInt64 = 0
    private var retired: UInt64 = 0

    /// 换片后旧任务可能还会报告几帧，编号不大于旧片的一律忽略。
    mutating func reset() {
        times = []
        retired = epoch
    }

    mutating func record(_ time: Double, epoch: UInt64) {
        guard time.isFinite, epoch > retired, epoch >= self.epoch else { return }
        // 重建缓存时播放器时间轴可能改变，不能混用两次写入的帧。
        if epoch != self.epoch {
            times.removeAll(keepingCapacity: true)
            self.epoch = epoch
        }
        let i = index(after: time)
        // 往回跳会重新写入同一段，时间只差换算误差。
        if i > 0, time - times[i - 1] < 0.005 { return }
        if i < times.count, times[i] - time < 0.005 { return }
        times.insert(time, at: i)
    }

    /// 首个晚于 time 的位置。
    private func index(after time: Double) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// 返回 nil 表示精确定位足够快，或附近没有合适的关键帧。
    /// - pixelRate: 画面宽 × 高 × 帧率。
    func landing(at target: Double, from current: Double, duration: Double, pixelRate: Double,
                 cached: ClosedRange<Double>) -> Double? {
        let next = index(after: target)
        guard next > 0, target != current, target > 0, target < duration - 1, pixelRate > 0 else { return nil }
        let previous = times[next - 1]
        // RX 560 解 4K HEVC 每秒约 8 亿像素。高分辨率或高帧率视频更容易出现明显等待。
        let threshold = pixelRate >= 100_000_000 ? 0.12 : 0.5
        guard previous >= cached.lowerBound, (target - previous) * pixelRate / 800_000_000 > threshold else { return nil }
        // 时间换算会舍入到前一帧，多走 10 毫秒仍在关键帧的显示时间内。
        let limit = min(cached.upperBound, duration) - 1
        var best: Double?
        for time in times[(next - 1)..<min(next + 1, times.count)] {
            let choice = time + 0.01
            guard choice < limit else { continue }
            if let best, abs(best - target) <= abs(choice - target) { continue }
            best = choice
        }
        // 进度条最宽 780 点，偏移不超过约两个点。
        guard let nearest = best, abs(nearest - target) <= min(5, duration / 400) else { return nil }
        // 往前点不能落到当前位置后面，往回点也一样。
        guard target > current ? nearest > current : nearest < current else { return nil }
        return nearest
    }
}
