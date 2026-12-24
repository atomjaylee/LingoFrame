import DesignSystem
import MediaServerKit
import SwiftUI
import TMDBKit

/// 首页保留全窗剧照，先续播和学习，再浏览资源库已有的推荐和其他作品。
struct HomeView: View {
    let openLibraryPage: () -> Void
    let windowHeight: Double
    let showStudy: (StudySection) -> Void

    @Environment(\.theme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.contentLeadingInset) private var inset
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var resume: [(serverID: String, item: EmbyItem)] = []
    @State private var heroIndex = 0
    @State private var heroHovered = false
    /// 往下滚动时大图压暗的程度，0 到 1。内容盖上来后大图退成背景，不再和海报行抢视线。
    @State private var scrollDim = 0.0

    private var store: RecommendationStore { model.recommendations }

    private func backdropURL(_ title: TMDBTitle?) -> URL? {
        model.tmdb?.imageURL(title?.highResolutionBackdropPath ?? title?.backdropPath, size: .original)
    }

    private func moveHero(by offset: Int, count: Int) {
        guard count > 1 else { return }
        heroIndex = (heroIndex + offset + count) % count
    }

    var body: some View {
        let titles = store.titles
        let shelves = HomeShelves(refs: titles.mapValues(\.ref)) { model.match($0) != nil }
        let heroes = shelves.heroes.compactMap { titles[$0.id] }
        let index = heroes.indices.contains(heroIndex) ? heroIndex : 0
        let hero = heroes.isEmpty ? nil : heroes[index]
        let nextBackdropURL = heroes.count > 1 ? backdropURL(heroes[(index + 1) % heroes.count]) : nil
        return GeometryReader { geo in
            let scale = min(1, max(0.8, geo.size.width / 1440))
            // 预留续播卡片和学习栏的高度，最小窗口下仍能看到两行。
            let height = max(300, min(windowHeight * 0.56, windowHeight - 340))
            ZStack(alignment: .topLeading) {
                if model.tmdb != nil {
                    HeroBackdrop(url: backdropURL(hero))
                        .overlay {
                            LinearGradient(stops: [.init(color: .clear, location: 0.23),
                                                   .init(color: .black.opacity(0.42), location: 0.54),
                                                   .init(color: Color(white: 0.045), location: 0.96)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        .overlay {
                            RadialGradient(colors: [.black.opacity(0.46), .clear],
                                           center: UnitPoint(x: 0.31, y: 0.5), startRadius: 0, endRadius: 340)
                        }
                        .overlay { Color.black.opacity(scrollDim * 0.78).allowsHitTesting(false) }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: theme.metrics.space(6)) {
                        if model.tmdb == nil {
                            onboarding(height: 280)
                        } else if let hero {
                            heroSection(hero, heroes: heroes, index: index, height: height, scale: scale)
                        } else if store.isLoading {
                            ProgressView().frame(maxWidth: .infinity).frame(height: height)
                        } else {
                            Color.clear.frame(height: 32)
                        }
                        if !resume.isEmpty { continueRow(scale: scale) }
                        HomeStudyStrip(showStudy: showStudy)
                        if !shelves.library.isEmpty {
                            catalogRow("资源库已有", entries: shelves.library)
                        }
                        if !shelves.discover.isEmpty {
                            catalogRow("发现更多", entries: shelves.discover)
                        }
                    }
                    .padding(.bottom, 48)
                }
                .scrollIndicators(.never)
                // 滚过大图的一半时压到最暗；按 2% 取整，滚动时不会每一帧都刷新整页。
                .onScrollGeometryChange(for: Double.self) { geometry in
                    let offset = max(geometry.contentOffset.y + geometry.contentInsets.top, 0)
                    return (min(offset / max(windowHeight * 0.4, 1), 1) * 50).rounded() / 50
                } action: { _, dim in
                    scrollDim = dim
                }
            }
            .ignoresSafeArea()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: hero?.ref)
            .onChange(of: heroes.count) { if !heroes.indices.contains(heroIndex) { heroIndex = 0 } }
        }
        // 剧照铺满整页时文字一律白色；还没有 TMDB 时跟随外观设置。
        .environment(\.colorScheme, model.tmdb == nil ? colorScheme : .dark)
        .overlay(alignment: .bottom) {
            if let message = store.errorMessage { ErrorBanner(message: message) {} }
        }
        .task(id: model.tmdb.map(ObjectIdentifier.init)) {
            if let tmdb = model.tmdb { await store.load(using: tmdb) }
        }
        .task(id: "\(model.servers.map { "\($0.id)-\($0.state)" })-\(model.watchProgressRevision)") { await loadResume() }
        .task(id: nextBackdropURL) {
            guard let url = nextBackdropURL else { return }
            _ = try? await ImagePipeline.shared.image(for: url, maxPixelSize: 4096)
        }
    }

    // MARK: 第一屏

    private func heroSection(_ title: TMDBTitle, heroes: [TMDBTitle], index: Int, height: Double, scale: Double) -> some View {
        HStack(alignment: .bottom, spacing: 24) {
            heroPanel(title, scale: scale)
            Spacer(minLength: 0)
            if heroes.count > 1 {
                HStack(spacing: 10) {
                    Button { moveHero(by: -1, count: heroes.count) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("上一张海报").help("上一张")
                    carouselDots(heroes, current: index, scale: scale)
                    Button { moveHero(by: 1, count: heroes.count) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("下一张海报").help("下一张")
                }
                .buttonStyle(RexBackButtonStyle())
            }
        }
        .padding(.trailing, RexChrome.contentTrailing)
        .frame(height: height, alignment: .bottom)
        .background {
            NavigationLink(value: detailRoute(title.ref)) {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(ClickablePlainButtonStyle())
            .accessibilityLabel("查看\(title.title)海报详情")
        }
        .contentShape(Rectangle())
        .onHover { heroHovered = $0 }
        .padding(.leading, inset)
    }

    private func heroPanel(_ title: TMDBTitle, scale: Double) -> some View {
        NavigationLink(value: detailRoute(title.ref)) {
            VStack(alignment: .leading, spacing: 0) {
                TitleLogo(title: title, tmdb: model.tmdb, height: 94 * scale, maxWidth: 280 * scale)
                HStack(spacing: 8) {
                    if let rating = title.voteAverage {
                        RatingBadge(.tmdb, text: "TMDB")
                        Text(String(format: "%.1f", rating))
                    }
                    if let year = title.year { Text(String(year)) }
                    Text(title.genres.prefix(2).joined(separator: " · ")).lineLimit(1)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.top, 12)
                if let overview = title.overview {
                    Text(overview)
                        .font(.system(size: 14, weight: .medium))
                        .lineSpacing(3).lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.top, 8)
                }
            }
            .frame(width: 460 * scale, alignment: .leading)
            .shadow(color: .black.opacity(0.5), radius: 6, y: 1)
            .foregroundStyle(.white)
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .accessibilityLabel("查看\(title.title)详情")
    }

    private func carouselDots(_ heroes: [TMDBTitle], current: Int, scale: Double) -> some View {
        HStack(spacing: 0) {
            ForEach(heroes.indices, id: \.self) { index in
                CarouselPageButton(title: heroes[index].title, isCurrent: current == index,
                                   isPaused: heroHovered || scrollDim > 0.5 || scenePhase != .active || reduceMotion, scale: scale,
                                   select: { heroIndex = index }, advance: { moveHero(by: 1, count: heroes.count) })
                    .id(heroes[index].ref)
            }
        }
        .frame(height: 24 * scale)
    }

    /// 还没填写 TMDB 密钥时的引导。
    private func onboarding(height: Double) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("看剧学英语").font(.system(size: 44, weight: .bold))
            Text("填写 TMDB 密钥后，首页会自动展示适合学英语的剧集和电影，配上高清海报、片名 Logo 和中文简介。")
                .font(.system(size: 15)).foregroundStyle(.secondary).frame(maxWidth: 560, alignment: .leading)
            HStack(spacing: 12) {
                SettingsLink { PillLabel("填写 TMDB 密钥", systemImage: "key") }
                    .buttonStyle(RexPillButtonStyle())
                if model.servers.isEmpty {
                    Button(action: openLibraryPage) { PillLabel("添加资源库", systemImage: "externaldrive.badge.plus") }
                        .buttonStyle(RexPillButtonStyle(dimmed: true))
                }
            }
        }
        .padding(.leading, inset)
        .frame(height: height, alignment: .bottomLeading)
    }

    // MARK: 行

    private func rowTitle(_ title: String) -> some View {
        Text(title).themedFont(.title2).accessibilityAddTraits(.isHeader)
            .padding(.leading, inset)
    }

    private func continueRow(scale: Double) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.space(2)) {
            rowTitle("继续观看")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: theme.metrics.space(4)) {
                    ForEach(resume.indices, id: \.self) { index in
                        let entry = resume[index]
                        HomeResumeCard(serverID: entry.serverID, item: entry.item, scale: scale)
                            .frame(width: 250 * scale)
                    }
                }
                .padding(.leading, inset)
                .padding(.trailing, RexChrome.contentTrailing)
                .padding(.vertical, 4 * scale)
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func catalogRow(_ name: String, entries: [CatalogEntry]) -> some View {
        let items = entries.compactMap { entry in store.titles[entry.id].map { (entry, $0) } }
        return VStack(alignment: .leading, spacing: theme.metrics.space(2)) {
            rowTitle(name)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: theme.metrics.space(4)) {
                    ForEach(items, id: \.0.id) { entry, title in
                        NavigationLink(value: detailRoute(title.ref)) {
                            MediaCard(title: title.title,
                                      subtitle: title.year.map(String.init),
                                      imageURL: model.tmdb?.imageURL(title.posterPath, size: .poster),
                                      badge: BadgeModel(entry.level, kind: .accent))
                        }
                        .buttonStyle(ClickablePlainButtonStyle())
                        .frame(width: theme.metrics.posterWidth)
                        .help(entry.reason)
                    }
                }
                .padding(.leading, inset)
                .padding(.trailing, RexChrome.contentTrailing)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
            .mediaCardStyle(PosterTileStyle())
        }
    }

    // MARK: 数据

    private func detailRoute(_ ref: TMDBRef) -> Route {
        let match = model.match(ref)
        return .detail(DetailTarget(tmdb: ref, serverID: match?.serverID, item: match?.item))
    }

    private func loadResume() async {
        let servers = model.servers.map { ($0.id, $0.state == .offline ? nil : $0.client) }
        let fresh = await model.libraryStore.loadResume(servers) { resume = $0 }
        guard !Task.isCancelled else { return }
        await model.prepareHistory(fresh)
    }
}

/// 当前页圆点兼作倒计时：进度按逐帧时间计算，避免定时器累加带来的跳动；计时更新只刷新这一枚按钮。
private struct CarouselPageButton: View {
    let title: String
    let isCurrent: Bool
    let isPaused: Bool
    let scale: Double
    let select: @MainActor () -> Void
    let advance: @MainActor () -> Void

    private static let duration: TimeInterval = 7

    /// 暂停前已经走过的秒数。
    @State private var elapsed: TimeInterval = 0
    /// 本段计时的起点，暂停时为 nil。
    @State private var runStart: Date?
    /// 重新计时时递增，用来重启切换任务。
    @State private var cycle = 0

    private var isRunning: Bool { isCurrent && !isPaused }

    private func progress(at date: Date) -> Double {
        let running = runStart.map { date.timeIntervalSince($0) } ?? 0
        return min(max((elapsed + running) / Self.duration, 0), 1)
    }

    private func restart() {
        elapsed = 0
        runStart = isRunning ? .now : nil
        cycle += 1
    }

    var body: some View {
        Button {
            if isCurrent { restart() }
            select()
        } label: {
            Group {
                if isCurrent {
                    TimelineView(.animation(minimumInterval: nil, paused: !isRunning)) { context in
                        Capsule().fill(.white.opacity(0.3))
                            .overlay { CarouselProgressFill(progress: progress(at: context.date)).fill(.white) }
                            .clipShape(Capsule())
                            .frame(width: 28 * scale, height: 6 * scale)
                    }
                } else {
                    Circle().fill(.white.opacity(0.35))
                        .frame(width: 6 * scale, height: 6 * scale)
                }
            }
            .frame(width: (isCurrent ? 36 : 16) * scale, height: 24 * scale)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .accessibilityLabel("切换至\(title)")
        .accessibilityValue(isCurrent ? (isPaused ? "当前显示，轮播已暂停" : "当前显示，\(Int(ceil((1 - progress(at: .now)) * Self.duration)))秒后切换") : "")
        .onAppear { if isRunning, runStart == nil { runStart = .now } }
        .onChange(of: isCurrent) { restart() }
        .onChange(of: isPaused) {
            guard isCurrent else { return }
            if isPaused {
                if let runStart { elapsed += Date.now.timeIntervalSince(runStart) }
                runStart = nil
            } else {
                runStart = .now
            }
        }
        .task(id: "\(isRunning)-\(cycle)") {
            guard isRunning else { return }
            try? await Task.sleep(for: .seconds(max(Self.duration - elapsed, 0)))
            guard !Task.isCancelled else { return }
            advance()
        }
    }
}

/// 进度条的白色部分。用路径而不是改 frame 宽度来画：frame 会按整像素取整，
/// 28pt 的条走 7 秒每 0.125 秒才挪一个像素，看起来一跳一跳；路径带抗锯齿，可以按亚像素平滑移动。
private struct CarouselProgressFill: Shape {
    var progress: Double

    func path(in rect: CGRect) -> Path {
        let width = rect.width * progress
        return Path(roundedRect: CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height),
                    cornerRadius: min(rect.height, width) / 2)
    }
}

private struct HomeResumeCard: View {
    let serverID: String
    let item: EmbyItem
    let scale: Double
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    @Environment(\.theme) private var theme
    private var play: PlayAction { PlayAction(openWindow: openWindow, model: model, serverID: serverID) }

    private var imageURL: URL? {
        let client = model.server(serverID)?.client
        return client?.imageURL(for: item, type: .backdrop, maxWidth: 720)
            ?? client?.imageURL(for: item, type: .thumb, maxWidth: 720)
    }

    private var episode: String? {
        guard item.kind == .episode, let number = item.indexNumber else { return nil }
        return item.parentIndexNumber.map { "第 \($0) 季 · 第 \(number) 集" } ?? "第 \(number) 集"
    }

    private var playbackTime: String {
        if let raw = item.userData?.lastPlayedDate,
           let date = (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: .iso8601)) {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            // 服务器时钟可能比本机快一点，刚播过的会显示成「1分钟后」，不让它超过现在。
            return formatter.localizedString(for: min(date, .now), relativeTo: .now)
        }
        return item.remainingText ?? item.runtimeText ?? "继续观看"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2 * scale) {
            Button { play(item) } label: {
                VStack(alignment: .leading, spacing: 7 * scale) {
                    Color.clear
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay { RemoteImage(url: imageURL, maxPixelSize: 720) }
                        .clipped()
                        .overlay(alignment: .bottom) {
                            if let progress = item.progress {
                                ProgressCapsule(value: progress, height: 2 * scale)
                                    .padding(.horizontal, 10 * scale)
                                    .padding(.bottom, 9 * scale)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: theme.metrics.radiusMd, style: .continuous))
                    HStack(alignment: .firstTextBaseline, spacing: 6 * scale) {
                        Text(item.cardTitle).font(.system(size: 14, weight: .semibold))
                        if let episode {
                            Text(episode).font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ClickablePlainButtonStyle())
            .accessibilityLabel("继续观看\(item.cardTitle)\(episode.map { "，\($0)" } ?? "")")
            HStack {
                Text(playbackTime).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Menu { playbackActions } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13 * scale, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("\(item.cardTitle)播放选项")
            }
        }
        .foregroundStyle(.primary)
        .contextMenu { playbackActions }
    }

    @ViewBuilder private var playbackActions: some View {
        Button("继续播放") { play(item) }
        Button("从头播放") { play(item, resume: false) }
    }
}

/// 片名 Logo：TMDB 有 Logo 就显示透明 PNG，没有就用细体大字。
struct TitleLogo: View {
    let title: TMDBTitle
    let tmdb: TMDBClient?
    var height: Double = 120
    var maxWidth: Double = 460
    @Environment(\.theme) private var theme

    var body: some View {
        if let url = tmdb?.imageURL(title.logoPath, size: .original) {
            RemoteImage(url: url, maxPixelSize: 1200, contentMode: .fit, showsPlaceholder: false)
                .frame(maxWidth: maxWidth, maxHeight: height, alignment: .bottomLeading)
                .frame(height: height, alignment: .bottomLeading)
                .shadow(color: .black.opacity(0.3), radius: 10)
                .accessibilityLabel(title.title)
        } else {
            Text(title.originalTitle ?? title.title).themedFont(.mediaTitle).lineLimit(2)
        }
    }
}

#Preview("首页 · 初始状态") {
    NavigationStack {
        HomeView(openLibraryPage: {}, windowHeight: 760, showStudy: { _ in })
    }
    .appEnvironment(AppModel())
    .frame(width: 1200, height: 760)
}
