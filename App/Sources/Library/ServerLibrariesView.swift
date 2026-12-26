import DesignSystem
import MediaServerKit
import SwiftUI

/// 单台服务器的入口。概览、各库和时间线均通过这台服务器自己的连接获取。
struct ServerLibrariesView: View {
    let serverID: String
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var scrolled = false
    @State private var expanded = false
    @State private var featureID: String?
    @State private var firstLibrary: String?
    @State private var hoveredLibraryID: String?
    @State private var overviewPosition = ScrollPosition(edge: .top)
    @State private var selectedLibrary: String?
    @State private var localResume: [LibraryMatch]?

    private var continued: [LibraryMatch] {
        localResume ?? browse.resume.filter { $0.serverID == serverID }
    }
    private var inOverview: Bool { browse.serverLane == nil && !browse.showContinue }
    private var barHeight: CGFloat { layout.height <= 820 ? 58 : 69 }

    var body: some View {
        if let server = model.server(serverID) {
            let ready = server.state != .offline && !server.libraries.isEmpty
            ZStack(alignment: .top) {
                Pixon.base
                if server.state == .offline {
                    offline(server)
                } else if !ready {
                    if server.isRefreshing || server.state == .idle {
                        ProgressView("正在读取媒体库").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView {
                            Label("还没有媒体库", systemImage: "folder.badge.plus")
                        } description: {
                            Text("已连接 \(server.name)，在 Emby 中添加媒体库后回来刷新。")
                        } actions: {
                            Button("刷新媒体库") { refresh(server) }.buttonStyle(PixonButton(.selected))
                        }
                    }
                } else if let lane = browse.serverLane {
                    ServerTimeline(server: server, lane: lane, selectedLibrary: $selectedLibrary)
                        .padding(.top, barHeight).id(lane)
                } else if browse.showContinue {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            HStack {
                                IconAction("chevron.left", "返回概览") { browse.back() }
                                SectionTitle("继续观看", size: 26)
                            }
                            LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 24) {
                                ForEach(continued) { ResumeTile(source: $0, showSource: false) }
                            }
                        }.padding(.horizontal, layout.pad).padding(.vertical, 24)
                    }.padding(.top, barHeight)
                } else {
                    overview(server)
                }
                ServerHeader(server: server, ready: ready, solid: !inOverview || scrolled || !ready,
                             refresh: { refresh(server) }, scrollToTop: { overviewPosition.scrollTo(edge: .top) })
            }
            .onChange(of: browse.serverLane) { selectedLibrary = nil }
            .task(id: "\(server.id)-\(server.state)-\(model.watchProgressRevision)") {
                guard server.state != .offline else { localResume = nil; return }
                let loaded = await server.client.continueWatching().map(\.item)
                guard !Task.isCancelled else { return }
                localResume = loaded.map { LibraryMatch(serverID: server.id, item: $0) }
                await model.prepareHistory(loaded.map { (server.id, $0) })
            }
        }
    }

    private func refresh(_ server: ServerConnection) {
        model.libraryStore.markStale(serverID: server.id)
        Task {
            await server.refresh()
            if server.state != .offline {
                let fresh = await server.client.continueWatching()
                localResume = fresh.map { LibraryMatch(serverID: server.id, item: $0.item) }
            }
        }
    }

    private func offline(_ server: ServerConnection) -> some View {
        let other = model.servers.first { $0.id != serverID && $0.state == .online }
        return VStack(spacing: 18) {
            HStack { ServerIcon(server: server, size: 54); Image(systemName: "wifi.slash").font(.title) }
            Text(server.name + (server.loginExpired ? " 登录已过期" : " 暂时离线")).font(.system(size: 26, weight: .bold))
            Text(server.loginExpired ? "请用原服务器地址和账号重新登录，观看记录已保留。" :
                 other == nil ? "已保留观看记录。请检查网络或在管理服务器中核对连接。" : "已保留观看记录。可以重试，或切换到在线的服务器。")
                .foregroundStyle(Pixon.muted)
            HStack(spacing: 12) {
                Button(server.loginExpired ? "重新添加" : "重新连接") {
                    if server.loginExpired { browse.showAdd = true } else { refresh(server) }
                }.buttonStyle(PixonButton(.selected, height: 40, radius: 20))
                if let other {
                    Button("切到 \(other.name)") { browse.select(.server(other.id)) }.buttonStyle(PixonButton(height: 40, radius: 20))
                } else {
                    Button("管理服务器") { browse.select(.servers) }.buttonStyle(PixonButton(height: 40, radius: 20))
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func overview(_ server: ServerConnection) -> some View {
        let choices = server.inventory.movies.isEmpty ? Array(continued.prefix(3)) : Array(server.inventory.movies.prefix(3))
        let gap: CGFloat = layout.height <= 680 ? 12 : layout.height <= 820 ? 16 : 21
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !choices.isEmpty {
                    FeaturedBanner(choices: choices, server: true, chosen: $featureID)
                } else {
                    Pixon.black.frame(height: layout.serverHeight)
                        .overlay { if server.isRefreshing { ProgressView() } }
                }
                VStack(alignment: .leading, spacing: gap) {
                    rooms(server)
                    if !continued.isEmpty {
                        ResumeStrip(items: continued, showSource: false) { browse.showContinue = true }
                    }
                    ForEach(server.lanes, id: \.self) { lane in
                        laneOverview(lane, server: server)
                    }
                    if !server.inventory.unavailable.isEmpty {
                        HStack {
                            Text("有 \(server.inventory.unavailable.count) 个库未能完整刷新").foregroundStyle(Pixon.muted)
                            Button("重试") { refresh(server) }.buttonStyle(PixonButton())
                        }
                    }
                }
                .padding(.horizontal, layout.pad)
                .padding(.top, layout.height <= 820 ? 2 : 3).padding(.bottom, 42)
            }
        }
        .scrollPosition($overviewPosition).scrollIndicators(.never)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 24 } action: { _, value in scrolled = value }
    }

    private func rooms(_ server: ServerConnection) -> some View {
        let libraries = server.libraries
        let count = layout.roomCount
        let gap = min(22, max(11, layout.width * 0.0112))
        let width = (layout.content - CGFloat(count - 1) * gap) / CGFloat(count)
        let height = width * 9 / 16
        return VStack(spacing: layout.height <= 820 ? 9 : 13) {
            HStack(spacing: 6) {
                SectionTitle("我的媒体", size: layout.height <= 820 ? 18 : 20)
                if let hoveredLibraryID, let name = server.shelfName(hoveredLibraryID) {
                    Text(name).font(.system(size: 13)).foregroundStyle(Pixon.muted)
                        .lineLimit(1).padding(.leading, 6).accessibilityHidden(true)
                }
                Spacer()
                if libraries.count > count {
                    Button(expanded ? "收起" : "全部 \(libraries.count) 个库") { expanded.toggle(); firstLibrary = nil }
                        .buttonStyle(PixonButton(.quiet, height: 28, padding: 4, size: 13))
                    if !expanded {
                        IconAction("chevron.left", "上一组媒体库", diameter: 32, size: 13) { shiftRooms(-count, libraries) }
                        IconAction("chevron.right", "下一组媒体库", diameter: 32, size: 13) { shiftRooms(count, libraries) }
                    }
                }
            }.frame(height: 30)
            if expanded {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap), count: count), spacing: gap) {
                    ForEach(libraries) { library in room(library, on: server, width: width, height: height) }
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: gap) {
                        ForEach(libraries) { library in
                            room(library, on: server, width: width, height: height).id(library.id)
                        }
                    }.scrollTargetLayout()
                }.scrollIndicators(.never)
                    .scrollPosition(id: $firstLibrary, anchor: .leading)
                    .scrollTargetBehavior(.viewAligned)
                    .frame(height: height)
            }
        }
    }

    private func shiftRooms(_ offset: Int, _ list: [EmbyItem]) {
        let i = list.firstIndex { $0.id == firstLibrary } ?? 0
        let last = max(0, list.count - layout.roomCount)
        let target = offset > 0 ? (i == last ? 0 : min(last, i + offset)) : (i == 0 ? last : max(0, i + offset))
        if list.indices.contains(target) { withAnimation(.easeOut(duration: 0.22)) { firstLibrary = list[target].id } }
    }

    private func room(_ library: EmbyItem, on server: ServerConnection, width: CGFloat, height: CGFloat) -> some View {
        Button {
            browse.push(.library(serverID: serverID, library: library))
        } label: {
            LibraryCover(name: library.displayName, urls: library.libraryCoverURLs(using: server.client))
                .frame(width: width, height: height)
                .background(Pixon.panel)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.10)))
                .contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .accessibilityLabel(library.displayName)
        .help(library.displayName)
        .onHover { over in
            if over { hoveredLibraryID = library.id }
            else if hoveredLibraryID == library.id { hoveredLibraryID = nil }
        }
    }

    @ViewBuilder private func laneOverview(_ lane: UpdateLane, server: ServerConnection) -> some View {
        let updates = server.inventory.updates.filter { server.lane(for: $0.libraryID) == lane }
        if lane == .movies ? !server.inventory.movies.isEmpty : !updates.isEmpty {
            VStack(alignment: .leading, spacing: layout.height <= 820 ? 10 : 13) {
                HStack {
                    SectionTitle(lane.rawValue, size: layout.height <= 820 ? 18 : 20) { browse.serverLane = lane }
                    Spacer()
                    Button("查看全部") { browse.serverLane = lane }.buttonStyle(PixonButton(.quiet, height: 28, padding: 1, size: 13))
                }.frame(height: 30)
                if lane == .shows {
                    LazyVGrid(columns: layout.columns(layout.updateCount), spacing: 19) {
                        ForEach(updates.prefix(layout.updateCount * 2)) { UpdateTile(update: $0) }
                    }
                } else {
                    LazyVGrid(columns: layout.columns(layout.posterCount)) {
                        if lane == .movies {
                            ForEach(server.inventory.movies.prefix(layout.posterCount)) { source in
                                MediaPoster(source: source, subtitle: source.item.dateAdded.map { addedLabel($0) })
                            }
                        } else {
                            ForEach(updates.prefix(layout.posterCount)) { row in
                                MediaPoster(source: browse.index.parent(of: row.episode), subtitle: row.episode.item.updatedText)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Emby 库封面可能已经排好库名。原图完整显示，只有加载中或缺图时才用文字占位。
private struct LibraryCover: View {
    let name: String
    let urls: [URL]
    @State private var artwork: DecodedImage?

    var body: some View {
        Color.clear.overlay {
            if let artwork {
                Image(decorative: artwork.cgImage, scale: 1).resizable().scaledToFit()
            } else {
                Text(name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                    .multilineTextAlignment(.center).padding(.horizontal, 8)
            }
        }
        .task(id: urls) {
            artwork = nil
            for url in urls {
                guard !Task.isCancelled else { return }
                if let image = try? await ImagePipeline.shared.image(for: url, maxPixelSize: 512) {
                    guard !Task.isCancelled else { return }
                    artwork = image
                    return
                }
            }
        }
    }
}

/// 在某个库里也能直接切到本服的更新页，不必先退到概览。
struct ServerHeader: View {
    let server: ServerConnection
    let ready: Bool
    let solid: Bool
    var insideLibrary = false
    let refresh: () -> Void
    var scrollToTop: () -> Void = {}
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    private var barHeight: CGFloat { layout.height <= 820 ? 58 : 69 }

    var body: some View {
        HStack(spacing: 9) {
            EmbySymbol()
            Text(server.name).font(.system(size: 23, weight: .semibold)).lineLimit(1)
                .frame(maxWidth: max(90, (layout.content - 490) / 2), alignment: .leading)
            Spacer()
            if server.isRefreshing {
                ProgressView().controlSize(.small).frame(width: 32, height: 32)
            } else {
                IconAction("arrow.clockwise", "刷新 " + server.name, style: solid ? .filled : .glass, size: 14) { refresh() }
            }
            Menu {
                Button("刷新媒体库") { refresh() }
                Button("在侧栏隐藏") { browse.toggleVisibility(server) }
                Button("管理服务器") { browse.select(.servers) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 32, height: 32)
                    .background(solid ? Pixon.control : .black.opacity(0.3), in: Circle())
                    .overlay(Circle().strokeBorder(solid ? Pixon.line : .white.opacity(0.22)))
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("服务器选项")
        }
        .overlay {
            if ready {
                HStack(spacing: 0) {
                    tab(nil, solid: solid)
                    ForEach(server.lanes, id: \.self) { tab($0, solid: solid) }
                }
                .padding(4)
                .background(solid ? Pixon.control : Color.black.opacity(0.34), in: Capsule())
                .overlay(Capsule().strokeBorder(solid ? Pixon.line : .white.opacity(0.15)))
            }
        }
        .padding(.horizontal, layout.pad)
        .frame(height: barHeight)
        .foregroundStyle(solid ? Pixon.text : .white)
        .background {
            if solid {
                Pixon.base.overlay(alignment: .bottom) { Rectangle().fill(Pixon.line).frame(height: 1) }
            } else {
                LinearGradient(colors: [.black.opacity(0.46), .clear], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    private func tab(_ lane: UpdateLane?, solid: Bool) -> some View {
        let selected = !insideLibrary && lane == browse.serverLane && !browse.showContinue
        return Button {
            if insideLibrary { browse.back() }
            browse.serverLane = lane
            browse.showContinue = false
            if lane == nil && selected { scrollToTop() }
        } label: {
            Text(lane?.rawValue ?? "概览").lineLimit(1)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .padding(.horizontal, layout.compact ? 11 : 17).frame(height: 27)
                .background(selected ? (solid ? Pixon.hover : .white.opacity(0.22)) : .clear, in: Capsule())
                .contentShape(Capsule())
        }.buttonStyle(ClickablePlainButtonStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension Date {
    var relativeLabel: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.localizedString(for: self, relativeTo: .now)
    }
}

private func addedLabel(_ date: Date) -> String { date.relativeLabel + "入库" }

private struct ServerTimeline: View {
    let server: ServerConnection
    let lane: UpdateLane
    @Binding var selectedLibrary: String?
    @Environment(\.libraryLayout) private var layout
    @Environment(LibraryBrowser.self) private var browse

    private var incomplete: Bool {
        server.libraries.contains {
            server.lane(for: $0.id) == lane && (selectedLibrary == nil || selectedLibrary == $0.id)
                && server.inventory.unavailable.contains($0.id)
        }
    }

    var body: some View {
        let libraries = server.libraries.filter { server.lane(for: $0.id) == lane }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    SectionTitle(lane.rawValue, size: 26)
                    Spacer()
                    Label(lane == .movies ? "按影片入库时间" : "按单集入库时间", systemImage: "arrow.down")
                        .font(.system(size: 13)).foregroundStyle(Pixon.muted)
                }.padding(.bottom, 22)
                if libraries.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            filter("全部", id: nil)
                            ForEach(libraries) { filter($0.displayName, id: $0.id) }
                        }
                    }.scrollIndicators(.never).padding(.bottom, 20)
                }
                if incomplete {
                    HStack(spacing: 10) {
                        Text("部分媒体库未能刷新，以下更新可能不完整。").foregroundStyle(Pixon.muted)
                        if server.isRefreshing { ProgressView().controlSize(.small) }
                        else { Button("重试") { Task { await server.refresh() } }.buttonStyle(PixonButton(height: 32)) }
                    }.padding(.bottom, 14)
                }
                if lane == .movies { movieList } else { episodeList }
            }.padding(.horizontal, layout.pad).padding(.top, 27).padding(.bottom, 52)
        }.scrollIndicators(.never)
    }

    private func filter(_ title: String, id: String?) -> some View {
        Button(title) { selectedLibrary = id }.buttonStyle(PixonButton(selectedLibrary == id ? .selected : .filled, height: 31, radius: 16))
            .accessibilityAddTraits(selectedLibrary == id ? .isSelected : [])
    }

    @ViewBuilder private var movieList: some View {
        let inventory = server.inventory
        let items = selectedLibrary.map { id in inventory.movies.filter { inventory.shelves[$0.item.id] == id } } ?? inventory.movies
        if items.isEmpty { empty }
        LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 25) {
            ForEach(items) { entry in
                let stamp = entry.item.dateAdded.map(addedLabel)
                MediaPoster(source: entry, subtitle: [entry.item.productionYear.map(String.init), stamp].compactMap { $0 }.joined(separator: "  ·  "))
            }
        }
    }

    @ViewBuilder private var episodeList: some View {
        let entries = server.inventory.updates.filter { row in
            server.lane(for: row.libraryID) == lane && (selectedLibrary == nil || selectedLibrary == row.libraryID)
        }
        if entries.isEmpty { empty }
        let groups = Dictionary(grouping: entries) { row in
            guard let date = EmbyItem.timestamp(row.created) else { return Date.distantPast }
            return Calendar.current.startOfDay(for: date)
        }
        ForEach(groups.keys.sorted(by: >), id: \.self) { day in
            Text(dayLabel(day)).font(.system(size: 17, weight: .semibold))
                .padding(.top, 17).padding(.bottom, 4)
            ForEach(groups[day] ?? []) { entry in
                EpisodeUpdateRow(server: server, update: entry, resume: browse.resumed(entry.episode))
                Rectangle().fill(Pixon.line).frame(height: 1)
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if !incomplete {
            if server.isRefreshing { ProgressView().frame(maxWidth: .infinity).padding(56) }
            else { ContentUnavailableView("暂无更新", systemImage: "clock").frame(minHeight: 290) }
        }
    }

    private func dayLabel(_ day: Date) -> String {
        let cal = Calendar.current
        if day == .distantPast { return "更早" }
        if cal.isDateInToday(day) { return "今天" }
        if cal.isDateInYesterday(day) { return "昨天" }
        return day.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
    }
}

private struct EpisodeUpdateRow: View {
    let server: ServerConnection
    let update: EpisodeUpdate
    let resume: LibraryMatch?
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let source = update.episode
        let item = source.item
        let latest = item.indexNumber.map { "播放第 \($0) 集" } ?? "播放最新"
        HStack(spacing: layout.compact ? 13 : 21) {
            Text(EmbyItem.timestamp(update.created)?.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute()) ?? "")
                .monospacedDigit().foregroundStyle(Pixon.muted).frame(width: layout.compact ? 52 : 72, alignment: .leading)
            Button { browse.detail(source) } label: {
                MediaArtwork(url: server.client.imageURL(for: item, type: .primary, maxWidth: 360) ?? source.image(in: model),
                             radius: 8, pixels: 400).frame(width: layout.compact ? 108 : 138)
            }.accessibilityLabel(item.cardTitle + "详情")
            VStack(alignment: .leading, spacing: 7) {
                Button(item.cardTitle) { browse.detail(source) }
                    .font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text([item.updatedText, server.shelfName(update.libraryID)].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 13)).foregroundStyle(Pixon.muted).lineLimit(1)
            }
            Spacer(minLength: 3)
            if let resume {
                Button { resume.play(in: model, openWindow: openWindow) } label: {
                    let number = resume.item.episodeCode ?? resume.item.indexNumber.map { "第 \($0) 集" }
                    Text(["续播", number, resume.item.watchPosition].compactMap { $0 }.joined(separator: "  "))
                        .monospacedDigit()
                }
                .buttonStyle(PixonButton(.selected, height: 35, padding: layout.compact ? 11 : 15, size: 13, radius: 18))
                .fixedSize().help("从上次观看的位置继续")
            } else { Text(item.isPlayed ? "已看完" : "尚未观看").foregroundStyle(Pixon.muted) }
            if resume?.id == source.id {
                Button("查看全部剧集") { browse.detail(source) }.buttonStyle(PixonButton(height: 35, radius: 18))
            } else {
                Button { source.play(in: model, openWindow: openWindow) } label: { Label(latest, systemImage: "play") }
                    .buttonStyle(PixonButton(height: 35, radius: 18))
            }
            if !layout.compact { IconAction("chevron.right", "查看详情", size: 13) { browse.detail(source) } }
        }.buttonStyle(ClickablePlainButtonStyle()).font(.system(size: 13)).padding(.vertical, 14)
    }
}
