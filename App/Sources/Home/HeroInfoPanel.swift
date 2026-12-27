import DesignSystem
import MediaServerKit
import SwiftUI
import TMDBKit

/// 三处首图共用文字基线、片源标识与按钮，使用真实片库的海报、剧照和字幕信息。
struct HeroInfoPanel<Actions: View, Pager: View>: View {
    enum Style { case home, server, detail }
    let style: Style
    let name: String
    var original: String?
    var summary: String?
    var description: String?
    let artworkID: String
    var imageURLs: [URL] = []
    var nextURL: URL?
    var server: ServerConnection?
    var quality: MediaSummary?
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var pager: () -> Pager
    @Environment(\.libraryLayout) private var layout
    @Environment(\.colorScheme) private var scheme

    private var height: CGFloat {
        switch style {
        case .home: layout.homeHeight
        case .server: layout.serverHeight
        case .detail: layout.detailHeight
        }
    }
    private var bottom: CGFloat {
        height * (style == .detail ? 0.10 : style == .server ? (layout.height <= 820 ? 0.09 : 0.11) : 0.14)
    }
    private var titleSize: CGFloat {
        let normal: CGFloat = switch style {
        case .home: min(80, max(46, layout.width * 0.0455))
        case .server: layout.height <= 680 ? 36 : min(62, max(39, layout.width * 0.0385))
        case .detail: min(62, max(38, layout.width * 0.0355))
        }
        return name.count > 8 ? normal * 0.82 : normal
    }

    var body: some View {
        let small = style == .server || layout.height <= 720
        let isDetail = style == .detail
        let light = !isDetail && scheme == .light
        let ink: Color = light ? Pixon.text : .white
        ZStack(alignment: .bottomLeading) {
            HeroBackdrop(urls: imageURLs, nextURL: nextURL, detail: isDetail, server: style == .server)
                .id(artworkID)
            VStack(alignment: .leading, spacing: 0) {
                if let original, !original.isEmpty, original.localizedCaseInsensitiveCompare(name) != .orderedSame {
                    Text(original).font(.system(size: small ? 16 : 19, design: .serif))
                        .tracking(0.5).foregroundStyle(ink.opacity(0.8))
                        .lineLimit(1).padding(.leading, 2).padding(.bottom, small ? 8 : 11)
                }
                Text(name)
                    .font(.system(size: titleSize, design: .serif))
                    .tracking(1).lineLimit(1).minimumScaleFactor(0.52)
                    .shadow(color: light ? .clear : .black.opacity(0.18), radius: 12)
                    .accessibilityAddTraits(.isHeader)
                if summary?.isEmpty == false || quality?.resolution != nil || server != nil {
                    HStack(spacing: 9) {
                        if let server {
                            SourceLink(server: server)
                            if summary?.isEmpty == false || quality?.resolution != nil {
                                Rectangle().fill(ink.opacity(0.35)).frame(width: 1, height: 15)
                            }
                        }
                        if let summary, !summary.isEmpty {
                            Text(summary).lineLimit(1).minimumScaleFactor(0.9)
                        }
                        if let quality { QualityBadges(summary: quality) }
                    }
                    .font(.system(size: small ? 13 : 14, weight: .medium))
                    .foregroundStyle(ink.opacity(0.89))
                    .padding(.top, small ? 11 : 17)
                }
                if let description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 15)).foregroundStyle(ink.opacity(0.86))
                        .lineSpacing(6).lineLimit(small ? 2 : 3)
                        .frame(maxWidth: min(layout.width * 0.40, 480), alignment: .leading)
                        .padding(.top, small ? 12 : 16)
                }
                HStack(spacing: small ? 10 : 12) { actions() }
                    .padding(.top, small ? 19 : 27)
            }
            .frame(maxWidth: layout.content * (isDetail ? 0.86 : light ? 0.50 : 0.72), alignment: .leading)
            .padding(.leading, layout.pad)
            .padding(.bottom, bottom)
        }
        .overlay(alignment: .bottomTrailing) {
            pager().padding(.trailing, layout.pad).padding(.bottom, bottom)
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(Pixon.base).clipped()
        .environment(\.colorScheme, isDetail ? .dark : scheme)
    }
}

struct QualityBadges: View {
    let summary: MediaSummary
    var body: some View {
        HStack(spacing: 5) {
            if let label = summary.resolution { badge(label) }
            if summary.dynamicRange != .sdr { badge(summary.dynamicRange.title) }
        }.fixedSize()
    }
    private func badge(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 4).frame(height: 17)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.6)))
    }
}

struct HeroPlayButton: View {
    let source: LibraryMatch
    var height: CGFloat = 44
    var featured = false
    var body: some View {
        let item = source.item
        let opened = model.activeSession?.isWatching(serverID: source.serverID, itemID: item.id) == true
        let watched = opened ? TimeFormat.clock(model.playbackEngine.currentTime) : item.watchPosition
        let label = opened ? "返回播放器" : item.isPlayed ? "重新播放" : watched != nil ? "继续播放" : "播放"
        let position = [featured ? nil : item.sequenceText, watched].compactMap { $0 }.joined(separator: " · ")
        Button { source.play(in: model, openWindow: openWindow) } label: {
            HStack(spacing: 10) {
                Image(systemName: opened ? "macwindow" : "play").font(.system(size: 14, weight: .semibold))
                Text(label)
                if !position.isEmpty {
                    Rectangle().fill(.foreground.opacity(0.2)).frame(width: 1, height: 17)
                    Text(position).font(.system(size: height < 42 ? 13 : 14, weight: .medium)).monospacedDigit()
                }
            }
            .minimumScaleFactor(0.8)
            .frame(width: featured ? 152 : nil)
        }
        .buttonStyle(PixonButton(.primary, height: height, padding: 21, size: height < 42 ? 14 : 15, radius: height / 2))
        .accessibilityLabel(label + item.spokenTitle(server: model.server(source.serverID)?.name))
        .accessibilityValue(watched ?? "")
    }
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
}

/// 只取媒体信息来展示画质和原名。切图不触发视频准备或播放。
struct FeaturedBanner: View {
    let choices: [LibraryMatch]
    let server: Bool
    @Binding var chosen: String?
    @State private var info: LibraryMatch?
    @State private var details: (ref: TMDBRef, title: TMDBTitle?)?
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !choices.isEmpty {
            let i = choices.firstIndex { $0.id == chosen } ?? 0
            let source = choices[i]
            let title = browse.index.parent(of: source)
            let item = info.flatMap { $0.id == source.id ? $0.item : nil } ?? source.item
            let meta = title.item.kind == .series ? title.item : item
            let ref = title.item.tmdbRef
            let tmdb = details?.ref == ref ? details?.title : nil
            let images = title.item.bannerURLs(using: model.server(title.serverID)?.client,
                                              alternate: model.tmdb?.imageURL(tmdb?.backdropPath, size: .original),
                                              waiting: model.tmdb != nil && ref != nil && details?.ref != ref)
            let next = choices[(i + 1) % choices.count]
            let height: CGFloat = server ? (layout.compact ? 36 : 39) : 44
            let quality = MediaSummary(source: item.mediaSources?.first ?? source.item.mediaSources?.first)
            // 推荐位切换电影和剧集时，季集号跟片名走，详情按钮的位置保持不动。
            let summary = [source.item.sequenceText, meta.metadata].compactMap { $0 }
                .filter { !$0.isEmpty }.joined(separator: "  ·  ")
            HeroInfoPanel(style: server ? .server : .home, name: title.item.cardTitle,
                          original: meta.originalTitle ?? tmdb?.originalTitle,
                          summary: summary, artworkID: title.id, imageURLs: images,
                          nextURL: choices.count > 1 ? browse.index.parent(of: next).image(in: model, width: 2560) : nil,
                          server: server ? nil : model.server(source.serverID), quality: quality) {
                if source.item.isPlayable { HeroPlayButton(source: source, height: height, featured: true) }
                Button { browse.detail(source, scoped: server) } label: {
                    Label("影片详情", systemImage: "info.circle")
                }
                .buttonStyle(PixonButton(scheme == .light ? .filled : .glass, height: height, padding: 20,
                                         size: height == 39 ? 14 : 15, radius: height / 2))
            } pager: {
                if choices.count > 1 {
                    if server { dots(i) }
                    else { thumbnails(i) }
                }
            }
            .task(id: source.id + ":" + (title.item.tmdbID.map(String.init) ?? "")) {
                // 同一片源的补充资料可能分次到达。沿用已展示的信息，切服或换片由上面的标识隔离。
                guard let client = model.server(source.serverID)?.client else { return }
                let data = try? await client.item(source.item.id)
                guard !Task.isCancelled else { return }
                if let data { info = LibraryMatch(serverID: source.serverID, item: data) }
                if let tmdb = model.tmdb, let ref {
                    let detail = try? await tmdb.details(ref)
                    guard !Task.isCancelled else { return }
                    details = (ref, detail)
                }
            }
            .onChange(of: choices.first?.id) { chosen = nil }
        }
    }

    private func select(_ i: Int) {
        guard !choices.isEmpty else { return }
        chosen = choices[(i + choices.count) % choices.count].id
    }
    private func dots(_ current: Int) -> some View {
        let style: PixonButton.Style = scheme == .light ? .plain : .glass
        return HStack(spacing: 9) {
            IconAction("chevron.left", "上一部新片", diameter: 30, style: style, size: 13) { select(current - 1) }
            HStack(spacing: 0) {
                ForEach(choices.indices, id: \.self) { i in
                    Button { select(i) } label: {
                        Capsule().fill(Pixon.text.opacity(i == current ? 1 : 0.46))
                            .frame(width: i == current ? 19 : 6, height: 6)
                            .frame(width: 30, height: 32).contentShape(Rectangle())
                    }.buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel(choices[i].item.cardTitle)
                        .help(choices[i].item.cardTitle)
                        .accessibilityAddTraits(i == current ? .isSelected : [])
                }
            }
            IconAction("chevron.right", "下一部新片", diameter: 30, style: style, size: 13) { select(current + 1) }
        }
        .frame(height: 39)
        .background(scheme == .light ? Pixon.base.opacity(0.85) : .clear, in: Capsule())
    }
    private func thumbnails(_ current: Int) -> some View {
        HStack(spacing: 9) {
            ForEach(choices.indices, id: \.self) { i in
                let entry = browse.index.parent(of: choices[i])
                Button { select(i) } label: {
                    MediaArtwork(url: entry.image(in: model, width: 300),
                                 fallbackURL: entry.image(in: model, poster: true, width: 300),
                                 placeholderNumber: i + 1, ratio: 1.72, radius: 5, pixels: 200)
                        .frame(width: layout.compact ? 46 : 62)
                        .padding(3)
                        .opacity(i == current ? 1 : 0.65)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(i == current ? Pixon.text : .clear, lineWidth: 1.5))
                }.buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel("切换至" + entry.item.cardTitle)
                    .help(entry.item.cardTitle)
                    .accessibilityAddTraits(i == current ? .isSelected : [])
            }
        }.frame(height: 44)
    }
}

private struct HeroBackdrop: View {
    let urls: [URL]
    let nextURL: URL?
    let detail: Bool
    let server: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    private struct Artwork {
        let url: URL
        let image: CGImage
        let focus: CGPoint?
    }
    @State private var artwork: Artwork?
    private static let target = CGPoint(x: 0.5, y: 0.32)

    /// 换片或换服会创建新的视图。同一部片等待更好的横图时，保留已经显示的海报。
    private var current: Artwork? {
        if let artwork { return artwork }
        guard let url = urls.first, let image = ImagePipeline.shared.cachedBackdrop(for: url) else { return nil }
        if server {
            guard let focus = BackdropFocus.server.cachedPoint(for: url) else { return nil }
            return Artwork(url: url, image: image.cgImage, focus: focus)
        }
        return Artwork(url: url, image: image.cgImage, focus: detail ? BackdropFocus.shared.cachedPoint(for: url) : nil)
    }

    var body: some View {
        let light = scheme == .light
        GeometryReader { geo in
            // 给单服导航留出独立空间，避免窄窗里标签和刷新键压住人眼。
            let top = server ? min(54, geo.size.height * 0.19) : 0
            let size = CGSize(width: geo.size.width * (server ? 0.78 : 0.82), height: geo.size.height - top)
            if let current {
                focusedImage(current.image, in: size, focus: current.focus)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .clipped()
                    .overlay(alignment: .top) {
                        if server {
                            LinearGradient(colors: [Pixon.base, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: light ? 54 : 26)
                        }
                    }
                    .offset(x: geo.size.width - size.width, y: top)
                    .id(current.url).transition(.opacity)
            }
        }
        .background(Pixon.base)
        .overlay {
            // 浅色下把遮罩集中在文字背后，画面中间的人脸保留原色。
            LinearGradient(stops: light ? [
                .init(color: Pixon.base, location: 0.22),
                .init(color: Pixon.base.opacity(0.90), location: 0.36),
                .init(color: Pixon.base.opacity(0.65), location: 0.48),
                .init(color: Pixon.base.opacity(0.08), location: 0.60),
                .init(color: .clear, location: 0.67)
            ] : [
                .init(color: Pixon.base, location: server ? 0.24 : 0.20),
                .init(color: Pixon.base.opacity(detail ? 0.82 : 0.64), location: 0.35),
                .init(color: .clear, location: detail ? 0.76 : 0.66)
            ], startPoint: .leading, endPoint: .trailing)
        }
        .overlay {
            LinearGradient(stops: [
                .init(color: Pixon.base, location: 0),
                .init(color: Pixon.base.opacity(0.41), location: server ? 0.10 : 0.19),
                .init(color: .clear, location: server ? 0.26 : light ? 0.40 : 0.56)
            ], startPoint: .bottom, endPoint: .top)
        }
        .accessibilityHidden(true)
        .task(id: urls.map(Optional.some) + [nextURL]) {
            guard !urls.isEmpty else { return }
            for candidate in urls {
                let loaded = try? await ImagePipeline.shared.backdrop(for: candidate, next: nextURL)
                guard !Task.isCancelled else { return }
                guard let loaded else { continue }
                if artwork?.url != candidate {
                    let focus = server ? await BackdropFocus.server.point(for: loaded.cgImage, url: candidate)
                                       : detail ? BackdropFocus.shared.cachedPoint(for: candidate) : nil
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion || artwork == nil ? nil : .easeInOut(duration: 0.18)) {
                        artwork = Artwork(url: candidate, image: loaded.cgImage, focus: focus)
                    }
                }
                if server, let nextURL, let next = ImagePipeline.shared.cachedBackdrop(for: nextURL) {
                    _ = await BackdropFocus.server.point(for: next.cgImage, url: nextURL)
                }
                // 后台为详情准备人脸取景，识别结果不再挪动已经看见的画面。
                _ = await BackdropFocus.shared.point(for: loaded.cgImage, url: candidate)
                return
            }
            artwork = nil
        }
    }

    /// 等比放大到铺满，再平移让焦点尽量落在目标位置；平移不会露出图片以外的空白。
    private func focusedImage(_ image: CGImage, in size: CGSize, focus: CGPoint?) -> some View {
        let imageWidth = CGFloat(image.width), imageHeight = CGFloat(image.height)
        let scale = max(size.width / imageWidth, size.height / imageHeight)
        let width = imageWidth * scale, height = imageHeight * scale
        func offset(_ target: CGFloat, _ focus: CGFloat, length: CGFloat, container: CGFloat) -> CGFloat {
            min(max(container * target - focus * length, container - length), 0)
        }
        let x = offset(Self.target.x, focus?.x ?? 0.5, length: width, container: size.width)
        // 单服横幅更矮，较高的剧照也要露出原图中线下方的主体。
        let preferred = server ? min((size.height - height) * 0.10, size.height - height * 0.60)
                               : (size.height - height) * (detail ? 0.29 : 0.17)
        let y = focus.map {
            if server {
                // 合照中较高的脸也要离开导航暗带；远景仍在可见范围内优先抬高主体。
                let top = offset(0.35, $0.y, length: height, container: size.height)
                let bottom = offset(0.48, $0.y, length: height, container: size.height)
                return min(bottom, max(top, preferred))
            }
            let detected = offset(Self.target.y, $0.y, length: height, container: size.height)
            return min(preferred + 14, max(preferred - 14, detected))
        } ?? preferred
        return Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: width, height: height)
            .offset(x: x, y: y)
    }
}
