import CoreGraphics

/// 用屏幕可用区域的点数决定窗口大小，片源只提供宽高比。
public enum VideoWindowSizing {
    public static let minimum = CGSize(width: 720, height: 332)
    public static let panelGap: CGFloat = 8

    /// 按下鼠标时确定拖动的边，整次缩放都以起始尺寸为基准。
    public struct Drag {
        private enum Handle { case side, topOrBottom, corner }
        private var handle: Handle?
        public let start: CGSize

        public init(start: CGSize, pointer: CGPoint?) {
            self.start = start
            guard let pointer else { return }
            let nearSide = min(pointer.x, start.width - pointer.x) <= 22
            let nearEnd = min(pointer.y, start.height - pointer.y) <= 22
            switch (nearSide, nearEnd) {
            case (true, false): handle = .side
            case (false, true): handle = .topOrBottom
            default: handle = .corner
            }
        }

        public mutating func size(for proposed: CGSize, video: CGSize, screen: CGSize) -> CGSize {
            guard video.width > 0, video.height > 0 else { return proposed }
            let ratio = video.width / video.height
            let minWidth = max(minimum.width, ceil(minimum.height * ratio))
            let maxWidth = min(screen.width, floor(screen.height * ratio))
            guard minWidth <= maxWidth else { return proposed }
            let dx = proposed.width - start.width
            let dy = proposed.height - start.height
            // 系统接管拖动时可能没有按下事件，用第一次有效位移判断单边或边角。
            if handle == nil, max(abs(dx), abs(dy)) >= 2 {
                if dy == 0 { handle = .side }
                else if dx == 0 { handle = .topOrBottom }
                else { handle = .corner }
            }
            let change: CGFloat = switch handle ?? .corner {
            case .side: dx
            case .topOrBottom: dy * ratio
            // 将两个方向的位移投影到画面对角线上，避免斜拖时在宽、高之间反复切换。
            case .corner: (dx * ratio + dy) * ratio / (ratio * ratio + 1)
            }
            let width = min(maxWidth, max(minWidth, (start.width + change).rounded()))
            return CGSize(width: width, height: (width / ratio).rounded())
        }
    }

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
