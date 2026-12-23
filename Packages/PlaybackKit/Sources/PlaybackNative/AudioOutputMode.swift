import AetherEngine
import Foundation

/// 只控制需要转换的音轨，能原样交给播放器的音轨沿用原有路径。
public enum AudioOutputMode: String, Sendable {
    case compatible, lossless

    public static let defaultsKey = "playback.audioOutputMode"

    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .compatible
    }

    var bridgeMode: AudioBridgeMode {
        self == .lossless ? .lossless : .surroundCompat
    }
}
