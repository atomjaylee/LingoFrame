import AetherEngine
import Foundation

/// 同一次播放只用一份磁盘额度。沿用原盘设置的存储键，升级后保留用户选过的容量。
public enum PlaybackCacheLimit: Int, CaseIterable, Sendable {
    case mb96 = 96, mb128 = 128, mb256 = 256, mb512 = 512, gb1 = 1024, gb2 = 2048

    public static let defaultsKey = "disc.readCacheMB"
    public static let defaultLimit = PlaybackCacheLimit.mb512

    static func current(in defaults: UserDefaults = .standard) -> PlaybackCacheLimit {
        PlaybackCacheLimit(rawValue: defaults.integer(forKey: defaultsKey)) ?? defaultLimit
    }

    private var bytes: Int { rawValue * 1024 * 1024 }

    // 远程原盘给目录、菜单、字幕和原始扇区留四分之一，其余留给进度条可跳转的缓存。
    var discReadBytes: Int { bytes / 4 }

    func apply(to options: inout LoadOptions, remoteDisc: Bool) {
        let budget = remoteDisc ? bytes - discReadBytes : bytes
        options.softwarePacketCacheStorage = .disk
        options.sessionCacheByteBudget = budget
        options.sessionCacheHardLimitBytes = budget
    }
}
