import CoreGraphics

/// 用屏幕可用区域的点数决定窗口大小，片源只提供宽高比。
public enum VideoWindowSizing {
    public static let minimum = CGSize(width: 720, height: 332)
    public static let panelGap: CGFloat = 8

    public static func frame(for video: CGSize, in visible: CGRect, preferredWidth: CGFloat = 0,
                             previous: CGRect? = nil, panelWidth: CGFloat = 0) -> CGRect {
        guard video.width > 0, video.height > 0, !visible.isEmpty else { return .zero }
        let aspect = video.width / video.height
        let requested = preferredWidth > 0 ? preferredWidth : visible.width * 0.65
        let room = panelWidth > 0 ? panelWidth + panelGap : 0
        let maxWidth = min(visible.width, max(minimum.width, visible.width - room))
        let maxHeight = preferredWidth > 0 ? visible.height : min(visible.height, max(minimum.height, visible.height - 80))
        // 竖屏、超宽片受控制栏最小尺寸约束，多出的区域留黑，不拉伸画面。
        let width = min(maxWidth, max(minimum.width, min(requested, maxHeight * aspect))).rounded()
        let height = min(maxHeight, max(minimum.height, width / aspect)).rounded()
        let centerX = previous?.midX ?? visible.midX
        let top = previous?.maxY ?? (visible.midY + height / 2)
        let x = min(max(visible.minX, centerX - width / 2), visible.minX + maxWidth - width)
        let y = min(max(visible.minY, top - height), visible.maxY - height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }
}
