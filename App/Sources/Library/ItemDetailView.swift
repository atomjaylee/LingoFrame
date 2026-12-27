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
    @State private var info: TMDBTitle?
    @State private var metadataFinished = false
    @State private var full: EmbyItem?
    @State private var seasons: [EmbyItem] = []
    @State private var seasonID: String?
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
    @State private var loadingItem = true

    private var ref: TMDBRef? { target.tmdb ?? match?.item.tmdbRef }
    private var serverID: String? { match?.serverID }
    private var server: ServerConnection? { model.server(serverID) }
    private var client: EmbyClient? { server?.client }
    private var emby: EmbyItem? { full ?? match?.item }
    private var tmdb: TMDBClient? { model.tmdb }
    private var isSeries: Bool { ref?.type == .tv || emby?.kind == .series }
    private var current: LibraryMatch? { match.flatMap { browse.resumed($0) } }
    private var nextEpisode: EmbyItem? {
        if let item = current?.item, item.kind == .episode {
            return episodes.first { $0.id == item.id } ?? item
        }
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
    private var sourceInfo: EmbyItem? {
        guard isSeries else { return emby }
        guard let episode = nextEpisode else { return nil }
        return focusEpisode?.id == episode.id ? focusEpisode : episode
    }
    private var firstSource: MediaSourceInfo? { sourceInfo?.mediaSources?.first }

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
                .buttonStyle(PixonButton(scrolled ? .filled : .glass, height: 34, padding: 13, size: 14, radius: 18))
                .accessibilityLabel("返回" + backTitle)
            if target.scoped, let server, let match {
                HStack(spacing: 6) {
                    EmbySymbol(size: 16)
                    Text(server.name)
                    if let name = server.shelfName(server.inventory.shelves[match.item.id]) {
                        Text("/").foregroundStyle(.white.opacity(0.52))
                        Text(name)
                    }
                }.font(.system(size: 14, weight: .medium)).foregroundStyle(scrolled ? Pixon.text : .white)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(scrolled ? Pixon.control : .black.opacity(0.36), in: Capsule())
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
                             quality: MediaSummary(source: firstSource)) {
            heroActions
        } pager: { EmptyView() }
    }

    @ViewBuilder private var heroActions: some View {
        let height: CGFloat = layout.compact ? 39 : 44
        if let match {
            if server?.state == .offline {
                Button("重新连接") { if let server { Task { await server.refresh() } } }
                    .buttonStyle(PixonButton(.primary, height: height, radius: 24))
            } else if let item = preheatItem {
                HeroPlayButton(source: LibraryMatch(serverID: match.serverID, item: item), height: height)
            } else if episodesFailed || errorMessage != nil {
                Button("重新读取分集") { Task { await loadSeasons(); await loadEpisodes() } }
                    .buttonStyle(PixonButton(.glass, height: height, radius: 24))
            } else if isSeries {
                ProgressView().controlSize(.small)
            }
            if let latest, latest.id != nextEpisode?.id, server?.state != .offline {
                let crossSeason = latest.parentIndexNumber != nextEpisode?.parentIndexNumber
                let sequence = crossSeason ? latest.sequenceText : latest.indexNumber.map { "第 \($0) 集" }
                Button("播放最新" + (sequence.map { " · " + $0 } ?? "")) {
                    LibraryMatch(serverID: match.serverID, item: latest).play(in: model, openWindow: openWindow)
                }.buttonStyle(PixonButton(.glass, height: height, padding: 17, size: 14, radius: 23))
            }
            if editions.count > 1 {
                Button { showVersions = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.3.layers.3d")
                        Text([MediaSummary(source: firstSource).resolution, server?.name].compactMap { $0 }.joined(separator: " · "))
                        Image(systemName: "chevron.down").font(.caption)
                    }.lineLimit(1)
                }
                .buttonStyle(PixonButton(.glass, height: height, padding: layout.compact ? 12 : 18, size: 14, radius: 24))
                .help("选择片源")
                .popover(isPresented: $showVersions, arrowEdge: .bottom) {
                    EditionPicker(choices: editions, current: match) { new in
                        showVersions = false
                        if new.id != match.id { select(new) }
                    }
                }
            }
            SaveButton(match: match, size: height)
        } else {
            Button("连接 Emby") { browse.showAdd = true }.buttonStyle(PixonButton(.primary, height: 43, radius: 22))
            Button("继续选片") { browse.back() }.buttonStyle(PixonButton(.glass, height: 43, radius: 22))
        }
    }

    private var lower: some View {
        let waiting = match != nil && isSeries && loadingEpisodes
        return VStack(alignment: .leading, spacing: 26) {
            if let match {
                if isSeries { episodeList }
                if !waiting, let item = preheatItem {
                    mediaInformation(item, on: match.serverID)
                }
                if !waiting { related(match) }
            } else {
                Text("暂未入库").font(.title2.bold())
                Text("已连接的媒体库中还没有这部作品。").foregroundStyle(Pixon.muted)
                if isSeries, let seasons = info?.seasons, !seasons.isEmpty { tmdbSeasons(seasons) }
            }
            if !waiting, let cast = info?.cast, !cast.isEmpty { castRow(cast) }
        }.padding(.horizontal, layout.pad).padding(.top, 11).padding(.bottom, 52)
    }

    private func mediaInformation(_ item: EmbyItem, on id: String) -> some View {
        let sources = sourceInfo?.mediaSources ?? []
        let serverName = server?.name ?? "Emby"
        return VStack(alignment: .leading, spacing: layout.compact ? 16 : 32) {
            HStack(spacing: layout.compact ? 12 : 18) {
                SectionTitle("媒体信息", size: layout.compact ? 20 : 28).fixedSize()
                if let sequence = item.sequenceText {
                    Text(sequence).font(.system(size: 14)).foregroundStyle(Pixon.muted).fixedSize()
                }
                Spacer(minLength: 0)
                HStack(spacing: 9) {
                    Image(systemName: "film").accessibilityHidden(true)
                    Text(serverName).lineLimit(1).truncationMode(.middle).help(serverName)
                    if !sources.isEmpty { Text("·  \(sources.count) 个版本").fixedSize() }
                }
                .font(.system(size: layout.compact ? 14 : 17, weight: .medium))
                .foregroundStyle(Pixon.muted)
                mediaActions(item, on: id)
            }
            .padding(.horizontal, layout.compact ? 0 : 4)
            if !sources.isEmpty {
                MediaVersionInfo(sources: sources).id(item.id)
            } else if isSeries ? focusEpisode?.id != item.id : loadingItem {
                ProgressView("正在读取媒体信息…").controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: MediaSpecifications.height(for: layout))
            } else {
                Text("当前片源暂未提供媒体参数").font(.system(size: 14)).foregroundStyle(Pixon.muted)
            }
        }
        .padding(.top, layout.compact ? 12 : 7)
        .padding(.bottom, layout.compact ? 0 : 16)
    }

    @ViewBuilder private func mediaActions(_ item: EmbyItem, on id: String) -> some View {
        let study = item.studySource(serverID: id)
        let added = model.study.courses.contains { $0.id == study.id }
        if item.resumePositionSeconds != nil || item.isPlayed {
            Button { LibraryMatch(serverID: id, item: item).play(in: model, openWindow: openWindow, resume: false) } label: {
                Label("从头播放", systemImage: "arrow.counterclockwise")
            }.buttonStyle(PixonButton(.quiet, padding: 7, size: 13)).fixedSize()
        }
        Menu {
            Button(added ? "移出在学" : "加入在学") { model.study.toggleCourse(study) }
            Button(item.isPlayed ? "标记为未看" : "标记为已看") { Task { await setPlayed(!item.isPlayed, item) } }
            Button("刷新") { Task { await loadEmby(); if isSeries { await loadSeasons(); await loadEpisodes() } } }
        } label: { Image(systemName: "ellipsis").font(.system(size: 16)).frame(width: 32, height: 32) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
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
        let episodeID = nextEpisode?.id
        let block = selectedBlock ?? (episodes.firstIndex(where: { $0.id == episodeID }) ?? 0) / 30
        let pageSize = layout.compact ? 4 : 5
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                SectionTitle("选集")
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(seasons) { season in
                            Button(season.displayName) {
                                if seasonID != season.id {
                                    loadingEpisodes = true
                                    episodes = []
                                    seasonID = season.id
                                    selectedBlock = nil
                                    firstEpisode = nil
                                }
                            }.buttonStyle(PixonButton(season.id == seasonID ? .selected : .filled, height: 30, size: 13))
                                .accessibilityAddTraits(season.id == seasonID ? .isSelected : [])
                        }
                    }
                }.scrollIndicators(.never)
                if let n = episodes.last?.indexNumber {
                    Text("本季更新至第 \(n) 集").font(.system(size: 13)).foregroundStyle(Pixon.accent)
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
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(0..<((episodes.count + 29) / 30), id: \.self) { i in
                            let lower = episodes[i * 30].indexNumber ?? (i * 30 + 1)
                            let upper = episodes[min((i + 1) * 30, episodes.count) - 1].indexNumber ?? min((i + 1) * 30, episodes.count)
                            Button("\(lower)–\(upper)") { selectedBlock = i }
                                .buttonStyle(PixonButton(i == block ? .selected : .filled, height: 29, padding: 13, size: 13, radius: 15))
                                .accessibilityAddTraits(i == block ? .isSelected : [])
                        }
                    }
                }.scrollIndicators(.never)
                LazyVGrid(columns: layout.columns(layout.compact ? 8 : 10), spacing: 11) {
                    ForEach(episodes.dropFirst(block * 30).prefix(30)) { ep in
                        episodeButton(ep, active: ep.id == episodeID, compact: true)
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
                        ForEach(episodes) { ep in episodeButton(ep, active: ep.id == episodeID, compact: false).id(ep.id) }
                    }.scrollTargetLayout().padding(2)
                }
                .scrollIndicators(.never).fixedSize(horizontal: false, vertical: true)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $firstEpisode, anchor: .leading)
            } else {
                Text("暂无可播放的分集").foregroundStyle(Pixon.muted)
            }
        }
    }

    private func scrollEpisodes(to index: Int) {
        guard episodes.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { firstEpisode = episodes[index].id }
    }

    private func episodeButton(_ ep: EmbyItem, active: Bool, compact: Bool) -> some View {
        Button {
            guard let serverID else { return }
            LibraryMatch(serverID: serverID, item: ep).play(in: model, openWindow: openWindow)
        } label: {
            if compact {
                HStack(spacing: 6) {
                    if active { Image(systemName: "play.fill").font(.caption) }
                    Text(ep.indexNumber.map(String.init) ?? ep.displayName).lineLimit(1)
                    if ep.id == latest?.id { Text("新").font(.caption2).foregroundStyle(Pixon.accent) }
                }.frame(maxWidth: .infinity).frame(height: 43)
                .foregroundStyle(active ? Pixon.accent : ep.isPlayed ? Pixon.muted : Pixon.text)
                .background(active ? Pixon.tint : Pixon.control, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(active ? Pixon.accent : .clear))
            } else {
                EpisodeTile(episode: ep, isSelected: active, latest: ep.id == latest?.id)
                    .frame(width: max(1, layout.itemWidth(layout.compact ? 4 : 5) - 1))
            }
        }.buttonStyle(ClickablePlainButtonStyle())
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
        defer { if !Task.isCancelled { loadingItem = false } }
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
                selectedBlock = nil
                firstEpisode = nil
                let current = match.flatMap { browse.resumed($0)?.item }
                let lastSeason = loaded.first { $0.id == current?.seasonId || ($0.indexNumber != nil && $0.indexNumber == current?.parentIndexNumber) }
                seasonID = lastSeason?.id ?? loaded.first { ($0.userData?.unplayedItemCount ?? 0) > 0 }?.id ?? loaded.first?.id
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
            if loaded.count <= 30, !loaded.contains(where: { $0.id == firstEpisode }) {
                let pageSize = layout.compact ? 4 : 5
                let focus = loaded.firstIndex { $0.id == nextEpisode?.id } ?? 0
                let start = min(max(0, loaded.count - pageSize), max(0, focus - pageSize / 2))
                firstEpisode = loaded.indices.contains(start) ? loaded[start].id : nil
            }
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
    let isSelected: Bool
    var latest = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MediaArtwork(url: client?.imageURL(for: episode, type: .primary, maxWidth: 480),
                         radius: 10, pixels: 490, hovered: hovering, showPlay: true)
                .overlay(alignment: .bottom) { WatchBar(item: episode) }
                .overlay(alignment: .topTrailing) {
                    if latest || episode.isPlayed {
                        Text(episode.isPlayed ? "已看" : "最新").font(.caption2)
                            .padding(5).background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(.white).padding(7)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(isSelected ? Pixon.accent : .clear, lineWidth: 2))
            Text([episode.indexNumber.map { String(format: "%02d", $0) }, episode.name].compactMap { $0 }.joined(separator: "  "))
                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Text(episode.isPlayed ? "已看完" : episode.watchPosition.map { "已看 \( $0)" } ?? episode.runtimeText ?? "未观看")
                .font(.system(size: 13)).foregroundStyle(isSelected ? Pixon.accent : Pixon.muted)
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
    @State private var sourceID: String?
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        if let selected = sources.first(where: { $0.id == sourceID }) ?? sources.first {
            VStack(alignment: .leading, spacing: 16) {
                if sources.count > 1 {
                    Text("仅对比参数，不切换播放片源").font(.system(size: 13)).foregroundStyle(Pixon.muted)
                    let columns = min(sources.count, layout.content < 710 ? 2 : 3)
                    ScrollView(.horizontal) {
                        HStack(spacing: layout.gap) {
                            ForEach(sources) { source in
                                Button { sourceID = source.id } label: {
                                    SourceCard(source: source, isSelected: source.id == selected.id)
                                        .frame(width: layout.itemWidth(columns))
                                }
                                .buttonStyle(ClickablePlainButtonStyle())
                                .accessibilityAddTraits(source.id == selected.id ? .isSelected : [])
                                .help("查看此版本的音视频信息")
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if selected.streams.isEmpty {
                    Text(StreamText.line(selected.bitrate.map(StreamText.megabits), selected.size.map(StreamText.gigabytes),
                                         "当前片源暂未提供音视频参数"))
                        .font(.system(size: 14)).foregroundStyle(Pixon.muted)
                } else {
                    MediaSpecifications(source: selected)
                }
            }
        }
    }
}

/// 版本卡和播放器共用的动态范围标识。
struct RangeMark: View {
    let range: MediaSummary.DynamicRange?
    private var outlined = false

    init(source: MediaSourceInfo, outlined: Bool = false) {
        self.outlined = outlined
        let detected = MediaSummary(source: source).dynamicRange
        let video = source.videoStream
        let fields = [video?.videoRange, video?.videoRangeType, video?.displayTitle, video?.title]
        range = detected != .sdr || fields.contains(where: { $0?.localizedCaseInsensitiveContains("SDR") == true }) ? detected : nil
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
                    Text(range.title).font(.system(size: outlined ? 15 : 13, weight: outlined ? .medium : .semibold))
                }
            }
            .padding(.horizontal, outlined ? 6 : 0)
            .frame(height: outlined ? 24 : nil)
            .overlay {
                if outlined { RoundedRectangle(cornerRadius: 4).strokeBorder(Pixon.muted) }
            }
            .foregroundStyle(Pixon.text)
            .accessibilityLabel(range.title)
            .help(range.title)
        }
    }
}

private struct SourceCard: View {
    let source: MediaSourceInfo
    let isSelected: Bool
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        let summary = MediaSummary(source: source)
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let size = source.size.map(StreamText.gigabytes)
        let rate = (source.bitrate ?? source.videoStream?.bitRate).map(StreamText.megabits)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(summary.resolution ?? summary.videoCodec ?? "未知画质")
                    .font(.system(size: layout.compact ? 22 : 25, weight: .semibold)).tracking(-0.5)
                    .foregroundStyle(isSelected ? Pixon.accent : Pixon.text)
                if isSelected {
                    Text("当前查看").font(.system(size: 11, weight: .medium)).foregroundStyle(Pixon.accent)
                }
                Spacer(minLength: 0)
                RangeMark(source: source)
            }.frame(height: 34)
            Text(StreamText.audioTitle(source, summary: summary))
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Pixon.text.opacity(0.86))
            Text([size, rate].compactMap { $0 }.joined(separator: "    |    "))
                .font(.system(size: 13)).monospacedDigit().foregroundStyle(Pixon.muted)
                .help([size.map { "文件大小 " + $0 }, rate.map { "码率 " + $0 }].compactMap { $0 }.joined(separator: "，"))
        }
        .lineLimit(1).minimumScaleFactor(0.86)
        .padding(.horizontal, layout.compact ? 14 : 20).padding(.vertical, 18)
        .background(isSelected ? Pixon.tint : Pixon.panel, in: shape)
        .overlay(shape.strokeBorder(isSelected ? Pixon.accent.opacity(0.8) : Pixon.line))
        .contentShape(shape)
    }
}

/// 媒体参数常驻。左侧集中显示画质和文件规格，右侧分别说明音轨、字幕与取词能力。
private struct MediaSpecifications: View {
    let source: MediaSourceInfo
    @Environment(\.libraryLayout) private var layout

    static func height(for layout: LibraryLayout) -> CGFloat { layout.compact ? 172 : 214 }

    var body: some View {
        HStack(spacing: layout.compact ? 18 : 32) {
            videoCard
                .frame(width: (layout.content * 0.37).rounded())
            VStack(spacing: 0) {
                audioRow
                Rectangle().fill(Pixon.line).frame(height: 1)
                subtitleRow
            }
            .padding(.trailing, layout.compact ? 0 : 4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private var videoCard: some View {
        let video = source.videoStream
        let info = PlayerVideoInfo(kind: nil, source: source)
        let dimensions = video.flatMap { v in v.width.flatMap { w in v.height.map { "\(w) × \($0)" } } }
        let rate = (source.bitrate ?? video?.bitRate).map(StreamText.megabits)
        let size = source.size.map(StreamText.gigabytes)
        let compact = layout.compact
        let format = StreamText.line(dimensions, info.codec)
        let file = StreamText.line(rate, size)
        return VStack(alignment: .leading, spacing: compact ? 10 : 17) {
            HStack(spacing: 9) {
                Image(systemName: "display").symbolRenderingMode(.monochrome)
                    .foregroundStyle(Pixon.accent).accessibilityHidden(true)
                Text("视频")
            }
            .font(.system(size: compact ? 14 : 17, weight: .medium))
            HStack(spacing: 12) {
                Text(info.resolution ?? "画质未知")
                    .font(.system(size: compact ? 25 : 32, weight: .semibold))
                    .foregroundStyle(Pixon.text)
                RangeMark(source: source, outlined: true)
            }
            .fixedSize()
            if !format.isEmpty { Text(format) }
            if !file.isEmpty { Text(file).monospacedDigit() }
        }
        .font(.system(size: compact ? 14 : 18, weight: .medium))
        .foregroundStyle(Pixon.muted)
        .padding(.horizontal, compact ? 18 : 28)
        .padding(.vertical, compact ? 18 : 25)
        .frame(maxWidth: .infinity, minHeight: Self.height(for: layout), maxHeight: .infinity, alignment: .leading)
        .background {
            Pixon.panel.overlay {
                RadialGradient(colors: [Pixon.accent.opacity(0.11), .clear],
                               center: .topLeading, startRadius: 0, endRadius: compact ? 175 : 245)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 18, style: .continuous))
        .help(video?.displayTitle ?? video?.title ?? "视频规格")
    }

    private var audioRow: some View {
        let audio = StreamText.audioStream(source)
        let summary = MediaSummary(source: source)
        let title = audio.map { StreamText.trackName($0, kind: "音轨") } ?? "无音轨"
        let count = source.audioStreams.count
        let isDefault = audio.map { $0.isDefault == true || ($0.index != nil && $0.index == source.defaultAudioStreamIndex) } ?? false
        let caption = StreamText.line(isDefault ? "默认" : nil, count > 1 ? "共 \(count) 条" : nil)
        let details = audio.map { stream in
            let codec = stream.codec?.uppercased()
            let immersive = summary.isAtmos ? "Dolby Atmos" : summary.isDTSX ? "DTS:X" : "无沉浸式音频"
            return StreamText.line(codec == "EAC3" ? "EAC3 (DD+)" : codec,
                                   stream.channels.map { "\($0) 声道" }, immersive)
        } ?? ""
        return track(Image(systemName: "waveform"), title, caption, details, help: audio?.displayTitle ?? audio?.title) {
            if let channels = audio?.channels, let name = StreamText.channelLayout(channels) {
                Text("\(name) 声道")
            }
        }
    }

    private var subtitleRow: some View {
        let tracks = source.subtitleStreams
        let primary = PlaybackSession.learningSubtitles(from: source).primary
        let subtitle = primary.flatMap { choice in tracks.first { $0.index == choice.id } } ?? tracks.first
        let title = subtitle.map { StreamText.trackName($0, kind: "字幕") } ?? "无字幕"
        let details = subtitle.map { stream in
            let codec = stream.codec?.lowercased() == "subrip" ? "SubRip" : stream.codec?.uppercased()
            return StreamText.line(codec, stream.isExternal == true ? "外挂" : "内封")
        } ?? ""
        return track(Image("ClosedCaptions"), title, tracks.isEmpty ? "" : "共 \(tracks.count) 条", details,
                     help: subtitle?.displayTitle ?? subtitle?.title) {
            if primary?.isText == true {
                Label("支持逐句取词", systemImage: "checkmark.circle").foregroundStyle(Pixon.accent)
            } else if subtitle != nil {
                Text("暂不支持取词").foregroundStyle(Pixon.muted)
            }
        }
    }

    private func track<Trailing: View>(_ icon: Image, _ title: String, _ caption: String, _ details: String,
                                       help: String?, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: layout.compact ? 12 : 20) {
            icon.renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(Pixon.muted)
                .frame(height: layout.compact ? 25 : 33)
                .frame(width: layout.compact ? 30 : 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: layout.compact ? 7 : 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title).font(.system(size: layout.compact ? 16 : 22, weight: .semibold))
                    if !caption.isEmpty { Text(caption).foregroundStyle(Pixon.muted) }
                    Spacer(minLength: 0)
                    trailing().font(.system(size: layout.compact ? 15 : 20, weight: .semibold)).fixedSize()
                }
                if !details.isEmpty { Text(details).foregroundStyle(Pixon.muted) }
            }
            .font(.system(size: layout.compact ? 14 : 17, weight: .medium))
            .foregroundStyle(Pixon.text)
        }
        .padding(.vertical, layout.compact ? 13 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .help(help ?? title)
    }
}

enum StreamText {
    static func audioStream(_ source: MediaSourceInfo) -> MediaStream? {
        let tracks = source.audioStreams
        return source.defaultAudioStreamIndex.flatMap { index in tracks.first { $0.index == index } }
            ?? tracks.first { $0.isDefault == true } ?? tracks.first
    }

    static func line(_ parts: String?...) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    static func trackName(_ track: MediaStream, kind: String) -> String {
        guard let code = track.language, !code.isEmpty, code.lowercased() != "und" else { return kind }
        return language(code) + kind
    }

    static func channelLayout(_ count: Int) -> String? {
        [8: "7.1", 6: "5.1", 2: "2.0", 1: "1.0"][count]
    }

    static func audioTitle(_ source: MediaSourceInfo, summary: MediaSummary) -> String {
        guard let audio = audioStream(source) else { return "无音轨" }
        let name: String
        if summary.isAtmos { name = "Dolby Atmos" }
        else if summary.isDTSX { name = "DTS:X" }
        else if audio.codec?.lowercased() == "eac3" { name = "Dolby Digital Plus" }
        else { return summary.audio ?? "未知音轨" }
        let channels = audio.channels.map { channelLayout($0) ?? "\($0) 声道" }
        return [name, channels].compactMap { $0 }.joined(separator: "  ")
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.2f GB", Double(bytes) / 1_073_741_824)
    }

    static func megabits(_ bps: Int) -> String {
        String(format: "%.2f Mbps", Double(bps) / 1_000_000)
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
