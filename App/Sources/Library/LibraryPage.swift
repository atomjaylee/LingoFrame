import DesignSystem
import MediaServerKit
import SwiftUI

private struct SelectedSegment: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 每组只绘制一块选中底色。动效限于底色，切换内容和保存设置都立即生效。
struct PixonSegmentBar<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) { content }
            .backgroundPreferenceValue(SelectedSegment.self) { anchor in
                if let anchor {
                    GeometryReader { geometry in
                        let rect = geometry[anchor]
                        RoundedRectangle(cornerRadius: 6)
                            .fill(scheme == .light ? Color.white : Pixon.hover)
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: rect)
                    }
                    .allowsHitTesting(false)
                }
            }
            .padding(3)
            .background(Pixon.control, in: RoundedRectangle(cornerRadius: 8))
            .geometryGroup()
    }
}

struct PixonSegmentButton: View {
    let title: String
    let active: Bool
    var symbol: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                        .frame(width: 32, height: 32).help(title)
                } else {
                    Text(title).font(.system(size: 13, weight: active ? .medium : .regular))
                        .lineLimit(1).padding(.horizontal, 14).frame(height: 26)
                }
            }
            .foregroundStyle(active ? Pixon.text : Pixon.muted)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .anchorPreference(key: SelectedSegment.self, value: .bounds) { active ? $0 : nil }
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct PixonSegments<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    var name: (Value) -> String

    var body: some View {
        PixonSegmentBar {
            ForEach(values, id: \.self) { value in
                PixonSegmentButton(title: name(value), active: selection == value) { selection = value }
            }
        }
    }
}

struct LibraryPage: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var query = LibraryQuery()
    @State private var rows: [LibraryMatch] = []
    @State private var showFilters = false
    @State private var showSort = false
    @State private var calculating = true
    @State private var genres: [String] = []
    @AppStorage("library.listView") private var listView = false

    private struct Request: Hashable {
        var filters: LibraryQuery
        var version: Int
        var connected: Set<String>
        var resumes: [String]
    }

    var body: some View {
        let online = Set(model.servers.filter { $0.state != .offline }.map(\.id))
        let request = Request(filters: query, version: browse.indexRevision, connected: online,
                              resumes: browse.resume.map(\.id))
        VStack(spacing: 0) {
            PageHeading(title: "全部媒体库") { controls }
            HStack(spacing: 10) {
                PixonSegments(values: LibraryQuery.Kind.allCases, selection: $query.kind, name: { $0.rawValue })
                if let server = model.server(query.serverID) {
                    chip(server.name) { query.serverID = nil }
                }
                if let genre = query.genre { chip(genre) { query.genre = nil } }
                if query.progress != .any { chip(query.progress.rawValue) { query.progress = .any } }
                if query.filterCount > 0 {
                    Button("清空", action: reset).buttonStyle(PixonButton(.quiet, padding: 3, size: 13))
                }
                Spacer(minLength: 2)
                if calculating || model.servers.contains(where: \.isRefreshing) { ProgressView().controlSize(.small) }
                if !calculating { Text("\(rows.count) 部作品").foregroundStyle(Pixon.muted).font(.system(size: 13)).monospacedDigit() }
            }.padding(.horizontal, layout.pad).padding(.bottom, 22)
            if rows.isEmpty { empty }
            else {
                ScrollView {
                    if listView {
                        LibraryTable(entries: rows)
                    } else {
                        LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 26) {
                            ForEach(rows) { entry in MediaPoster(source: entry, progress: true) }
                        }.padding(.horizontal, layout.pad).padding(.bottom, 48)
                    }
                }.id(query).scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Pixon.base)
        .task(id: request) {
            calculating = true
            let index = browse.index, resume = browse.resume
            let filtered = await Task.detached(priority: .userInitiated) {
                request.filters.results(in: index, online: request.connected, resume: resume)
            }.value
            guard !Task.isCancelled else { return }
            rows = filtered
            calculating = false
        }
        .task(id: browse.indexRevision) {
            let items = browse.index.titles
            let available = await Task.detached { Set(items.flatMap { $0.item.genres ?? [] }).sorted() }.value
            if !Task.isCancelled { genres = available }
        }
    }

    private func reset() {
        query.clearFilters()
    }

    @ViewBuilder private var empty: some View {
        if let server = model.server(query.serverID), server.state == .offline {
            ContentUnavailableView {
                Label("\(server.name) 暂时离线", systemImage: "wifi.slash")
            } description: { Text("筛选条件已保留，重新连接后可以继续。") }
            actions: { Button("重新连接") { Task { await server.refresh() } }.buttonStyle(PixonButton()) }
        } else if calculating || model.servers.contains(where: \.isRefreshing) {
            ProgressView("正在整理片库").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.servers.isEmpty || model.servers.allSatisfy({ $0.state == .offline }) {
            ContentUnavailableView {
                Label("没有在线的服务器", systemImage: "server.rack")
            } actions: { Button("管理服务器") { browse.select(.servers) }.buttonStyle(PixonButton()) }
        } else {
            ContentUnavailableView {
                Label(query.filterCount > 0 ? "没有符合条件的作品" : "暂无作品", systemImage: "slider.horizontal.3")
            } actions: {
                if query.filterCount > 0 {
                    Button("清空筛选", action: reset).buttonStyle(PixonButton())
                } else if query.kind != .all {
                    Button("显示全部作品") { query.kind = .all }.buttonStyle(PixonButton())
                }
            }
        }
    }

    private func chip(_ name: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: 6) {
                Text(name).lineLimit(1).font(.system(size: 13))
                Image(systemName: "xmark").font(.system(size: 10))
            }.foregroundStyle(Pixon.accent).padding(.horizontal, 11).frame(height: 32).background(Pixon.tint, in: Capsule())
        }.buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel("移除筛选 " + name)
    }

    @ViewBuilder private var controls: some View {
        Button { showSort.toggle() } label: { Label(query.sort.rawValue, systemImage: "arrow.down") }
            .buttonStyle(PixonButton(.plain, padding: 8))
            .popover(isPresented: $showSort, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("排序方式").font(.headline).padding(9)
                    ForEach(LibraryQuery.Sort.allCases, id: \.self) { value in
                        Button {
                            query.sort = value
                            showSort = false
                        } label: {
                            HStack {
                                Text(value.rawValue)
                                Spacer()
                                if query.sort == value { Image(systemName: "checkmark").foregroundStyle(Pixon.accent) }
                            }.padding(11).contentShape(Rectangle())
                                .background(query.sort == value ? Pixon.tint : .clear, in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(ClickablePlainButtonStyle())
                    }
                }.frame(width: 200).padding(12)
            }
        Button { showFilters.toggle() } label: {
            Label(query.filterCount == 0 ? "筛选" : "筛选 · \(query.filterCount)", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(PixonButton(.plain, padding: 8))
        .popover(isPresented: $showFilters, arrowEdge: .bottom) { filterPane }
        PixonSegmentBar {
            PixonSegmentButton(title: "海报视图", active: !listView, symbol: "square.grid.2x2") { listView = false }
            PixonSegmentButton(title: "列表视图", active: listView, symbol: "list.bullet") { listView = true }
        }
    }

    private var filterPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("筛选媒体库").font(.system(size: 21, weight: .semibold))
                Spacer()
                IconAction("xmark", "关闭") { showFilters = false }
            }
            Text("媒体来源").foregroundStyle(Pixon.muted)
            FlowLayout(spacing: 7, lineSpacing: 7, alignment: .leading) {
                option("所有来源", selected: query.serverID == nil) { query.serverID = nil }
                ForEach(browse.sorted(model.servers)) { server in
                    option(server.name, selected: query.serverID == server.id) { query.serverID = server.id }
                }
            }
            Text("影片类型").foregroundStyle(Pixon.muted)
            ScrollView {
                FlowLayout(spacing: 7, lineSpacing: 7, alignment: .leading) {
                    option("全部类型", selected: query.genre == nil) { query.genre = nil }
                    ForEach(genres, id: \.self) { genre in
                        option(genre, selected: query.genre == genre) { query.genre = genre }
                    }
                }
            }.frame(height: genres.count > 10 ? 128 : genres.count > 4 ? 74 : 36)
            Text("观看状态").foregroundStyle(Pixon.muted)
            FlowLayout(spacing: 7, lineSpacing: 7, alignment: .leading) {
                ForEach(LibraryQuery.Progress.allCases, id: \.self) { value in
                    option(value.rawValue, selected: query.progress == value) { query.progress = value }
                }
            }
            Divider()
            HStack {
                Button("清空筛选", action: reset).buttonStyle(PixonButton(.quiet, padding: 0))
                Spacer()
                Button(calculating ? "正在筛选…" : "查看 \(rows.count) 部作品") { showFilters = false }
                    .buttonStyle(PixonButton(.selected)).disabled(calculating)
            }
        }.frame(width: 372).padding(22)
    }

    private func option(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                .foregroundStyle(selected ? Pixon.accent : Pixon.text)
                .padding(.horizontal, 13).frame(height: 32)
                .background(selected ? Pixon.tint : Pixon.control, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(ClickablePlainButtonStyle()).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct LibraryTable: View {
    let entries: [LibraryMatch]
    @Environment(\.libraryLayout) private var layout
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse

    var body: some View {
        LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
            Section {
                ForEach(entries) { entry in
                    let item = entry.item
                    let current = browse.resumed(entry)?.item ?? item
                    Button { browse.detail(entry) } label: {
                        HStack(spacing: 20) {
                            MediaArtwork(url: entry.image(in: model, poster: true, width: 128), ratio: 2 / 3, radius: 5, pixels: 160)
                                .frame(width: 42)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.displayName).lineLimit(1).font(.system(size: 15, weight: .semibold))
                                Text(item.originalTitle ?? item.genres?.first ?? item.kindLabel)
                                    .foregroundStyle(Pixon.muted).lineLimit(1)
                            }
                            Spacer()
                            Text(item.productionYear.map(String.init) ?? "—").frame(width: 82, alignment: .leading)
                            Text(model.server(entry.serverID)?.name ?? "Emby").frame(width: 115, alignment: .leading)
                            Text([current.sequenceText, current.watchPosition ?? (current.isPlayed ? "已看完" : "未开始")]
                                .compactMap { $0 }.joined(separator: "  "))
                                .lineLimit(1).frame(width: 195, alignment: .trailing).monospacedDigit()
                        }.contentShape(Rectangle()).padding(.vertical, 10).padding(.horizontal, 13)
                    }.buttonStyle(ClickablePlainButtonStyle()).contextMenu { MediaMenu(source: entry) }
                    Rectangle().fill(Pixon.line).frame(height: 1)
                }
            } header: {
                HStack(spacing: 20) {
                    Text("作品")
                    Spacer()
                    Text("年份").frame(width: 82, alignment: .leading)
                    Text("片源").frame(width: 115, alignment: .leading)
                    Text("观看进度").frame(width: 195, alignment: .trailing)
                }.font(.system(size: 12)).foregroundStyle(Pixon.muted)
                    .padding(13).background(Pixon.base)
                    .overlay(alignment: .bottom) { Rectangle().fill(Pixon.line).frame(height: 1) }
            }
        }.padding(.horizontal, layout.pad).padding(.bottom, 44)
    }
}

struct PersonalPage: View {
    let history: Bool
    @Environment(\.libraryLayout) private var layout
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @State private var loading = true
    @State private var retry = 0

    var body: some View {
        let recent = browse.resume.filter { $0.item.resumePositionSeconds != nil }
        let ordered = (recent + browse.history).sorted { ($0.item.userData?.lastPlayedDate ?? "") > ($1.item.userData?.lastPlayedDate ?? "") }
        let entries = history ? browse.index.unique(ordered) : browse.later(in: model)
        VStack(spacing: 0) {
            PageHeading(title: history ? "观看记录" : "稍后看") {
                if history && loading {
                    ProgressView().controlSize(.small)
                } else if !history && entries.count < browse.saved.count {
                    Text("可查看 \(entries.count) 部 · \(browse.saved.count - entries.count) 部来源不可用").foregroundStyle(Pixon.muted)
                } else {
                    Text("\(entries.count) 部").foregroundStyle(Pixon.muted)
                        .help(history ? "每部作品只显示最近一次观看" : "已加入稍后看的作品")
                }
            }
            if history && !loading && browse.historyUnavailable > 0 {
                HStack {
                    Text("\(browse.historyUnavailable) 个来源的观看记录暂时不可用").foregroundStyle(Pixon.muted)
                    Spacer()
                    if model.servers.contains(where: { $0.state == .offline }) {
                        Button("管理服务器") { browse.select(.servers) }.buttonStyle(PixonButton())
                    } else {
                        Button("重试") { retry += 1 }.buttonStyle(PixonButton())
                    }
                }.padding(.horizontal, layout.pad).padding(.bottom, 14)
            }
            if entries.isEmpty, history && loading {
                ProgressView("正在读取观看记录").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty, history && browse.historyUnavailable > 0 {
                ContentUnavailableView("未能读取观看记录", systemImage: "wifi.slash")
            } else if entries.isEmpty, !history && !browse.saved.isEmpty {
                ContentUnavailableView {
                    Label("收藏的来源暂时不可用", systemImage: "bookmark")
                } description: { Text("片单已保留，重新连接原服务器后即可查看。") }
                actions: { Button("管理服务器") { browse.select(.servers) }.buttonStyle(PixonButton()) }
            } else if entries.isEmpty {
                ContentUnavailableView {
                    Label(history ? "暂无观看记录" : "还没有稍后看的影片", systemImage: history ? "clock" : "bookmark")
                } description: {
                    Text(history ? "播放记录会按观看时间出现在这里。" : "在影片详情页点书签，把想看的电影和剧集留在这里。")
                } actions: {
                    Button("去媒体库") { browse.select(.library) }.buttonStyle(PixonButton())
                }
            } else {
                ScrollView {
                    if history { timeline(entries) }
                    else {
                        LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 25) {
                            ForEach(entries) { match in MediaPoster(source: match, pinned: true) }
                        }.padding(.horizontal, layout.pad).padding(.bottom, 44)
                    }
                }.scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Pixon.base)
        .task(id: model.browseRevision + [String(retry)]) {
            guard history else { return }
            loading = true
            await browse.loadHistory(in: model)
            if !Task.isCancelled { loading = false }
        }
    }

    private func timeline(_ entries: [LibraryMatch]) -> some View {
        let groups = Dictionary(grouping: entries) { entry in
            guard let date = EmbyItem.timestamp(entry.item.userData?.lastPlayedDate) else { return Date.distantPast }
            return Calendar.current.startOfDay(for: date)
        }
        return LazyVStack(alignment: .leading, spacing: 22) {
            ForEach(groups.keys.sorted(by: >), id: \.self) { date in
                SectionTitle(dayLabel(date))
                LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 24) {
                    ForEach(groups[date] ?? []) { entry in ResumeTile(source: entry, showSource: true) }
                }
            }
        }.padding(.horizontal, layout.pad).padding(.bottom, 44)
    }

    private func dayLabel(_ date: Date) -> String {
        if date == .distantPast { return "更早" }
        if Calendar.current.isDateInToday(date) { return "今天" }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return date.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
    }
}
