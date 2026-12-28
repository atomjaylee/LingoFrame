import DesignSystem
import MediaServerKit
import SwiftUI

/// 以 1440 × 900 为基准。窄窗口减列，卡片和操作仍按真实字号绘制。
struct LibraryLayout: Equatable {
    var size = CGSize(width: 1440, height: 900)
    var collapsed = false
    var width: CGFloat { size.width }
    var height: CGFloat { size.height }
    var compact: Bool { width <= 1060 }
    var rail: CGFloat { collapsed ? 60 : min(234, max(193, width * 0.15)) }
    var pad: CGFloat { min(54, max(30, width * 0.0285)).rounded() }
    var gap: CGFloat { min(24, max(14, width * 0.0125)).rounded() }
    var sectionGap: CGFloat { height <= 720 ? 20 : 28 }
    var headingGap: CGFloat { height <= 720 ? 8 : 10 }
    var content: CGFloat { max(1, width - rail - 2 * pad) }
    var posterCount: Int { width <= 1200 ? 5 : 6 }
    var landscapeCount: Int { compact ? 3 : 4 }
    var roomCount: Int { width <= 1170 ? 4 : 6 }
    var updateCount: Int { width <= 1250 ? 3 : 4 }
    var homeHeight: CGFloat {
        width <= 1200 ? min(375, max(300, height * 0.44)) : min(520, max(330, min(width * 0.33, height * 0.44)))
    }
    var serverBarHeight: CGFloat { height <= 820 ? 48 : 54 }
    var serverHeight: CGFloat {
        if height <= 680 { return 238 }
        if height <= 820 { return min(295, max(253, height * 0.356)) }
        return min(428, max(280, min(height * 0.367, width * 0.27)))
    }
    var detailHeight: CGFloat { min(470, max(height <= 720 ? 310 : 360, height * 0.44)) }
    func columns(_ count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 1), spacing: gap, alignment: .topLeading), count: count)
    }
    func itemWidth(_ n: Int) -> CGFloat { (content - CGFloat(n - 1) * gap) / CGFloat(n) }
}

extension EnvironmentValues {
    @Entry var libraryLayout = LibraryLayout()
}

enum Pixon {
    private static let colors = Theme.standard.colors
    static let base = colors.bgBase.color
    static let sidebar = colors.surfaceRaised.color
    static let panel = colors.surfaceCard.color
    static let control = colors.surfaceControl.color
    static let hover = colors.surfaceSelected.color
    static let line = colors.borderHairline.color
    static let text = colors.ink.color
    static let muted = colors.inkMuted.color
    static let selectionFill = text
    static let onSelection = base
    static let accent = colors.accentAmber.color
    static let primaryButton = colors.buttonPrimary.color
    static let onPrimaryButton = colors.onButtonPrimary.color
    static let neutralButton = colors.buttonNeutral.color
    static let tint = colors.accentVioletDim.color
    static let online = colors.statusOnline.color
    static let gold = ColorToken("#ebc58a").color
    static let progress = ColorToken("#f0c88b").color
    static let black = ColorToken("#101113").color
    static let videoPanel = ColorToken("#18191c").color
    static let videoMuted = ColorToken("#aaabb0").color
    static let itemTitle = Font.system(size: 15, weight: .medium)
    static let itemCaption = Font.system(size: 13)

    static func titleFont(_ size: CGFloat) -> Font {
        .system(size: size, weight: .semibold)
    }
}

struct PixonButton: ButtonStyle {
    enum Style { case primary, glass, filled, plain, selected, quiet }
    var style: Style = .filled
    var height: CGFloat = 35
    var padding: CGFloat = 15
    var size: CGFloat = 14
    var radius: CGFloat = 8
    @Environment(\.isEnabled) private var enabled

    init(_ style: Style = .filled, height: CGFloat = 35, padding: CGFloat = 15, size: CGFloat = 14, radius: CGFloat = 8) {
        self.style = style
        self.height = height
        self.padding = padding
        self.size = size
        self.radius = radius
    }

    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration, style: self).opacity(enabled ? 1 : 0.5)
    }

    private struct Label: View {
        let configuration: ButtonStyleConfiguration
        let style: PixonButton
        @State private var over = false

        private var fill: Color {
            switch style.style {
            case .primary: Pixon.primaryButton.opacity(over ? 0.9 : 0.98)
            case .glass: Pixon.neutralButton.opacity(0.9)
            case .filled: over ? Pixon.hover : Pixon.control
            case .plain, .quiet: over ? Pixon.control : .clear
            case .selected: Pixon.selectionFill
            }
        }

        private var ink: Color {
            switch style.style {
            case .primary: Pixon.onPrimaryButton
            case .selected: Pixon.onSelection
            case .quiet: over ? Pixon.text : Pixon.muted
            default: Pixon.text
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: style.radius, style: .continuous)
            configuration.label
                .font(.system(size: style.size, weight: style.style == .primary || style.style == .selected ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(ink)
                .padding(.horizontal, style.padding)
                .frame(height: style.height)
                .background(fill, in: shape)
                .overlay {
                    if style.style == .glass {
                        shape.fill(over ? Pixon.control : .clear).strokeBorder(Pixon.line)
                    }
                }
                .contentShape(shape)
                .opacity(configuration.isPressed ? 0.68 : 1)
                .onHover { over = $0 }
                .hoverTransition(value: over)
                .clickablePointer()
        }
    }
}

struct IconAction: View {
    var symbol: String
    var label: String
    var diameter: CGFloat
    var style: PixonButton.Style
    var size: CGFloat
    var action: () -> Void

    init(_ symbol: String, _ label: String, diameter: CGFloat = 32, style: PixonButton.Style = .quiet,
         size: CGFloat = 15, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.diameter = diameter
        self.style = style
        self.size = size
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: diameter, height: diameter)
        }
        .buttonStyle(PixonButton(style, height: diameter, padding: 0, size: size))
        .accessibilityLabel(label)
        .help(label)
    }
}

struct SectionTitle: View {
    var title: String
    var action: (() -> Void)?
    var size: CGFloat

    init(_ title: String, size: CGFloat = 18, action: (() -> Void)? = nil) {
        self.title = title
        self.action = action
        self.size = size
    }

    var body: some View {
        HStack(spacing: 5) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 6) {
                        Text(title)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Pixon.muted)
                    }
                }.buttonStyle(ClickablePlainButtonStyle())
            } else { Text(title) }
        }
        .font(Pixon.titleFont(size))
        .accessibilityAddTraits(.isHeader)
    }
}

struct PageHeading<Tools: View>: View {
    var title: String
    @ViewBuilder var tools: () -> Tools
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(Pixon.titleFont(22)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            tools()
        }
        .padding(.horizontal, layout.pad)
        .frame(height: layout.width <= 1200 ? 64 : 72)
        .background(Pixon.base)
    }
}

struct EmbySymbol: View {
    var size: CGFloat = 20
    var body: some View {
        Image("Emby").renderingMode(.template).resizable().scaledToFit()
            .foregroundStyle(ColorToken("#66c261").color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct SourceLink: View {
    let server: ServerConnection
    var compact = false
    @State private var hovered = false
    @Environment(LibraryBrowser.self) private var browse
    var body: some View {
        Button { browse.select(.server(server.id)) } label: {
            HStack(spacing: 5) {
                if !compact { EmbySymbol(size: 14) }
                Text(server.name).lineLimit(1).truncationMode(.middle).underline(compact && hovered)
                if !compact { Image(systemName: "chevron.right").font(.system(size: 10)) }
            }
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .foregroundStyle(compact ? Pixon.muted : Pixon.text.opacity(0.85))
            .padding(.vertical, 3)
            .frame(minWidth: compact ? 36 : nil, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .onHover { hovered = $0 }
        .accessibilityLabel("进入 \(server.name)")
        .help("进入 \(server.name)")
    }
}

struct WatchBar: View {
    let item: EmbyItem
    var body: some View {
        if let progress = item.progress, progress > 0 && !item.isPlayed {
            GeometryReader { geo in
                Capsule().fill(.black.opacity(0.48))
                    .overlay(alignment: .leading) {
                        Capsule().fill(Pixon.progress).frame(width: geo.size.width * min(1, progress))
                    }
                    .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.4), radius: 1)
            }.frame(height: 3).padding(.horizontal, 10).padding(.bottom, 9)
        }
    }
}

/// 图像只负责展示。悬停不触发播放请求。
struct MediaArtwork: View {
    let url: URL?
    var fallbackURL: URL?
    var placeholderNumber: Int?
    var ratio: CGFloat = 16 / 9
    var radius: CGFloat = 8
    var pixels = 640
    var hovered = false
    var showPlay = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Color.clear.aspectRatio(ratio, contentMode: .fit)
            .overlay {
                if let placeholderNumber {
                    Pixon.control.overlay {
                        Text(String(placeholderNumber)).font(.system(size: 12, weight: .semibold))
                    }
                }
                if url != nil || fallbackURL != nil {
                    RemoteImage(url: url, fallbackURL: fallbackURL, maxPixelSize: pixels, showsPlaceholder: placeholderNumber == nil)
                        .scaleEffect(hovered && !reduceMotion ? 1.035 : 1)
                        .animation(.easeOut(duration: 0.16), value: hovered)
                } else if placeholderNumber == nil {
                    Pixon.control.overlay(Image(systemName: "film").font(.title).foregroundStyle(Pixon.muted))
                }
            }
            .overlay {
                if showPlay && hovered {
                    Color.black.opacity(0.24).overlay(Image(systemName: "play.circle").font(.system(size: 37)).foregroundStyle(.white))
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.07), lineWidth: 0.8))
            .accessibilityHidden(true)
    }
}

struct SaveButton: View {
    var match: LibraryMatch
    var size: CGFloat = 44
    @Environment(LibraryBrowser.self) private var browse
    var body: some View {
        let saved = browse.isSaved(match)
        IconAction(saved ? "bookmark.fill" : "bookmark", saved ? "移出稍后看" : "加入稍后看",
                   diameter: size, style: .plain, size: size * 0.42) {
            browse.toggleSaved(match)
        }
    }
}

extension LibraryMatch {
    @MainActor func image(in model: AppModel, poster: Bool = false, width: Int = 660) -> URL? {
        guard let client = model.server(serverID)?.client else { return nil }
        if poster { return client.imageURL(for: item, type: .primary, maxWidth: width) }
        return client.imageURL(for: item, type: .backdrop, maxWidth: width)
            ?? client.imageURL(for: item, type: .thumb, maxWidth: width)
            ?? client.imageURL(for: item, type: .primary, maxWidth: width)
    }

    @MainActor func play(in model: AppModel, openWindow: OpenWindowAction, resume: Bool = true) {
        guard item.isPlayable else { return }
        PlayAction(openWindow: openWindow, model: model, serverID: serverID)(item, resume: resume)
    }
}

struct MediaPoster: View {
    let source: LibraryMatch
    var subtitle: String?
    var pinned = false
    var progress = false
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @State private var over = false

    var body: some View {
        let item = source.item
        let server = model.server(source.serverID)
        let offline = server?.state == .offline
        Button {
            if offline { browse.showUnavailable = source.serverID }
            else { browse.detail(source) }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                MediaArtwork(url: source.image(in: model, poster: true, width: 400), ratio: 2 / 3, hovered: over)
                    .overlay(alignment: .bottom) {
                        if progress { WatchBar(item: item) }
                    }
                    .overlay(alignment: .topLeading) {
                        if offline {
                            Text("\(server?.name ?? "Emby") 离线").font(.caption).foregroundStyle(.white)
                                .padding(6).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6)).padding(8)
                        }
                    }
                Text(item.cardTitle).font(Pixon.itemTitle).lineLimit(1).padding(.top, 8)
                Text(pinned && model.servers.count > 1
                     ? [server?.name, item.productionYear.map(String.init)].compactMap { $0 }.joined(separator: " · ")
                     : subtitle ?? item.posterSubtitle)
                    .font(Pixon.itemCaption).foregroundStyle(Pixon.muted).lineLimit(1).padding(.top, 4)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .onHover { over = $0 }
        .contextMenu {
            MediaMenu(source: source)
            removeFromLater
        }
        .accessibilityActions { removeFromLater }
    }

    // 片单里保留移除操作，来源离线时也能整理已保存的影片。
    @ViewBuilder private var removeFromLater: some View {
        if pinned {
            Button("移出稍后看") { browse.toggleSaved(source) }
        }
    }
}

struct MediaMenu: View {
    let source: LibraryMatch
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("查看详情") { browse.detail(source) }
        if source.item.isPlayable && model.server(source.serverID)?.state != .offline {
            Button("播放") { source.play(in: model, openWindow: openWindow) }
            Button("从头播放") { source.play(in: model, openWindow: openWindow, resume: false) }
        }
    }
}

extension EmbyItem {
    /// 把同名影片和不同分集放在控件本身的名称里，单独浏览按钮时也能分辨。
    func spokenTitle(server: String?) -> String {
        [cardTitle, productionYear.map { "\($0) 年" }, sequenceText, server]
            .compactMap { $0 }.joined(separator: "，")
    }

    var posterSubtitle: String {
        [productionYear.map(String.init), genres?.first ?? kindLabel].compactMap { $0 }.joined(separator: "  ·  ")
    }
    var metadata: String {
        [productionYear.map(String.init), runtimeText, genres?.prefix(2).joined(separator: " · ")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }
    var watchPosition: String? {
        guard !isPlayed, let seconds = resumePositionSeconds else { return nil }
        return TimeFormat.clock(seconds)
    }
    var remainingLabel: String {
        if isPlayed { return "已看完" }
        if let left = remainingMinutes {
            let hours = left / 60, minutes = left % 60
            return "还剩 " + (hours > 0 ? "\(hours) 小时 " : "") + (minutes > 0 ? "\(minutes) 分钟" : "")
        }
        return kind == .episode ? "下一集" : runtimeText ?? "未开始"
    }
}
