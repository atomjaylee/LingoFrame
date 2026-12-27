import DesignSystem
import MediaServerKit
import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var expanded = false
    @State private var featureID: String?

    var body: some View {
        let online = Set(model.servers.filter { $0.state != .offline }.map(\.id))
        let recent = Array(browse.index.titles.lazy.filter { online.contains($0.serverID) }.prefix(layout.posterCount))
        let watching = browse.index.unique(browse.resume.filter { online.contains($0.serverID) })
        let choices = Array(browse.index.unique(watching + recent.filter(\.item.isPlayable)).prefix(3))
        // 切换推荐封面时，续播卡片保持原顺序，展开后包含首屏主推的作品。
        let rest = watching.filter { $0.id != choices.first?.id }
        let followed = browse.followed(in: model)
        let columns = layout.compact ? 2 : 4
        let saved = Array(browse.later(in: model).prefix(layout.posterCount))
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !choices.isEmpty {
                    FeaturedBanner(choices: choices, server: false, chosen: $featureID)
                }
                VStack(alignment: .leading, spacing: 24) {
                    if browse.showContinue && !watching.isEmpty {
                        VStack(spacing: 14) {
                            HStack {
                                SectionTitle("继续观看")
                                Spacer()
                                Button("收起") { browse.showContinue = false }
                                    .buttonStyle(PixonButton(.quiet, padding: 0, size: 13))
                            }.frame(height: 32)
                            LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 24) {
                                ForEach(watching) { ResumeTile(source: $0, showSource: true) }
                            }
                        }
                    } else if !rest.isEmpty {
                        ResumeStrip(items: rest, showSource: true) { browse.showContinue = true }
                    }
                    if !followed.isEmpty {
                        VStack(spacing: 14) {
                            HStack {
                                SectionTitle("追剧更新")
                                Spacer()
                                if followed.count > columns {
                                    Button(expanded ? "收起" : "全部 \(followed.count) 部") { expanded.toggle() }
                                        .buttonStyle(PixonButton(.quiet, padding: 0, size: 13))
                                }
                            }.frame(height: 32)
                            LazyVGrid(columns: layout.columns(columns), spacing: 17) {
                                ForEach(followed.prefix(expanded ? followed.count : columns)) { update in
                                    UpdateTile(update: update, showSource: true)
                                }
                            }
                        }
                    }
                    if !recent.isEmpty {
                        PosterRow("最近入库", entries: recent) { browse.select(.library) }
                    }
                    if !saved.isEmpty { PosterRow("稍后看", entries: saved) { browse.select(.later) } }
                }.padding(.horizontal, layout.pad)
                    .padding(.top, choices.isEmpty ? 38 : 5).padding(.bottom, 46)

                if choices.isEmpty && recent.isEmpty && saved.isEmpty {
                    if browse.loadingResume || model.servers.contains(where: \.isRefreshing) {
                        ProgressView("正在读取媒体库").frame(maxWidth: .infinity).frame(height: layout.height * 0.6)
                    } else {
                        ContentUnavailableView {
                            Label(online.isEmpty ? "没有在线的服务器" : "还没有影片", systemImage: online.isEmpty ? "wifi.slash" : "film")
                        } description: {
                            Text("连接 Emby 后，最近观看的影片和剧集会显示在这里。")
                        } actions: {
                            Button("管理服务器") { browse.select(.servers) }.buttonStyle(PixonButton(.selected))
                            Button("连接 Emby") { browse.showAdd = true }.buttonStyle(PixonButton())
                        }.frame(height: layout.height * 0.62)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Pixon.base)
        .scrollIndicators(.never)
    }
}

struct PosterRow: View {
    let name: String
    let entries: [LibraryMatch]
    let action: () -> Void
    @Environment(\.libraryLayout) private var layout
    init(_ name: String, entries: [LibraryMatch], action: @escaping () -> Void) {
        self.name = name
        self.entries = entries
        self.action = action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle(name, action: action).frame(height: 32)
            LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 22) {
                ForEach(entries.prefix(layout.posterCount)) { MediaPoster(source: $0) }
            }
        }
    }
}

/// 左右翻页与触控板共用同一条滚动区域。只有横图中央的播放键直接续播。
struct ResumeStrip: View {
    var items: [LibraryMatch]
    var showSource: Bool
    var action: () -> Void
    @Environment(\.libraryLayout) private var layout
    @State private var first: String?

    var body: some View {
        let count = layout.landscapeCount
        VStack(alignment: .leading, spacing: showSource ? 14 : 13) {
            HStack {
                SectionTitle("继续观看", action: action)
                Spacer()
                if items.count > count {
                    IconAction("chevron.left", "上一组续播内容", size: 13) { move(-count) }
                    IconAction("chevron.right", "下一组续播内容", size: 13) { move(count) }
                }
            }.frame(height: showSource ? 32 : 30)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: layout.gap) {
                    ForEach(items) { item in
                        ResumeTile(source: item, showSource: showSource)
                            .frame(width: layout.itemWidth(count)).id(item.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $first, anchor: .leading)
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func move(_ delta: Int) {
        let current = items.firstIndex { $0.id == first } ?? 0
        let last = max(0, items.count - layout.landscapeCount)
        let next = current + delta
        let target = delta > 0 ? (current >= last ? 0 : min(last, next)) : (current == 0 ? last : max(0, next))
        if items.indices.contains(target) { withAnimation(.easeOut(duration: 0.22)) { first = items[target].id } }
    }
}

struct ResumeTile: View {
    let source: LibraryMatch
    var showSource: Bool
    @State private var hovering = false
    @FocusState private var playFocused: Bool
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @Environment(\.openWindow) private var openWindow

    private var ratio: CGFloat {
        if showSource { return 16 / 9 }
        let width = layout.itemWidth(layout.landscapeCount)
        if layout.height <= 680 { return width / (layout.height * 0.14) }
        if layout.height <= 740 { return width / min(layout.height * 0.156, layout.width * 0.12) }
        return 1.94
    }

    var body: some View {
        let item = source.item
        let server = model.server(source.serverID)
        let offline = server?.state == .offline
        let spoken = item.spokenTitle(server: server?.name)
        let url = item.kind == .episode ? server?.client.imageURL(for: item, type: .primary, maxWidth: 660) : nil
        let detailLabel = spoken + (offline ? "，来源离线，查看连接选项" : "，查看详情")
        let showDetail = {
            if offline { browse.showUnavailable = source.serverID }
            else { browse.detail(source) }
        }
        VStack(alignment: .leading, spacing: 0) {
            Button(action: showDetail) {
                MediaArtwork(url: url ?? source.image(in: model),
                             fallbackURL: source.image(in: model, poster: url == nil),
                             ratio: ratio, hovered: hovering)
                    .overlay(alignment: .bottom) { WatchBar(item: item) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(ClickablePlainButtonStyle())
            .accessibilityLabel(detailLabel)
            .accessibilityValue(item.watchPosition ?? "")
            .overlay {
                if !offline && item.isPlayable {
                    Button { source.play(in: model, openWindow: openWindow) } label: {
                        // 保留可聚焦的点击区，只在悬停或键盘选中时显示图标。
                        Circle().fill(.clear)
                            .frame(width: 44, height: 44)
                            .overlay {
                                if hovering || playFocused {
                                    Circle().fill(.black.opacity(0.58))
                                        .strokeBorder(.white.opacity(0.8), lineWidth: 1.5)
                                        .overlay(Image(systemName: "play.fill").font(.system(size: 17)).foregroundStyle(.white))
                                }
                            }
                            .hoverTransition(value: hovering)
                            .contentShape(Circle())
                    }
                    .buttonStyle(ClickablePlainButtonStyle())
                    .focused($playFocused)
                    .accessibilityLabel("播放" + spoken)
                    .accessibilityValue(item.watchPosition ?? "")
                }
            }
            .onHover { hovering = $0 }
            HStack(spacing: 4) {
                Button(item.cardTitle, action: showDetail)
                    .buttonStyle(ClickablePlainButtonStyle())
                    .font(.system(size: 14, weight: .medium)).lineLimit(1)
                    .accessibilityHidden(true) // 横图已经提供同一部作品的详情入口。
                Spacer(minLength: 0)
                if let server, showSource {
                    SourceLink(server: server, compact: true)
                        .frame(maxWidth: layout.itemWidth(layout.landscapeCount) * 0.3, alignment: .trailing)
                }
                Menu { MediaMenu(source: source) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium))
                        .frame(width: 25, height: 25).contentShape(Rectangle())
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .foregroundStyle(Pixon.muted).accessibilityLabel(spoken + "，更多操作")
            }
            .frame(height: 25).padding(.top, 6)
            Text([offline ? "离线" : nil, item.sequenceText, item.remainingLabel].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 13)).foregroundStyle(Pixon.muted).lineLimit(1).padding(.top, 2)
        }.contextMenu { MediaMenu(source: source) }
    }
}

struct UpdateTile: View {
    let update: EpisodeUpdate
    var showSource = false
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        let source = update.episode
        let item = source.item
        let show = browse.index.parent(of: source)
        let width = showSource ? max(62, layout.width * 0.052) : layout.height <= 740 ? 50 : max(61, layout.width * 0.0505)
        HStack(spacing: 14) {
            Button { browse.detail(source) } label: {
                MediaArtwork(url: show.image(in: model, poster: true, width: 230), ratio: 2 / 3, radius: 7, pixels: 320)
                    .frame(width: min(98, width))
            }.accessibilityLabel(item.cardTitle + "详情")
            VStack(alignment: .leading, spacing: 6) {
                Button(item.seriesName ?? show.item.displayName) { browse.detail(source) }
                    .font(.system(size: 15, weight: .medium)).lineLimit(1)
                Text(item.updatedText).font(.system(size: 13)).foregroundStyle(Pixon.muted).lineLimit(1).minimumScaleFactor(0.8)
                if let server = model.server(source.serverID), showSource {
                    SourceLink(server: server).foregroundStyle(Pixon.muted)
                } else if let date = EmbyItem.timestamp(update.created) {
                    Text(date.relativeLabel).font(.system(size: 12)).foregroundStyle(Pixon.muted)
                }
            }
            Spacer(minLength: 0)
        }.buttonStyle(ClickablePlainButtonStyle())
    }
}
