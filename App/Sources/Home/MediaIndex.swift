import CryptoKit
import Foundation
import MediaServerKit
import TMDBKit

/// 同一部作品可以有多个版本。播放、进度、分集始终使用具体服务器和条目编号。
final class LibraryMatch: Identifiable, Hashable, Sendable {
    let serverID: String
    let item: EmbyItem
    let id: String
    let key: String

    init(serverID: String, item: EmbyItem) {
        self.serverID = serverID
        self.item = item
        id = Self.location(serverID, item.id)
        key = Self.workKey(item, location: id)
    }

    static func == (lhs: LibraryMatch, rhs: LibraryMatch) -> Bool { lhs.id == rhs.id && lhs.item == rhs.item }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var parentID: String {
        Self.location(serverID, item.kind == .episode ? item.seriesId ?? item.id : item.id)
    }

    /// 关窗后续播列表和详情分开刷新。只采用同一片源较新的记录，回看时进度也可以变小。
    func playbackItem(detail: EmbyItem?, resume: LibraryMatch?) -> EmbyItem {
        guard let resume, resume.id == id else { return detail ?? item }
        guard var detail else { return resume.item }
        if let fresh = EmbyItem.timestamp(resume.item.userData?.lastPlayedDate),
           let previous = EmbyItem.timestamp(detail.userData?.lastPlayedDate), fresh > previous {
            detail.userData = resume.item.userData
        }
        return detail
    }

    static func location(_ serverID: String, _ itemID: String) -> String { serverID + "\u{1f}" + itemID }

    private static func workKey(_ item: EmbyItem, location: String) -> String {
        let kind = item.kind == .series ? "tv" : "movie"
        if let id = item.tmdbID, id > 0 { return "\(kind):tmdb:\(id)" }
        if let id = item.providerIds?.first(where: { $0.key.lowercased() == "imdb" })?.value, !id.isEmpty {
            return "\(kind):imdb:\(id.lowercased())"
        }
        // 同名不一定是同一部作品。缺少外部编号时宁可分开显示。
        return "item:" + Self.storageID(location)
    }

    static func storageID(_ id: String) -> String {
        Data(SHA256.hash(data: Data(id.utf8))).base64EncodedString()
    }
}

/// 片单只保存离线展示需要的字段，不持久化播放地址、请求头、令牌或字幕路径。
struct SavedTitle: Codable, Sendable {
    let key: String
    let server: String
    let item: EmbyItem

    init(_ match: LibraryMatch) {
        key = match.key
        server = LibraryMatch.storageID(match.serverID)
        let source = match.item
        var compact = EmbyItem(id: source.id, name: source.name, type: source.type)
        compact.imageTags = source.imageTags
        compact.productionYear = source.productionYear
        compact.providerIds = source.providerIds
        compact.genres = source.genres
        item = compact
    }
}

struct MediaIndex: Sendable {
    private var items: [String: LibraryMatch] = [:]
    private var grouped: [String: [LibraryMatch]] = [:]
    private(set) var titles: [LibraryMatch] = []

    init(sources: [(String, [EmbyItem])] = []) {
        var order: [String] = []
        for (server, catalog) in sources {
            for item in catalog {
                let entry = LibraryMatch(serverID: server, item: item)
                guard items[entry.id] == nil else { continue }
                items[entry.id] = entry
                let key = entry.key
                if grouped[key] == nil { order.append(key) }
                grouped[key, default: []].append(entry)
            }
        }
        // 排序取作品的最近入库时间，默认播放版本取最近一次观看的位置。
        let ordered = order.compactMap { key -> (LibraryMatch, String)? in
            guard let matches = grouped[key], let choice = Self.preferred(matches) else { return nil }
            return (choice, matches.compactMap(\.item.dateCreated).max() ?? "")
        }
        titles = ordered.sorted { $0.1 > $1.1 }.map(\.0)
    }

    static func preferred(_ items: [LibraryMatch]) -> LibraryMatch? {
        items.max { ($0.item.userData?.lastPlayedDate ?? "") < ($1.item.userData?.lastPlayedDate ?? "") }
    }

    func editions(of match: LibraryMatch) -> [LibraryMatch] {
        let title = parent(of: match)
        return grouped[title.key] ?? [title]
    }

    func matches(_ key: String) -> [LibraryMatch] { grouped[key] ?? [] }
    func match(serverID: String, itemID: String) -> LibraryMatch? {
        items[LibraryMatch.location(serverID, itemID)]
    }

    func parent(of match: LibraryMatch) -> LibraryMatch {
        if let known = items[match.parentID] { return known }
        let ep = match.item
        guard ep.kind == .episode, let series = ep.seriesId else { return match }
        var item = EmbyItem(id: series, name: ep.seriesName, type: "Series")
        item.imageTags = ep.seriesPrimaryImageTag.map { ["Primary": $0] }
        item.backdropImageTags = ep.parentBackdropImageTags
        return LibraryMatch(serverID: match.serverID, item: item)
    }

    func unique(_ entries: [LibraryMatch]) -> [LibraryMatch] {
        var seen = Set<String>()
        return entries.filter { seen.insert(parent(of: $0).key).inserted }
    }
}

/// 同一次搜索按服务器保留成功结果。某台重试时，其他来源仍可直接播放。
struct LibrarySearchResults {
    private var term = ""
    private var scope: String?
    private var servers: [String] = []
    private var hits: [String: [LibraryMatch]] = [:]
    private(set) var failed: Set<String> = []

    var entries: [LibraryMatch] { servers.flatMap { hits[$0] ?? [] } }

    mutating func begin(term: String, scope: String?, online: [String]) -> [String] {
        if term != self.term || scope != self.scope { hits.removeAll() }
        self.term = term
        self.scope = scope
        failed.removeAll()
        servers = term.isEmpty ? [] : online.filter { scope == nil || $0 == scope }
        hits = hits.filter { servers.contains($0.key) }
        return servers.filter { hits[$0] == nil }
    }

    mutating func receive(_ items: [EmbyItem]?, from serverID: String) {
        guard let items else { failed.insert(serverID); return }
        hits[serverID] = items.map { LibraryMatch(serverID: serverID, item: $0) }
    }
}

enum UpdateLane: String, CaseIterable, Sendable {
    case shows = "剧集更新", movies = "最新电影", anime = "动漫更新", children = "儿童更新"

    static func classify(_ name: String, collection: String?) -> UpdateLane {
        if collection == "movies" { return .movies }
        let label = name.lowercased()
        if ["儿童", "少儿", "亲子", "kids", "children"].contains(where: label.contains) { return .children }
        if ["动漫", "动画", "番剧", "anime"].contains(where: label.contains) { return .anime }
        return .shows
    }
}

struct EpisodeUpdate: Identifiable, Sendable {
    let episode: LibraryMatch
    let libraryID: String
    var id: String { episode.parentID }

    /// 排序看入库日期，按钮则指向该剧可用的最新一集，补录旧集时不往回跳。
    static func group(serverID: String, libraries: [(String, [EmbyItem])]) -> [Self] {
        var rows: [Self] = []
        var indices: [String: Int] = [:]
        let ordered = libraries.flatMap { library, episodes in
            episodes.filter { $0.kind == .episode && $0.seriesId != nil }
                .map { Self(episode: LibraryMatch(serverID: serverID, item: $0), libraryID: library) }
        }.sorted { ($0.episode.item.dateCreated ?? "") > ($1.episode.item.dateCreated ?? "") }
        for row in ordered {
            if let index = indices[row.id] {
                if row.isNewer(than: rows[index].episode) {
                    let previous = rows[index]
                    rows[index] = Self(episode: row.episode, libraryID: previous.libraryID, date: previous.created)
                }
            } else {
                indices[row.id] = rows.count
                rows.append(row)
            }
        }
        return rows
    }

    let created: String?
    init(episode: LibraryMatch, libraryID: String, date: String? = nil) {
        self.episode = episode
        self.libraryID = libraryID
        created = date ?? episode.item.dateCreated
    }

    func isNewer(than resume: LibraryMatch) -> Bool {
        guard resume.parentID == id, resume.item.id != episode.item.id else { return false }
        let current = resume.item, next = episode.item
        return (next.parentIndexNumber ?? 0, next.indexNumber ?? 0) >
               (current.parentIndexNumber ?? 0, current.indexNumber ?? 0)
    }
}

/// 选集区定位最后看过的单集。续播按钮可能指向下一集，两者不一定相同。
struct DetailEpisodeFocus {
    let id: String?
    let firstID: String?
    let block: Int

    static func seasonID(for episode: EmbyItem?, in seasons: [EmbyItem]) -> String? {
        guard let episode else { return nil }
        if let id = episode.seasonId, seasons.contains(where: { $0.id == id }) { return id }
        guard let number = episode.parentIndexNumber else { return nil }
        return seasons.first { $0.indexNumber == number }?.id
    }

    static func lastWatched(in episodes: [EmbyItem]) -> EmbyItem? {
        let dated = episodes.compactMap { episode in
            EmbyItem.timestamp(episode.userData?.lastPlayedDate).map { ($0, episode) }
        }
        return dated.max { $0.0 < $1.0 }?.1
            ?? episodes.last { $0.resumePositionSeconds != nil }
            ?? episodes.last { $0.isPlayed }
    }

    /// 分集列表提供标题和剧照，迟到的观看记录只补同一集的进度。
    static func mergingProgress(_ watched: EmbyItem?, into episode: EmbyItem) -> EmbyItem {
        guard let watched, watched.id == episode.id, watched.seriesId == episode.seriesId else { return episode }
        var result = episode
        result.userData = lastWatched(in: [episode, watched])?.userData ?? episode.userData
        return result
    }

    init(episodes: [EmbyItem], preferredID: String?, fallbackID: String?, pageSize: Int) {
        let focused = episodes.first { $0.id == preferredID }
            ?? Self.lastWatched(in: episodes)
            ?? episodes.first { $0.id == fallbackID }
        let index = episodes.firstIndex { $0.id == focused?.id } ?? 0
        let first = max(0, min(index - pageSize / 2, episodes.count - pageSize))
        id = focused?.id
        firstID = episodes.isEmpty ? nil : episodes[first].id
        block = index / 30
    }
}

/// 每台 Emby 独立建立片目。只并发读取两个库，避免大库的解码和排序挤占主线程。
struct ServerInventory: Sendable {
    var catalog: [EmbyItem] = []
    private var tmdb: [TMDBRef: Int] = [:]
    var movies: [LibraryMatch] = []
    var shelves: [String: String] = [:]
    var updates: [EpisodeUpdate] = []
    var unavailable = Set<String>()
    private var episodePages: [String: [EmbyItem]] = [:]

    func item(matching ref: TMDBRef) -> EmbyItem? { tmdb[ref].map { catalog[$0] } }

    nonisolated static func read(serverID: String, client: EmbyClient, libraries: [EmbyItem],
                                 previous: Self) async -> Self {
        var result = Self()
        var catalogPages: [String: [EmbyItem]] = [:]
        for start in stride(from: 0, to: libraries.count, by: 2) {
            if Task.isCancelled { return previous }
            await withTaskGroup(of: (String, [EmbyItem]?, [EmbyItem]?).self) { group in
                for library in libraries.dropFirst(start).prefix(2) {
                    group.addTask {
                        let episodes: [EmbyItem]? = library.collectionType == "movies"
                            ? [] : try? await client.newEpisodes(in: library.id)
                        let items = try? await client.catalog(in: library.id)
                        return (library.id, items, episodes)
                    }
                }
                for await (id, items, episodes) in group {
                    if items == nil || episodes == nil { result.unavailable.insert(id) }
                    catalogPages[id] = items ?? previous.catalog.filter { previous.shelves[$0.id] == id }
                    result.episodePages[id] = episodes ?? previous.episodePages[id]
                }
            }
        }
        for lib in libraries {
            for item in catalogPages.removeValue(forKey: lib.id) ?? [] where result.shelves[item.id] == nil {
                let position = result.catalog.count
                result.shelves[item.id] = lib.id
                result.catalog.append(item)
                if let id = item.tmdbID {
                    let ref = TMDBRef(type: item.kind == .series ? .tv : .movie, id: id)
                    if result.tmdb[ref] == nil { result.tmdb[ref] = position }
                }
                if item.kind == .movie { result.movies.append(LibraryMatch(serverID: serverID, item: item)) }
            }
        }
        result.movies.sort { ($0.item.dateCreated ?? "") > ($1.item.dateCreated ?? "") }
        result.updates = EpisodeUpdate.group(serverID: serverID, libraries: libraries.map {
            ($0.id, result.episodePages[$0.id] ?? [])
        })
        return result
    }
}

struct LibraryQuery: Sendable, Hashable {
    enum Kind: String, CaseIterable { case all = "全部", movie = "电影", series = "剧集" }
    enum Sort: String, CaseIterable { case created = "最近入库", year = "上映年份", name = "片名顺序" }
    enum Progress: String, CaseIterable { case any = "全部进度", fresh = "未开始", watching = "观看中", finished = "已看完" }

    var serverID: String?
    var genre: String?
    var kind: Kind = .all
    var progress: Progress = .any
    var sort: Sort = .created
    var filterCount: Int { (serverID == nil ? 0 : 1) + (genre == nil ? 0 : 1) + (progress == .any ? 0 : 1) }

    mutating func clearFilters() {
        serverID = nil
        genre = nil
        progress = .any
    }

    func results(in index: MediaIndex, online: Set<String>, resume: [LibraryMatch]) -> [LibraryMatch] {
        let points = Dictionary(resume.enumerated().map { ($0.element.parentID, $0.offset) },
                                uniquingKeysWith: min)
        var rows: [LibraryMatch] = []
        rows.reserveCapacity(index.titles.count)
        for match in index.titles {
            let item = match.item
            if kind != .all && item.kind != (kind == .movie ? .movie : .series) { continue }
            let choices = index.editions(of: match).filter {
                online.contains($0.serverID) && (serverID == nil || $0.serverID == serverID)
            }
            guard let selected = choices.min(by: { lhs, rhs in
                let first = points[lhs.id] ?? .max, second = points[rhs.id] ?? .max
                if first != second { return first < second }
                return (lhs.item.userData?.lastPlayedDate ?? "") > (rhs.item.userData?.lastPlayedDate ?? "")
            }) else { continue }
            if let genre, selected.item.genres?.contains(genre) != true { continue }
            let watched = selected.item.isPlayed && points[selected.id] == nil
            let started = points[selected.id] != nil || selected.item.resumePositionSeconds != nil
            switch progress {
            case .fresh where started || watched: continue
            case .watching where !started || watched: continue
            case .finished where !watched: continue
            default: rows.append(selected)
            }
        }
        switch sort {
        case .created:
            if serverID != nil { rows.sort { ($0.item.dateCreated ?? "") > ($1.item.dateCreated ?? "") } }
        case .year: rows.sort { ($0.item.productionYear ?? 0) > ($1.item.productionYear ?? 0) }
        case .name: rows.sort { $0.item.displayName.localizedStandardCompare($1.item.displayName) == .orderedAscending }
        }
        return rows
    }
}

extension EmbyItem {
    /// 首页和详情使用同一张横图。备选剧照下载失败时仍可回退到海报。
    func bannerURLs(using client: EmbyClient?, alternate: URL?, waiting: Bool) -> [URL] {
        let backdrop = client?.imageURL(for: self, type: .backdrop, maxWidth: 2560)
        let thumb = client?.imageURL(for: self, type: .thumb, maxWidth: 2560)
        let poster = client?.imageURL(for: self, type: .primary, maxWidth: 2560)
        var result: [URL] = []
        for case let url? in [backdrop, thumb == poster ? nil : thumb, alternate, waiting ? nil : poster] {
            if !result.contains(url) { result.append(url) }
        }
        return result
    }

    /// 只用这个媒体库自己的图片。忽略父目录的缩略图与影片剧照，避免各个库显示同一张图。
    func libraryCoverURLs(using client: EmbyClient) -> [URL] {
        let tags: [(ImageType, String?)] = [(.primary, imageTag(.primary)), (.thumb, imageTag(.thumb)),
                                           (.backdrop, backdropImageTags?.first)]
        return tags.compactMap { type, tag in
            guard let tag, !tag.isEmpty else { return nil }
            return client.imageURL(for: self, type: type, maxWidth: 512)
        }
    }

    var dateAdded: Date? { Self.timestamp(dateCreated) }

    /// Emby 时间有整秒、毫秒和七位小数三种常见精度，日期与时区均不能省略。
    static func timestamp(_ string: String?) -> Date? {
        guard let value = string else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value)) ??
               (try? Date.ISO8601FormatStyle().parse(value))
    }
}
