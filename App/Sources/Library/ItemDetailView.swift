import DesignSystem
import MediaServerKit
import SwiftUI
import TMDBKit

struct ItemDetailView: View {
    let target: DetailTarget
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @State private var selection: LibraryMatch?

    var body: some View {
        let original = target.serverID.flatMap { id in target.item.map { LibraryMatch(serverID: id, item: $0) } }
            ?? target.tmdb.flatMap { model.match($0) }
        let match = selection ?? original
        let versions = target.scoped ? [] : match.map { browse.versions(for: $0) } ?? []
        EditionDetail(target: target, match: match, editions: versions) { selection = $0 }
            // 两台服务器的条目或分季编号可能相同，不能共用详情、字幕和选集状态。
            .id(match?.id ?? target.tmdb.map { String($0.id) })
    }
}

private struct EditionDetail: View {
    let target: DetailTarget
    let match: LibraryMatch?
    let editions: [LibraryMatch]
    let select: (LibraryMatch) -> Void
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.openWindow) private var openWindow
    @Environment(\.libraryLayout) private var layout
    @Environment(\.colorScheme) private var scheme
    @State private var artworkColor: ArtworkColor?
    @State private var info: TMDBTitle?
    @State private var metadataFinished = false
    @State private var full: EmbyItem?
    @State private var seasons: [EmbyItem] = []
    @State private var seasonID: String?
    @State private var pickedSeason = false
    @State private var historyEpisode: EmbyItem?
    @State private var episodes: [EmbyItem] = []
    @State private var loadingEpisodes = true
    @State private var selectedBlock: Int?
    @State private var firstEpisode: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focusEpisode: EmbyItem?
    @State private var episodesFailed = false
    @State private var errorMessage: String?
    @State private var scrolled = false
    @State private var showVersions = false

    private var ref: TMDBRef? { target.tmdb ?? match?.item.tmdbRef }
    private var serverID: String? { match?.serverID }
    private var server: ServerConnection? { model.server(serverID) }
    private var client: EmbyClient? { server?.client }
    private var emby: EmbyItem? { full ?? match?.item }
    private var tmdb: TMDBClient? { model.tmdb }
    private var isSeries: Bool { ref?.type == .tv || emby?.kind == .series }
    private var current: LibraryMatch? { match.flatMap { browse.resumed($0) } }
    private var playingEpisode: EmbyItem? {
        guard let match, let session = model.activeSession, let item = session.item,
              item.seriesId == match.item.id, session.isWatching(serverID: match.serverID, itemID: item.id)
        else { return nil }
        return item
    }
    private var watchedEpisode: EmbyItem? {
        if let playingEpisode { return playingEpisode }
        let entry = target.serverID == serverID && target.episode?.seriesId == match?.item.id ? target.episode : nil
        return DetailEpisodeFocus.lastWatched(in: [current?.item, historyEpisode, entry].compactMap { $0 })
    }
    private var watchedSeasonID: String? {
        DetailEpisodeFocus.seasonID(for: watchedEpisode, in: seasons)
            ?? DetailEpisodeFocus.seasonID(for: current?.item, in: seasons)
    }
    private var nextEpisode: EmbyItem? {
        if let playingEpisode { return playingEpisode }
        if let watched = watchedEpisode, watched.resumePositionSeconds != nil {
            guard let episode = episodes.first(where: { $0.id == watched.id }) else { return watched }
            return DetailEpisodeFocus.mergingProgress(watched, into: episode)
        }
        if let item = current?.item, item.kind == .episode {
            return episodes.first { $0.id == item.id } ?? item
        }
        if let unfinished = episodes.last(where: { $0.resumePositionSeconds != nil }) { return unfinished }
        return episodes.first { !$0.isPlayed } ?? episodes.first
    }
    private var preheatItem: EmbyItem? {
        if let match, emby?.isPlayable == true {
            return match.playbackItem(detail: full, resume: current)
        }
        return isSeries ? nextEpisode : nil
    }
    private var latest: EmbyItem? {
        guard let match, isSeries else { return nil }
        let fromServer = server?.inventory.updates.first { $0.id == match.id }?.episode.item
        let fromTarget = target.serverID == serverID ? target.episode : nil
        let thisSeason = seasons.last?.id == seasonID ? episodes.last : nil
        return [fromServer, fromTarget, thisSeason].compactMap { $0 }.max {
            ($0.parentIndexNumber ?? 0, $0.indexNumber ?? 0) < ($1.parentIndexNumber ?? 0, $1.indexNumber ?? 0)
        }
    }
    private var mediaSources: [MediaSourceInfo] {
        guard isSeries else { return emby?.mediaSources ?? [] }
        guard let episode = nextEpisode else { return [] }
        // 切集后不能在新集数下沿用上一集的参数。
        return (focusEpisode?.id == episode.id ? focusEpisode : episode)?.mediaSources ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                lower
            }
        }
        .scrollIndicators(.never)
        .background(Pixon.base)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 8 } action: {
            _, value in scrolled = value
        }
        .overlay(alignment: .topLeading) {
            trail
                .padding(.bottom, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(scrolled ? Pixon.base : .clear)
        }
        .overlay(alignment: .bottom) {
            if let errorMessage { ErrorBanner(message: errorMessage) { self.errorMessage = nil } }
        }
        .environment(\.embyClient, client)
        .environment(\.embyServerID, serverID)
        .task(id: ref) { await loadTMDB() }
        .task(id: model.watchProgressRevision) { await loadEmby() }
        .task(id: model.watchProgressRevision) { if isSeries { await loadSeasons() } }
        .task(id: model.watchProgressRevision) {
            guard isSeries, let client, let match else { return }
            let watched = try? await client.lastWatchedEpisode(of: match.item.id)
            guard !Task.isCancelled else { return }
            historyEpisode = watched
        }
        .onChange(of: watchedSeasonID) { _, id in
            if !pickedSeason, let id { selectSeason(id) }
        }
        .onChange(of: playingEpisode?.id) { _, id in
            guard id != nil else { return }
            pickedSeason = false
            selectedBlock = nil
            if let watchedSeasonID { selectSeason(watchedSeasonID) }
        }
        .task(id: "\(seasonID ?? "")-\(model.watchProgressRevision)") { await loadEpisodes() }
        .task(id: nextEpisode?.id) { await loadFocusEpisode() }
        .task(id: preheatItem?.id) {
            guard let serverID, let item = preheatItem else { return }
            await model.preparePlayback(serverID: serverID, itemID: item.id)
        }
    }

    private var backTitle: String {
        switch browse.path.dropLast().last {
        case .search: return "搜索结果"
        case .library(_, let library): return library.displayName
        case .detail(let original): return original.item?.cardTitle ?? "返回"
        default:
            switch browse.section {
            case .home: return "首页"
            case .library: return "全部媒体库"
            case .history: return "观看记录"
            case .later: return "稍后看"
            case .study: return "学习空间"
            case .server: return browse.serverLane?.rawValue ?? (browse.showContinue ? "继续观看" : "概览")
            default: return "返回"
            }
        }
    }

    private var trail: some View {
        HStack(spacing: 13) {
            Button { browse.back() } label: { Label(backTitle, systemImage: "chevron.left") }
                .buttonStyle(PixonButton(scrolled ? .filled : .glass, height: 32, padding: 11, size: 13))
                .accessibilityLabel("返回" + backTitle)
            if target.scoped, let server, let match {
                HStack(spacing: 6) {
                    EmbySymbol(size: 16)
                    Text(server.name)
                    if let name = server.shelfName(server.inventory.shelves[match.item.id]) {
                        Text("/").foregroundStyle(Pixon.muted)
                        Text(name)
                    }
                }.font(.system(size: 13, weight: .medium)).foregroundStyle(Pixon.text)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(scrolled ? Pixon.control : Pixon.neutralButton.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
            }
        }.padding(.leading, layout.pad).padding(.top, 19)
    }

    private var hero: some View {
        let title = emby?.displayName ?? info?.title ?? ref.flatMap { model.recommendations.entry(for: $0) }?.title ?? ""
        let alternate = tmdb?.imageURL(info?.backdropPath, size: .original)
        let images = emby?.bannerURLs(using: client, alternate: alternate,
                                     waiting: tmdb != nil && ref != nil && !metadataFinished)
            ?? [alternate].compactMap { $0 }
        let year = (emby?.productionYear ?? info?.year).map(String.init)
        let length = isSeries ? (!seasons.isEmpty ? "\(seasons.count) 季" : latest?.updatedText) : emby?.runtimeText
        let genres = (emby?.genres ?? info?.genres ?? []).prefix(2).joined(separator: " · ")
        let metadata = [year, length, genres].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "   ·   ")
        return HeroInfoPanel(style: .detail, name: title, original: info?.originalTitle ?? emby?.originalTitle,
                             summary: metadata, description: info?.overview ?? emby?.overview,
                             artworkID: match?.id ?? title, imageURLs: images,
                             server: target.scoped || editions.count > 1 ? nil : server,
                             quality: MediaSummary(source: mediaSources.first),
                             artworkColor: isSeries ? $artworkColor : nil) {
            heroActions
        } pager: { EmptyView() }
    }

    @ViewBuilder private var heroActions: some View {
        let height: CGFloat = layout.compact ? 35 : 38
        if let match {
            if server?.state == .offline {
                Button("重新连接") { if let server { Task { await server.refresh() } } }
                    .buttonStyle(PixonButton(.primary, height: height))
            } else if let item = preheatItem {
                let source = LibraryMatch(serverID: match.serverID, item: item)
                let continuing = item.resumePositionSeconds != nil ||
                    (item.kind == .episode && current?.item.id == item.id && !item.isPlayed) ||
                    model.activeSession?.isWatching(serverID: match.serverID, itemID: item.id) == true
                Button { source.play(in: model, openWindow: openWindow) } label: {
                    Label(continuing ? "继续播放" : "播放", systemImage: "play.fill")
                }
                .buttonStyle(PixonButton(.primary, height: height, padding: 16))
                if item.resumePositionSeconds != nil || item.isPlayed {
                    IconAction("arrow.counterclockwise", "从头播放", diameter: height, style: .glass) {
                        source.play(in: model, openWindow: openWindow, resume: false)
                    }
                }
            } else if episodesFailed || errorMessage != nil {
                Button("重新读取分集") { Task { await loadSeasons(); await loadEpisodes() } }
                    .buttonStyle(PixonButton(.glass, height: height))
            } else if isSeries {
                ProgressView().controlSize(.small)
            }
            if editions.count > 1 {
                let sourceName = server?.name ?? "选择片源"
                Button { showVersions = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.3.layers.3d")
                        Text(sourceName).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption)
                    }.lineLimit(1)
                }
                .buttonStyle(PixonButton(.glass, height: height, padding: layout.compact ? 12 : 15))
                .accessibilityLabel("选择片源").accessibilityValue(sourceName)
                .help("选择片源 · " + sourceName)
                .popover(isPresented: $showVersions, arrowEdge: .bottom) {
                    EditionPicker(choices: editions, current: match) { new in
                        showVersions = false
                        if new.id != match.id { select(new) }
                    }
                }
            }
            SaveButton(match: match, size: height)
            if let item = preheatItem {
                moreActions(item, on: match.serverID, height: height)
            }
        } else {
            Button("连接 Emby") { browse.showAdd = true }.buttonStyle(PixonButton(.primary, height: height))
            Button("继续选片") { browse.back() }.buttonStyle(PixonButton(.glass, height: height))
        }
    }

    private var lower: some View {
        let waiting = match != nil && isSeries && loadingEpisodes
        return VStack(alignment: .leading, spacing: 24) {
            if match != nil {
                if isSeries { episodeList }
                if !waiting, let item = preheatItem {
                    MediaVersionInfo(sources: mediaSources, sequence: item.sequenceText,
                                     loading: isSeries ? focusEpisode?.id != item.id : full == nil && errorMessage == nil)
                        .id(item.id)
                }
            } else {
                Text("暂未入库").font(.title2.bold())
                Text("已连接的媒体库中还没有这部作品。").foregroundStyle(Pixon.muted)
                if isSeries, let seasons = info?.seasons, !seasons.isEmpty { tmdbSeasons(seasons) }
            }
            if !waiting, let cast = info?.cast, !cast.isEmpty { castRow(cast) }
            if !waiting, let match { related(match) }
        }.padding(.horizontal, layout.pad).padding(.top, 11).padding(.bottom, 52)
    }

    private func moreActions(_ item: EmbyItem, on id: String, height: CGFloat) -> some View {
        let study = item.studySource(serverID: id)
        let added = model.study.courses.contains { $0.id == study.id }
        return Menu {
            Button(added ? "移出在学" : "加入在学") { model.study.toggleCourse(study) }
            Button(item.isPlayed ? "标记为未看" : "标记为已看") { Task { await setPlayed(!item.isPlayed, item) } }
            Button("刷新") { Task { await loadEmby(); if isSeries { await loadSeasons(); await loadEpisodes() } } }
        } label: {
            Image(systemName: "ellipsis").frame(width: height, height: height)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(PixonButton(.glass, height: height, padding: 0, size: 15))
        .accessibilityLabel("更多操作").help("更多操作")
    }

    @ViewBuilder private func related(_ chosen: LibraryMatch) -> some View {
        let genre = chosen.item.genres?.first
        let list: [LibraryMatch] = target.scoped ? (server?.catalog ?? []).lazy.filter { $0.kind == chosen.item.kind }.prefix(120)
            .map { LibraryMatch(serverID: chosen.serverID, item: $0) } :
            Array(browse.index.titles.lazy.filter { $0.item.kind == chosen.item.kind }.prefix(120))
        let matches = list.filter { $0.key != chosen.key }
        let best = matches.filter { genre != nil && $0.item.genres?.first == genre }
        let others = Array(browse.index.unique(best + matches).prefix(layout.posterCount))
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(target.scoped ? (server?.name ?? "本服") + " 的其他作品" : "更多影片")
                LazyVGrid(columns: layout.columns(layout.posterCount)) {
                    ForEach(others) { MediaPoster(source: $0) }
                }
            }
        }
    }

    @ViewBuilder private var episodeList: some View {
        let pageSize = layout.compact ? 4 : 5
        let focus = DetailEpisodeFocus(episodes: episodes, preferredID: watchedEpisode?.id,
                                       fallbackID: nextEpisode?.id, pageSize: pageSize)
        let block = selectedBlock ?? focus.block
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SectionTitle("选集")
                tabs(selected: seasonID) {
                    ForEach(seasons) { season in
                        Button(season.displayName) {
                            pickedSeason = true
                            selectSeason(season.id)
                        }.buttonStyle(PixonButton(season.id == seasonID ? .selected : .filled, height: 30, size: 13))
                            .accessibilityAddTraits(season.id == seasonID ? .isSelected : [])
                            .id(season.id)
                    }
                }
                if let latest, let serverID, latest.id != nextEpisode?.id, server?.state != .offline {
                    Button("播放最新") {
                        LibraryMatch(serverID: serverID, item: latest).play(in: model, openWindow: openWindow)
                    }.buttonStyle(PixonButton(height: 30, padding: 12, size: 13)).fixedSize()
                } else if let n = episodes.last?.indexNumber {
                    Text("本季更新至第 \(n) 集").font(.system(size: 13)).foregroundStyle(Pixon.muted)
                }
                if episodes.count > pageSize, episodes.count <= 30 {
                    let first = episodes.firstIndex { $0.id == firstEpisode } ?? 0
                    let last = episodes.count - pageSize
                    HStack(spacing: 4) {
                        IconAction("chevron.left", "上一组剧集", size: 13) { scrollEpisodes(to: max(0, first - pageSize)) }
                            .disabled(first == 0)
                        IconAction("chevron.right", "下一组剧集", size: 13) { scrollEpisodes(to: min(last, first + pageSize)) }
                            .disabled(first >= last)
                    }
                }
            }.frame(minHeight: 32)
            if loadingEpisodes {
                // 分集未返回前先留出选集区，不让下方的可点击内容先出现再整排跳位。
                HStack(spacing: layout.gap) {
                    ForEach(0..<pageSize, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 10).fill(Pixon.control).aspectRatio(16 / 9, contentMode: .fit)
                    }
                }
                .overlay { ProgressView("正在读取分集…").controlSize(.small) }
            } else if episodes.count > 30 {
                tabs(selected: block) {
                    ForEach(0..<((episodes.count + 29) / 30), id: \.self) { i in
                        let lower = episodes[i * 30].indexNumber ?? (i * 30 + 1)
                        let upper = episodes[min((i + 1) * 30, episodes.count) - 1].indexNumber ?? min((i + 1) * 30, episodes.count)
                        Button("\(lower)–\(upper)") { selectedBlock = i }
                            .buttonStyle(PixonButton(i == block ? .selected : .filled, height: 29, padding: 13, size: 13))
                            .accessibilityAddTraits(i == block ? .isSelected : [])
                            .id(i)
                    }
                }
                LazyVGrid(columns: layout.columns(layout.compact ? 8 : 10), spacing: 11) {
                    ForEach(episodes.dropFirst(block * 30).prefix(30)) { ep in
                        episodeButton(ep, active: ep.id == focus.id, compact: true)
                    }
                }
            } else if episodesFailed {
                Button("分集读取失败，点按重试") {
                    Task {
                        loadingEpisodes = true
                        if seasonID == nil { await loadSeasons() }
                        else { await loadEpisodes() }
                    }
                }.buttonStyle(PixonButton())
            } else if !episodes.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: layout.gap) {
                        ForEach(episodes) { ep in episodeButton(ep, active: ep.id == focus.id, compact: false).id(ep.id) }
                    }.scrollTargetLayout().padding(2)
                }
                .scrollIndicators(.never).fixedSize(horizontal: false, vertical: true)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $firstEpisode, anchor: .leading)
                .onChange(of: focus.firstID, initial: true) { _, id in firstEpisode = id }
            } else {
                Text("暂无可播放的分集").foregroundStyle(Pixon.muted)
            }
        }
    }

    private func tabs<ID: Hashable, Content: View>(selected: ID?, @ViewBuilder content: () -> Content) -> some View {
        let buttons = content()
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 7) { buttons }
            }
            .scrollIndicators(.never)
            .onChange(of: selected, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func selectSeason(_ id: String) {
        guard seasonID != id else { return }
        loadingEpisodes = true
        episodes = []
        seasonID = id
        selectedBlock = nil
        firstEpisode = nil
    }

    private func scrollEpisodes(to index: Int) {
        guard episodes.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { firstEpisode = episodes[index].id }
    }

    private func episodeButton(_ episode: EmbyItem, active: Bool, compact: Bool) -> some View {
        let ep = active ? DetailEpisodeFocus.mergingProgress(watchedEpisode, into: episode) : episode
        let selectionFill = active ? (artworkColor?.selectionTint(dark: scheme == .dark) ?? Pixon.selectionFill) : nil
        return Button {
            guard let serverID else { return }
            LibraryMatch(serverID: serverID, item: ep).play(in: model, openWindow: openWindow)
        } label: {
            if compact {
                HStack(spacing: 4) {
                    if active {
                        Image(systemName: ep.isPlayed ? "checkmark" : "play.fill")
                            .font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
                    }
                    Text(ep.indexNumber.map(String.init) ?? ep.displayName).lineLimit(1)
                    if ep.id == latest?.id { Text("新").font(.caption2).foregroundStyle(active ? Pixon.onSelection : Pixon.accent) }
                }
                .font(.system(size: 14, weight: active ? .bold : .regular))
                .minimumScaleFactor(0.8).padding(.horizontal, 4)
                .frame(maxWidth: .infinity).frame(height: 43)
                .foregroundStyle(active ? Pixon.onSelection : ep.isPlayed ? Pixon.muted : Pixon.text)
                .background(selectionFill ?? Pixon.control, in: RoundedRectangle(cornerRadius: 8))
            } else {
                EpisodeTile(episode: ep, selectionFill: selectionFill, isPlaying: active && playingEpisode?.id == ep.id,
                            latest: ep.id == latest?.id)
                    .frame(width: max(1, layout.itemWidth(layout.compact ? 4 : 5) - 1))
            }
        }.buttonStyle(ClickablePlainButtonStyle())
            .accessibilityAddTraits(active ? .isSelected : [])
            .contextMenu {
                Button("从头播放") {
                    if let serverID { LibraryMatch(serverID: serverID, item: ep).play(in: model, openWindow: openWindow, resume: false) }
                }
                Button(ep.isPlayed ? "标记为未看" : "标记为已看") { Task { await setPlayed(!ep.isPlayed, ep) } }
            }
    }

    private func sectionTitle(_ text: String) -> some View { SectionTitle(text) }

    /// 资源库里没有这部剧时，只列出 TMDB 上的分季信息。
    private func tmdbSeasons(_ seasons: [TMDBSeason]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("分季")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(seasons, id: \.number) { s in
                        MediaCard(title: s.name,
                                  subtitle: [s.year.map(String.init), s.episodeCount.map { "\($0) 集" }].compactMap { $0 }.joined(separator: " · "),
                                  imageURL: tmdb?.imageURL(s.posterPath ?? info?.posterPath, size: .posterLarge))
                            .frame(width: 150)
                    }
                }
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
            .mediaCardStyle(PosterTileStyle(maxPixelSize: 900))
        }
    }

    private func castRow(_ cast: [TMDBCast]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("演员")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(cast) { person in
                        VStack(spacing: 6) {
                            RemoteImage(url: tmdb?.imageURL(person.profilePath, size: .profile), maxPixelSize: 240)
                                .frame(width: 80, height: 80)
                                .clipShape(Circle())
                                .overlay {
                                    if person.profilePath == nil {
                                        Image(systemName: "person.fill").font(.system(size: 28)).foregroundStyle(.white.opacity(0.45))
                                    }
                                }
                            Text(person.name).font(.system(size: 13, weight: .semibold))
                            if let character = person.character, !character.isEmpty {
                                Text(character).font(.system(size: 11, weight: .medium)).foregroundStyle(Pixon.muted)
                                    .padding(.top, -4)
                            }
                        }
                        .lineLimit(1)
                        .frame(width: 96)
                    }
                }
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 加载

    private func loadTMDB() async {
        guard let ref, let tmdb else { return }
        defer { if !Task.isCancelled { metadataFinished = true } }
        do {
            let loaded = try await tmdb.details(ref)
            guard !Task.isCancelled, self.ref == ref else { return }
            info = loaded
        } catch {
            guard !Task.isCancelled else { return }
            // TMDB 连不上时仍然显示资源库里的信息，只在资源库也没有时提示。
            if match == nil { errorMessage = error.localizedDescription }
        }
    }

    private func loadEmby() async {
        guard let client, let item = match?.item else { return }
        do {
            let loaded = try await client.item(item.id)
            guard !Task.isCancelled, match?.item.id == item.id else { return }
            full = loaded
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadSeasons() async {
        guard let client, let item = match?.item else { loadingEpisodes = false; return }
        do {
            let loaded = try await client.seasons(of: item.id)
            guard !Task.isCancelled, match?.item.id == item.id else { return }
            seasons = loaded
            if loaded.isEmpty {
                seasonID = nil
                episodes = []
                episodesFailed = false
                loadingEpisodes = false
                return
            }
            if !loaded.contains(where: { $0.id == seasonID }) {
                pickedSeason = false
                if let id = watchedSeasonID ?? loaded.first(where: { ($0.userData?.unplayedItemCount ?? 0) > 0 })?.id ?? loaded.first?.id {
                    selectSeason(id)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if seasonID == nil {
                loadingEpisodes = false
                episodesFailed = true
            }
            errorMessage = error.localizedDescription
        }
    }

    private func loadEpisodes() async {
        guard let client, let item = match?.item, isSeries, let seasonID else { return }
        defer { if !Task.isCancelled, self.seasonID == seasonID { loadingEpisodes = false } }
        do {
            let loaded = try await client.episodes(of: item.id, season: seasonID)
            guard !Task.isCancelled, self.seasonID == seasonID else { return }
            episodes = loaded
            if let selectedBlock { self.selectedBlock = min(selectedBlock, max(0, loaded.count - 1) / 30) }
            episodesFailed = false
        } catch {
            guard !Task.isCancelled, self.seasonID == seasonID else { return }
            episodesFailed = episodes.isEmpty
            errorMessage = error.localizedDescription
        }
    }

    /// 剧集的播放资源要从单集上取：分集列表里没有 MediaSources，单独再请求一次。
    private func loadFocusEpisode() async {
        guard let client, isSeries, let next = nextEpisode else { focusEpisode = nil; return }
        let loaded = (try? await client.item(next.id)) ?? next
        guard !Task.isCancelled, nextEpisode?.id == next.id else { return }
        focusEpisode = loaded
    }

    private func setPlayed(_ played: Bool, _ target: EmbyItem) async {
        guard let client, let item = match?.item else { return }
        do {
            try await client.setPlayed(played, itemID: target.id)
            // 片目列表有缓存，要告诉它们已看状态变了。
            NotificationCenter.default.post(name: PlaybackSession.watchProgressDidChange, object: nil)
            if target.id == item.id { full = try? await client.item(item.id) } else { await loadEpisodes() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}


struct EditionPicker: View {
    let choices: [LibraryMatch]
    let current: LibraryMatch
    var title = "选择片源"
    let select: (LibraryMatch) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @State private var summaries: [String: MediaSummary] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                SectionTitle(title, size: 19)
                Spacer()
                IconAction("xmark", "关闭", diameter: 26, size: 13) { dismiss() }
            }
            HStack(spacing: 13) {
                MediaArtwork(url: current.image(in: model, width: 320), radius: 7, pixels: 320).frame(width: 83)
                VStack(alignment: .leading, spacing: 5) {
                    Text(current.item.displayName).lineLimit(1).font(.system(size: 16, weight: .semibold))
                    Text("各服务器独立记录进度").foregroundStyle(Pixon.muted)
                }
            }.padding(.bottom, 5)
            Divider()
            ForEach(choices) { version in
                let server = model.server(version.serverID)
                let item = browse.resumed(version)?.item ?? version.item
                let selected = current.id == version.id
                let offline = server?.state == .offline
                let info = summaries[version.id] ?? version.item.mediaSources?.first.map { MediaSummary(source: $0) }
                let range = info?.dynamicRange == .sdr ? nil : info?.dynamicRange.title
                let format = [info?.resolution, range, info?.audio].compactMap { $0 }.joined(separator: " · ")
                let label = [item.sequenceText, item.watchPosition.map { "已看至 " + $0 } ?? (item.isPlayed ? "已看完" : "未开始")]
                    .compactMap { $0 }.joined(separator: "  /  ")
                Button {
                    if offline, let server { Task { await server.refresh() } }
                    else { select(version) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 8) {
                                Text(server?.name ?? "Emby").font(.system(size: 15, weight: .semibold)).layoutPriority(1)
                                if !offline && !format.isEmpty {
                                    Text(format).font(.system(size: 12)).foregroundStyle(Pixon.muted).help(format)
                                }
                            }.lineLimit(1)
                            Text(offline ? "离线，点击重新连接" : label).font(.system(size: 12)).foregroundStyle(Pixon.muted)
                        }
                        Spacer()
                        if selected { Image(systemName: "checkmark") }
                    }.foregroundStyle(selected ? Pixon.accent : Pixon.text)
                        .padding(12).background(selected ? Pixon.tint : .clear, in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }.buttonStyle(ClickablePlainButtonStyle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .task(id: version.id) {
                        guard !offline, let client = server?.client, item.isPlayable,
                              let data = try? await client.item(item.id), !Task.isCancelled else { return }
                        summaries[version.id] = MediaSummary(source: data.mediaSources?.first)
                    }
            }
        }
        .frame(width: 360).padding(18)
        .presentationBackground(Pixon.panel)
    }
}

struct EpisodeTile: View {
    @Environment(\.embyClient) private var client
    @State private var hovering = false
    let episode: EmbyItem
    let selectionFill: Color?
    let isPlaying: Bool
    var latest = false

    private var isSelected: Bool { selectionFill != nil }

    private var selectionMark: (symbol: String, title: String) {
        if isPlaying { return ("waveform", "正在播放") }
        if episode.isPlayed { return ("checkmark", "上次观看") }
        return ("play.fill", episode.resumePositionSeconds == nil ? "已选" : "上次观看")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MediaArtwork(url: client?.imageURL(for: episode, type: .primary, maxWidth: 480),
                         radius: 8, pixels: 490, hovered: hovering, showPlay: true)
                .overlay(alignment: .bottom) { WatchBar(item: episode) }
                .overlay(alignment: .topTrailing) {
                    if episode.isPlayed ? !isSelected : latest {
                        Text(episode.isPlayed ? "已看" : "最新").font(.caption2)
                            .padding(5).background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(.white).padding(7)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selectionFill ?? .clear, lineWidth: 2.5))
                .overlay(alignment: .topLeading) {
                    if let selectionFill {
                        let mark = selectionMark
                        HStack(spacing: 4) {
                            Image(systemName: mark.symbol)
                                .font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
                            Text(mark.title).font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Pixon.onSelection)
                        .padding(.horizontal, 7).frame(height: 21)
                        .background(selectionFill, in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomTrailingRadius: 8))
                    }
                }
            Text([episode.indexNumber.map { String(format: "%02d", $0) }, episode.name].compactMap { $0 }.joined(separator: "  "))
                .font(.system(size: 14, weight: isSelected ? .semibold : .medium)).lineLimit(1)
                .foregroundStyle(Pixon.text)
            Text(episode.isPlayed ? "已看完" : episode.watchPosition.map { "已看 \( $0)" } ?? episode.runtimeText ?? "未观看")
                .font(.system(size: 13)).foregroundStyle(Pixon.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 只切换正在查看的媒体参数，实际播放继续使用原有的片源选择规则。
private struct MediaVersionInfo: View {
    let sources: [MediaSourceInfo]
    let sequence: String?
    let loading: Bool
    @State private var expanded = true
    @State private var sourceID: String?

    var body: some View {
        if let selected = sources.first(where: { $0.id == sourceID }) ?? sources.first {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 7) {
                            Text("媒体信息").font(Pixon.titleFont(18))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .medium)).foregroundStyle(Pixon.muted)
                        }
                        .frame(height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(ClickablePlainButtonStyle())
                    .accessibilityLabel(expanded ? "收起媒体信息" : "展开媒体信息")
                    .help(expanded ? "收起媒体信息" : "展开媒体信息")
                    if let sequence { Text(sequence).font(.system(size: 13)).foregroundStyle(Pixon.muted) }
                    Spacer()
                    if sources.count > 1 {
                        Text(expanded ? "仅对比参数，不切换播放片源" : "\(sources.count) 个版本")
                            .font(.system(size: 12)).foregroundStyle(Pixon.muted)
                    } else if MediaSummary(source: selected).dynamicRange.logo != nil {
                        RangeMark(source: selected)
                    }
                }
                if expanded {
                    if sources.count > 1 {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                                    Button { sourceID = source.id } label: {
                                        SourceCard(source: source, number: index + 1, isSelected: source.id == selected.id)
                                    }
                                    .buttonStyle(ClickablePlainButtonStyle())
                                    .accessibilityAddTraits(source.id == selected.id ? .isSelected : [])
                                }
                            }
                        }
                        .scrollIndicators(.never)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if selected.streams.isEmpty && selected.size == nil && selected.bitrate == nil {
                        Text("该版本暂未提供媒体参数").font(.system(size: 13)).foregroundStyle(Pixon.muted)
                    } else {
                        StreamCards(source: selected)
                    }
                }
            }
        } else {
            Text(loading ? "正在读取媒体信息…" : "当前片源暂未提供媒体信息")
                .font(.system(size: 13)).foregroundStyle(Pixon.muted).frame(height: 32)
        }
    }
}

/// 每个版本仅显示一个动态范围标识，详细规格留在下方的参数表。
struct RangeMark: View {
    let range: MediaSummary.DynamicRange?

    init(source: MediaSourceInfo) {
        range = source.videoStream == nil ? nil : MediaSummary(source: source).dynamicRange
    }

    init(range: MediaSummary.DynamicRange) {
        self.range = range
    }

    var body: some View {
        if let range {
            Group {
                if let logo = range.logo {
                    Image(logo.asset).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: logo.size.width, height: logo.size.height)
                } else {
                    Text(range.title).font(.system(size: 13, weight: .semibold))
                }
            }
            .foregroundStyle(Pixon.text)
            .accessibilityLabel(range.title)
            .help(range.title)
        }
    }
}

private struct SourceCard: View {
    let source: MediaSourceInfo
    let number: Int
    let isSelected: Bool

    var body: some View {
        let summary = MediaSummary(source: source)
        let size = source.size.map(StreamText.gigabytes)
        let rate = (source.bitrate ?? source.videoStream?.bitRate).map(StreamText.megabits)
        let description = [summary.resolution ?? summary.videoCodec, summary.dynamicRange.title,
                           StreamText.audioTitle(source, summary: summary), size, rate]
            .compactMap { $0 }.joined(separator: " · ")
        let shape = RoundedRectangle(cornerRadius: 8)
        HStack(spacing: 9) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Pixon.accent : Pixon.muted)
            Text(summary.resolution ?? summary.videoCodec ?? "版本 \(number)").fontWeight(.medium)
            RangeMark(source: source)
            if let size { Text(size).monospacedDigit().foregroundStyle(Pixon.muted) }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12).frame(height: 34)
        .background(isSelected ? Pixon.tint : Pixon.control, in: shape)
        .overlay(shape.strokeBorder(isSelected ? Pixon.accent.opacity(0.6) : .clear))
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("查看版本 \(number) 的参数")
        .accessibilityValue(description)
        .help("版本 \(number) · " + description)
    }
}

/// 保留原始流信息，视频、音频、字幕三列按相同的基线对齐。
private struct StreamCards: View {
    let source: MediaSourceInfo
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        let summary = MediaSummary(source: source)
        let video = source.videoStream
        let audio = StreamText.audioStream(source)
        let subtitle = source.subtitleStreams.first { StreamText.isEnglish($0.language) && $0.isTextSubtitleStream == true }
            ?? source.subtitleStreams.first { StreamText.isEnglish($0.language) } ?? source.subtitleStreams.first
        let shape = RoundedRectangle(cornerRadius: 10)
        HStack(alignment: .top, spacing: 0) {
            column("视频", icon: "film", rows: [
                ("标题", video?.displayTitle ?? summary.videoCodec ?? "未知"),
                ("分辨率", video.flatMap { v in v.width.flatMap { w in v.height.map { "\(w) × \($0)" } } } ?? "未知"),
                ("色彩范围", video == nil ? "未知" : summary.dynamicRange.title),
                ("文件大小", source.size.map(StreamText.gigabytes) ?? "未知"),
                ("码率", (source.bitrate ?? video?.bitRate).map(StreamText.megabits) ?? "未知"),
            ])
            Divider().padding(.vertical, 16)
            column("音频", icon: "waveform", count: source.audioStreams.count, rows: audio.map { a in [
                ("标题", a.displayTitle ?? a.title ?? a.codec?.uppercased() ?? "未知"),
                ("语言", StreamText.language(a.language)),
                ("编码", a.codec?.uppercased() ?? "未知"),
                ("声道数", a.channels.map(String.init) ?? "未知"),
                ("沉浸式音频", summary.isAtmos ? "Dolby Atmos" : summary.isDTSX ? "DTS:X" : "无"),
            ] } ?? [("音轨", source.mediaStreams == nil ? "未知" : "无")])
            Divider().padding(.vertical, 16)
            column("字幕", icon: "captions.bubble", count: source.subtitleStreams.count, rows: subtitle.map { t in [
                ("标题", t.displayTitle ?? t.title ?? t.codec?.uppercased() ?? "未知"),
                ("语言", StreamText.language(t.language)),
                ("编码", t.codec?.uppercased() ?? "未知"),
                ("来源", t.isExternal == true ? "外挂" : "内封"),
                ("取词", t.isTextSubtitleStream == true ? "支持逐句取词" : "图形字幕，暂不能取词"),
            ] } ?? [("字幕轨", source.mediaStreams == nil ? "未知" : "没有字幕")])
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Pixon.panel, in: shape)
        .overlay(shape.strokeBorder(Pixon.line).allowsHitTesting(false))
    }

    private func column(_ title: String, icon: String, count: Int = 1, rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(Pixon.muted).accessibilityHidden(true)
                Text(title).font(Pixon.titleFont(15)).accessibilityAddTraits(.isHeader)
                if count > 1 { Text("\(count) 条").font(.system(size: 12)).foregroundStyle(Pixon.muted) }
            }.padding(.bottom, 3)
            ForEach(rows, id: \.0) { key, value in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(key).font(.system(size: layout.compact ? 12 : 13))
                        .frame(width: layout.compact ? 62 : 70, alignment: .leading).foregroundStyle(Pixon.muted)
                    Text(value).lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
                        .help(value).textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, layout.compact ? 14 : 20).padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

enum StreamText {
    static func audioStream(_ source: MediaSourceInfo) -> MediaStream? {
        source.audioStreams.first { $0.index == source.defaultAudioStreamIndex }
            ?? source.audioStreams.first { $0.isDefault == true } ?? source.audioStreams.first
    }

    static func audioTitle(_ source: MediaSourceInfo, summary: MediaSummary) -> String {
        guard let audio = audioStream(source) else { return "无音轨" }
        let name: String
        if summary.isAtmos { name = "Dolby Atmos" }
        else if summary.isDTSX { name = "DTS:X" }
        else if audio.codec?.lowercased() == "eac3" { name = "Dolby Digital Plus" }
        else { return summary.audio ?? "未知音轨" }
        let channels = audio.channels.map { [8: "7.1", 6: "5.1", 2: "2.0", 1: "1.0"][$0] ?? "\($0) 声道" }
        return [name, channels].compactMap { $0 }.joined(separator: "  ")
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.2f GB", Double(bytes) / 1_073_741_824)
    }

    static func megabits(_ bps: Int) -> String {
        String(format: "%.2f Mbps", Double(bps) / 1_000_000)
    }

    static func isEnglish(_ code: String?) -> Bool {
        guard let code = code?.lowercased() else { return false }
        return code == "eng" || code == "en" || code.hasPrefix("en-")
    }

    private static let zhLocale = Locale(identifier: "zh_CN")

    /// eng → 英语；认不出来就原样显示。
    static func language(_ code: String?) -> String {
        guard let code, !code.isEmpty else { return "未知" }
        let zh = zhLocale
        if let name = zh.localizedString(forLanguageCode: code) { return name }
        if let name = Locale.Language(identifier: code).languageCode.flatMap({ zh.localizedString(forLanguageCode: $0.identifier) }) {
            return name
        }
        return code
    }
}

extension Array where Element: Hashable {
    /// 去重并保持原来的顺序。
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
