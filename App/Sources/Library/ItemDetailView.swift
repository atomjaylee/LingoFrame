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
    @State private var full: EmbyItem?
    @State private var seasons: [EmbyItem] = []
    @State private var seasonID: String?
    @State private var episodes: [EmbyItem] = []
    @State private var selectedBlock: Int?
    @State private var focusEpisode: EmbyItem?
    @State private var episodesFailed = false
    @State private var errorMessage: String?
    @State private var showVersions = false
    @State private var showSources = false
    @State private var sourceID: String?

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
        if let emby, emby.isPlayable { return emby }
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
    private var sourceInfo: EmbyItem? { isSeries ? focusEpisode : emby }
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
        .overlay(alignment: .topLeading) { trail }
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
                .buttonStyle(PixonButton(.glass, height: 34, padding: 13, size: 14, radius: 18))
                .accessibilityLabel("返回" + backTitle)
            if target.scoped, let server, let match {
                HStack(spacing: 6) {
                    EmbySymbol(size: 16)
                    Text(server.name)
                    if let name = server.shelfName(server.inventory.shelves[match.item.id]) {
                        Text("/").foregroundStyle(.white.opacity(0.52))
                        Text(name)
                    }
                }.font(.system(size: 14, weight: .medium)).foregroundStyle(.white).shadow(radius: 5)
                    .padding(.horizontal, 9).padding(.vertical, 6).background(.black.opacity(0.36), in: Capsule())
            }
        }.padding(.leading, layout.pad).padding(.top, 19)
    }

    private var hero: some View {
        let title = emby?.displayName ?? info?.title ?? ref.flatMap { model.recommendations.entry(for: $0) }?.title ?? ""
        let image = tmdb?.imageURL(info?.backdropPath, size: .original) ??
            emby.flatMap { client?.imageURL(for: $0, type: .backdrop, maxWidth: 2560) } ?? match?.image(in: model, width: 2560)
        let year = (emby?.productionYear ?? info?.year).map(String.init)
        let length = isSeries ? (!seasons.isEmpty ? "\(seasons.count) 季" : latest?.updatedText) : emby?.runtimeText
        let genres = (emby?.genres ?? info?.genres ?? []).prefix(2).joined(separator: " · ")
        let metadata = [year, length, genres].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "   ·   ")
        return HeroInfoPanel(style: .detail, name: title, original: info?.originalTitle ?? emby?.originalTitle,
                             summary: metadata, description: info?.overview ?? emby?.overview, url: image,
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
        VStack(alignment: .leading, spacing: 26) {
            if let match {
                if isSeries { episodeList }
                if let item = preheatItem {
                    resourceRow(item, on: match.serverID)
                    if showSources, let sources = sourceInfo?.mediaSources, !sources.isEmpty {
                        sourcesSection(sources)
                    }
                }
                related(match)
            } else {
                Text("暂未入库").font(.title2.bold())
                Text("已连接的媒体库中还没有这部作品。").foregroundStyle(Pixon.muted)
                if isSeries, let seasons = info?.seasons, !seasons.isEmpty { tmdbSeasons(seasons) }
            }
            if let cast = info?.cast, !cast.isEmpty { castRow(cast) }
        }.padding(.horizontal, layout.pad).padding(.top, 11).padding(.bottom, 52)
    }

    private func resourceRow(_ item: EmbyItem, on id: String) -> some View {
        let study = item.studySource(serverID: id)
        let added = model.study.courses.contains { $0.id == study.id }
        let summary = MediaSummary(source: firstSource)
        let lines = [summary.resolution, summary.dynamicRange == .sdr ? nil : summary.dynamicRange.title, summary.audio,
                     firstSource?.audioStreams.first?.language.map(StreamText.language)]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            Image(systemName: "film").font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text([server?.name, item.sequenceText].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 15, weight: .semibold))
                if !lines.isEmpty { Text(lines).lineLimit(1).foregroundStyle(Pixon.muted).font(.system(size: 13)) }
            }
            Spacer()
            if firstSource != nil {
                Button { showSources.toggle() } label: { Label("媒体信息", systemImage: "info.circle") }
                    .buttonStyle(PixonButton(.quiet, padding: 7, size: 13))
            }
            if item.resumePositionSeconds != nil || item.isPlayed {
                Button { LibraryMatch(serverID: id, item: item).play(in: model, openWindow: openWindow, resume: false) } label: {
                    Label("从头播放", systemImage: "arrow.counterclockwise")
                }.buttonStyle(PixonButton(.quiet, padding: 7, size: 13))
            }
            Menu {
                Button(added ? "移出在学" : "加入在学") { model.study.toggleCourse(study) }
                Button(item.isPlayed ? "标记为未看" : "标记为已看") { Task { await setPlayed(!item.isPlayed, item) } }
                Button("刷新") { Task { await loadEmby(); if isSeries { await loadSeasons(); await loadEpisodes() } } }
            } label: { Image(systemName: "ellipsis").frame(width: 29, height: 29) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
        }
        .padding(.vertical, 15)
        .overlay(alignment: .bottom) { Rectangle().fill(Pixon.line).frame(height: 1) }
    }

    private func sourcesSection(_ sources: [MediaSourceInfo]) -> some View {
        let selected = sources.first { $0.id == sourceID } ?? sources.first
        return VStack(alignment: .leading, spacing: 16) {
            if sources.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 14) {
                        ForEach(sources) { source in
                            Button { sourceID = source.id } label: {
                                SourceCard(source: source, serverName: server?.name ?? "Emby", isSelected: source.id == selected?.id)
                            }.buttonStyle(ClickablePlainButtonStyle())
                        }
                    }
                }
            }
            if let selected { StreamCards(source: selected) }
        }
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                SectionTitle("选集")
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(seasons) { season in
                            Button(season.displayName) {
                                if seasonID != season.id { episodes = []; seasonID = season.id; selectedBlock = nil }
                            }.buttonStyle(PixonButton(season.id == seasonID ? .selected : .filled, height: 30, size: 13))
                        }
                    }
                }.scrollIndicators(.never)
                if let n = episodes.last?.indexNumber {
                    Text("本季更新至第 \(n) 集").font(.system(size: 13)).foregroundStyle(Pixon.accent)
                }
            }
            if episodes.count > 30 {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(0..<((episodes.count + 29) / 30), id: \.self) { i in
                            let lower = episodes[i * 30].indexNumber ?? (i * 30 + 1)
                            let upper = episodes[min((i + 1) * 30, episodes.count) - 1].indexNumber ?? min((i + 1) * 30, episodes.count)
                            Button("\(lower)–\(upper)") { selectedBlock = i }
                                .buttonStyle(PixonButton(i == block ? .selected : .filled, height: 29, padding: 13, size: 13, radius: 15))
                        }
                    }
                }.scrollIndicators(.never)
                LazyVGrid(columns: layout.columns(layout.compact ? 8 : 10), spacing: 11) {
                    ForEach(episodes.dropFirst(block * 30).prefix(30)) { ep in
                        episodeButton(ep, active: ep.id == episodeID, compact: true)
                    }
                }
            } else if episodesFailed {
                Button("分集读取失败，点按重试") { Task { await loadEpisodes() } }.buttonStyle(PixonButton())
            } else if !episodes.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: layout.gap) {
                        ForEach(episodes) { ep in episodeButton(ep, active: ep.id == episodeID, compact: false).id(ep.id) }
                    }.scrollTargetLayout().padding(2)
                }
                .scrollIndicators(.never).fixedSize(horizontal: false, vertical: true)
                .scrollTargetBehavior(.viewAligned)
            }
        }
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
        guard let client, let item = match?.item else { return }
        do {
            let loaded = try await client.seasons(of: item.id)
            guard !Task.isCancelled, match?.item.id == item.id else { return }
            seasons = loaded
            if !loaded.contains(where: { $0.id == seasonID }) {
                let current = match.flatMap { browse.resumed($0)?.item }
                let lastSeason = loaded.first { $0.id == current?.seasonId || ($0.indexNumber != nil && $0.indexNumber == current?.parentIndexNumber) }
                seasonID = lastSeason?.id ?? loaded.first { ($0.userData?.unplayedItemCount ?? 0) > 0 }?.id ?? loaded.first?.id
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadEpisodes() async {
        guard let client, let item = match?.item, isSeries, let seasonID else { return }
        do {
            let loaded = try await client.episodes(of: item.id, season: seasonID)
            guard !Task.isCancelled, self.seasonID == seasonID else { return }
            episodes = loaded
            selectedBlock = nil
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


private struct EditionPicker: View {
    let choices: [LibraryMatch]
    let current: LibraryMatch
    let select: (LibraryMatch) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @State private var summaries: [String: MediaSummary] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                SectionTitle("选择片源", size: 19)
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
                let info = summaries[version.id]
                let label = [info?.resolution, item.sequenceText, item.watchPosition.map { "已看至 " + $0 } ?? (item.isPlayed ? "已看完" : "未开始")]
                    .compactMap { $0 }.joined(separator: "  /  ")
                Button {
                    if offline, let server { Task { await server.refresh() } }
                    else { select(version) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(server?.name ?? "Emby").font(.system(size: 15, weight: .semibold))
                            Text(offline ? "离线，点击重新连接" : label).font(.system(size: 12)).foregroundStyle(Pixon.muted)
                        }
                        Spacer()
                        if selected { Image(systemName: "checkmark") }
                    }.foregroundStyle(selected ? Pixon.accent : Pixon.text)
                        .padding(12).background(selected ? Pixon.tint : .clear, in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }.buttonStyle(ClickablePlainButtonStyle())
                    .task(id: version.id) {
                        guard !offline, let client = server?.client, item.isPlayable,
                              let data = try? await client.item(item.id), !Task.isCancelled else { return }
                        summaries[version.id] = MediaSummary(source: data.mediaSources?.first)
                    }
            }
        }.frame(width: 320).padding(18)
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

/// 一个播放版本：动态范围、体积、码率、来自哪台服务器，选中的描边加亮并打勾。
struct SourceCard: View {
    let source: MediaSourceInfo
    let serverName: String
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(StreamText.rangeTitle(source)).font(.system(size: 16, weight: .bold)).lineLimit(1)
            HStack(spacing: 10) {
                if let size = source.size { Label(StreamText.gigabytes(size), systemImage: "internaldrive.fill") }
                if let bitrate = source.bitrate { Label(StreamText.megabits(bitrate), systemImage: "waveform") }
            }
            .labelStyle(CompactLabelStyle())
            .lineLimit(1)
            .fixedSize()
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.primary.opacity(0.75))
            HStack(spacing: 6) {
                EmbyMark(size: 14)
                Text(serverName).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, RexChrome.confirm.color).font(.system(size: 14))
                }
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minWidth: 190, alignment: .leading)
        .fixedSize()
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.primary.opacity(isSelected ? 0.75 : 0.16), lineWidth: 1.5))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .help("点一下查看这个版本的音视频信息")
    }
}

private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// 视频、音频、字幕三张信息卡。字幕卡会说明能不能逐句取词。
struct StreamCards: View {
    let source: MediaSourceInfo

    var body: some View {
        let summary = MediaSummary(source: source)
        let video = source.videoStream
        let audio = source.audioStreams.first { $0.index == source.defaultAudioStreamIndex } ?? source.audioStreams.first
        let subtitle = source.subtitleStreams.first { StreamText.isEnglish($0.language) && $0.isTextSubtitleStream == true }
            ?? source.subtitleStreams.first { StreamText.isEnglish($0.language) } ?? source.subtitleStreams.first
        HStack(alignment: .top, spacing: 10) {
            RexInfoCard("视频", systemImage: "film", rows: [
                ("标题", video?.displayTitle ?? "未知"),
                ("分辨率", video.flatMap { v in v.width.flatMap { w in v.height.map { "\(w)x\($0)" } } } ?? "未知"),
                ("色彩范围", summary.dynamicRange.title),
                ("文件大小", source.size.map(StreamText.gigabytes) ?? "未知"),
                ("码率", (video?.bitRate ?? source.bitrate).map(StreamText.megabits) ?? "未知"),
            ])
            RexInfoCard("音频", systemImage: "music.note", rows: audio.map { a in [
                ("标题", a.displayTitle ?? a.title ?? "未知"),
                ("语言", StreamText.language(a.language)),
                ("编码", a.codec?.uppercased() ?? "未知"),
                ("声道数", a.channels.map(String.init) ?? "未知"),
                ("全景声", summary.isAtmos ? "杜比全景声" : "否"),
            ] } ?? [("音频", "无")])
            RexInfoCard("字幕", systemImage: "captions.bubble", rows: subtitle.map { t in [
                ("标题", t.displayTitle ?? t.title ?? "未知"),
                ("语言", StreamText.language(t.language)),
                ("编码", t.codec?.uppercased() ?? "未知"),
                ("来源", t.isExternal == true ? "外挂" : "内封"),
                ("取词", t.isTextSubtitleStream == true ? "支持逐句取词" : "图形字幕，暂不能取词"),
            ] } ?? [("字幕", "没有字幕")])
        }
    }
}

enum StreamText {
    static func rangeTitle(_ source: MediaSourceInfo) -> String {
        let s = MediaSummary(source: source)
        switch s.dynamicRange {
        case .dolbyVision: return "Dolby Vision"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        case .sdr: return [s.resolution, "SDR"].compactMap { $0 }.joined(separator: " ")
        }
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
