import AetherEngine
import PlaybackCore
import SwiftUI

public struct PlayerSurface: View {
    private let engine: NativePlayerEngine
    @Environment(\.displayScale) private var displayScale

    public init(engine: NativePlayerEngine) {
        self.engine = engine
    }

    public var body: some View {
        GeometryReader { proxy in
            // 视频层按片源像素固定画布，窗口拖动只改变合成比例，避免逐帧改写视频层尺寸。
            let video = engine.presentationSize
            let size = proxy.size
            let canvas = video.width > 0 && video.height > 0
                ? CGSize(width: video.width / displayScale, height: video.height / displayScale) : size
            let scale = canvas.width > 0 && canvas.height > 0
                ? min(size.width / canvas.width, size.height / canvas.height) : 1
            let subtitleSize = CGSize(width: (video.width * scale).rounded(), height: (video.height * scale).rounded())

            AetherPlayerSurface(engine: engine.backend)
                .frame(width: canvas.width, height: canvas.height)
                .scaleEffect(scale)
                .position(x: size.width / 2, y: size.height / 2)
                .transaction { $0.animation = nil }
                .task(id: subtitleSize) {
                    // 拖动时沿用当前字幕图按比例显示，尺寸稳定后再以新分辨率重绘。
                    guard subtitleSize.width > 0, subtitleSize.height > 0 else { return }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    engine.setSubtitleRenderSize(subtitleSize)
                }
        }
        .background(Color.black)
        .clipped()
    }
}
