import DesignSystem
import LearningCore
import MediaServerKit
import SwiftUI
import TMDBKit

struct DetailTarget: Hashable {
    var tmdb: TMDBRef?
    var serverID: String?
    var item: EmbyItem?
    var scoped = false
    var episode: EmbyItem?
}

enum Route: Hashable {
    case detail(DetailTarget)
    case library(serverID: String, library: EmbyItem)
    case search
    case review
}

enum ShellSection: Hashable {
    case home, library, later, history, servers, settings
    case server(String)
    case study(StudySection)
}

/// 让搜索和详情叠在原页上，返回时 SwiftUI 仍持有之前的筛选、季集和滚动位置。
@MainActor @Observable
final class LibraryBrowser {
    var section = ShellSection.home
    var path: [Route] = []
    var searchScope: String?
    var searchTerm = ""
    var showAdd = false {
        didSet { if !showAdd { reconnectingID = nil } }
    }
    private(set) var reconnectingID: String?
    var showExamples = false
    var showUnavailable: String?
    var serverLane: UpdateLane?
    var showContinue = false
    var searchFocus = 0
    var history: [LibraryMatch] = []
    private(set) var historyUnavailable = 0
    private(set) var removedTitles: [(title: SavedTitle, position: Int)] = []
    var resume: [LibraryMatch] = []
    var loadingResume = true
    private(set) var index = MediaIndex()
    private(set) var indexRevision = 0
    private(set) var saved: [SavedTitle]
    private(set) var hidden: Set<String>
    private(set) var order: [String]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        saved = defaults.data(forKey: "library.saved").flatMap { try? JSONDecoder().decode([SavedTitle].self, from: $0) } ?? []
        order = defaults.stringArray(forKey: "sidebar.order") ?? []
        hidden = Set(defaults.stringArray(forKey: "sidebar.hidden") ?? [])
    }

    var scope: String? {
        if path.contains(.search) { return searchScope }
        if case .server(let id) = section { return id }
        return nil
    }

    func select(_ destination: ShellSection) {
        path.removeAll()
        searchScope = nil
        serverLane = nil
        showContinue = false
        section = destination
    }

    func push(_ route: Route) {
        if path.last != route { path.append(route) }
    }

    func search() {
        if path.last == .search { searchFocus += 1; return }
        let current = scope
        if let existing = path.firstIndex(of: .search) {
            path.removeSubrange(path.index(after: existing)...)
            searchFocus += 1
        } else {
            searchScope = current
            searchTerm = ""
            push(.search)
        }
    }

    func reconnect(_ server: ServerConnection) {
        reconnectingID = server.id
        showAdd = true
    }

    func back() {
        if showAdd { showAdd = false }
        else if !path.isEmpty { path.removeLast() }
        else if serverLane != nil || showContinue { serverLane = nil; showContinue = false }
    }

    func detail(_ source: LibraryMatch, scoped: Bool? = nil) {
        let title = index.parent(of: source)
        push(.detail(DetailTarget(tmdb: title.item.tmdbRef, serverID: title.serverID, item: title.item,
                                  scoped: scoped ?? (scope != nil),
                                  episode: source.item.kind == .episode ? source.item : nil)))
    }

    func versions(for source: LibraryMatch) -> [LibraryMatch] {
        let matches = index.editions(of: source)
        return matches.contains { $0.id == source.id } ? matches : [source] + matches
    }

    func preferredResults(_ entries: [LibraryMatch]) -> [LibraryMatch] {
        let byTitle = Dictionary(grouping: entries) { index.parent(of: $0).key }
        return index.unique(entries).compactMap { first in
            guard let versions = byTitle[index.parent(of: first).key] else { return first }
            for watched in resume {
                if let current = versions.first(where: { $0.id == watched.parentID }) { return current }
            }
            return MediaIndex.preferred(versions)
        }
    }

    func isSaved(_ match: LibraryMatch) -> Bool {
        let key = index.parent(of: match).key
        return saved.contains { $0.key == key }
    }

    func toggleSaved(_ match: LibraryMatch) {
        let title = index.parent(of: match)
        if let i = saved.firstIndex(where: { $0.key == title.key }) {
            removedTitles.append((saved.remove(at: i), i))
        } else {
            removedTitles.removeAll { $0.title.key == title.key }
            saved.insert(SavedTitle(title), at: 0)
        }
        saveTitles()
    }

    func undoRemoval() {
        guard let last = removedTitles.popLast() else { return }
        saved.insert(last.title, at: min(last.position, saved.count))
        saveTitles()
    }

    func dismissRemovals() { removedTitles.removeAll() }

    private func saveTitles() {
        defaults.set(try? JSONEncoder().encode(saved), forKey: "library.saved")
    }

    func later(in model: AppModel) -> [LibraryMatch] {
        saved.compactMap { record in
            let versions = index.matches(record.key).filter { model.server($0.serverID)?.state != .offline }
            if let watched = resume.first(where: { entry in versions.contains { $0.id == entry.parentID } }),
               let edition = versions.first(where: { $0.id == watched.parentID }) { return edition }
            if let found = MediaIndex.preferred(versions) { return found }
            guard let server = model.servers.first(where: { $0.storageID == record.server }) else { return nil }
            return LibraryMatch(serverID: server.id, item: record.item)
        }
    }

    func sorted(_ servers: [ServerConnection]) -> [ServerConnection] {
        servers.sorted {
            (order.firstIndex(of: $0.storageID) ?? Int.max) < (order.firstIndex(of: $1.storageID) ?? Int.max)
        }
    }

    func move(_ server: ServerConnection, by delta: Int, in servers: [ServerConnection]) {
        var ids = sorted(servers).map(\.storageID)
        guard let i = ids.firstIndex(of: server.storageID), ids.indices.contains(i + delta) else { return }
        ids.swapAt(i, i + delta)
        order = ids
        defaults.set(ids, forKey: "sidebar.order")
    }

    func toggleVisibility(_ server: ServerConnection) {
        let key = server.storageID
        if hidden.contains(key) { hidden.remove(key) }
        else {
            hidden.insert(key)
            if section == .server(server.id) { select(.servers) }
        }
        defaults.set(Array(hidden), forKey: "sidebar.hidden")
    }

    func rebuild(_ servers: [ServerConnection]) async {
        let sources = servers.map { ($0.id, $0.catalog) }
        let updated = await Task.detached(priority: .userInitiated) { MediaIndex(sources: sources) }.value
        guard !Task.isCancelled else { return }
        index = updated
        indexRevision &+= 1
    }

    func refreshResume(in model: AppModel) async {
        let sources = model.servers.map { ($0.id, $0.state == .offline ? nil : $0.client) }
        let fresh = await model.libraryStore.loadResume(sources) { items in
            self.resume = items.map { LibraryMatch(serverID: $0.serverID, item: $0.item) }
        }
        guard !Task.isCancelled else { return }
        loadingResume = false
        if section == .home, path.isEmpty { await model.prepareHistory(fresh) }
    }

    func loadHistory(in model: AppModel) async {
        let servers = model.servers.filter { $0.state != .offline }
        var unavailable = model.servers.count - servers.count
        let watched = await withTaskGroup(of: [LibraryMatch]?.self) { group in
            for server in servers {
                let client = server.client, id = server.id
                group.addTask {
                    guard let items = try? await client.watchHistory() else { return nil }
                    return items.map { LibraryMatch(serverID: id, item: $0) }
                }
            }
            var recent: [LibraryMatch] = []
            for await page in group {
                if let page { recent += page }
                else { unavailable += 1 }
            }
            return recent
        }
        guard !Task.isCancelled else { return }
        historyUnavailable = unavailable
        history = watched.sorted { ($0.item.userData?.lastPlayedDate ?? "") > ($1.item.userData?.lastPlayedDate ?? "") }
    }

    func resumed(_ match: LibraryMatch) -> LibraryMatch? {
        resume.first { $0.parentID == match.parentID }
    }

    func followed(in model: AppModel) -> [EpisodeUpdate] {
        var updates = [String: EpisodeUpdate]()
        for server in model.servers where server.state != .offline {
            for update in server.inventory.updates { updates[update.id] = update }
        }
        var seen = Set<String>()
        return resume.compactMap { entry -> EpisodeUpdate? in
            guard let update = updates[entry.parentID],
                  update.isNewer(than: entry) || (entry.id == update.episode.id && entry.item.resumePositionSeconds == nil),
                  seen.insert(index.parent(of: entry).key).inserted else { return nil }
            return update
        }.sorted { ($0.created ?? "") > ($1.created ?? "") }
    }
}

extension ServerConnection {
    var storageID: String { LibraryMatch.storageID(id) }

    func lane(for libraryID: String) -> UpdateLane {
        guard let lib = libraries.first(where: { $0.id == libraryID }) else { return .shows }
        return .classify(lib.displayName, collection: lib.collectionType)
    }

    var lanes: [UpdateLane] {
        let kinds = Set(libraries.map { lane(for: $0.id) })
        return UpdateLane.allCases.filter { kinds.contains($0) || ($0 == .movies && !inventory.movies.isEmpty) }
    }

    func shelfName(_ id: String?) -> String? { libraries.first { $0.id == id }?.displayName }
}

extension AppModel {
    var libraryRevision: [String] {
        servers.map { "\($0.id)|\($0.lastRefreshed?.timeIntervalSince1970 ?? 0)|\($0.state)" }
    }
    var browseRevision: [String] {
        servers.map { "\($0.id)|\($0.state == .offline)" } + [String(watchProgressRevision)]
    }
}

extension EmbyItem {
    var sequenceText: String? {
        guard let episode = indexNumber else { return nil }
        return (parentIndexNumber.map { "第 \($0) 季 · " } ?? "") + "第 \(episode) 集"
    }
    var updatedText: String {
        (parentIndexNumber.map { "第 \($0) 季 · " } ?? "") + (indexNumber.map { "更新至第 \($0) 集" } ?? "最近更新")
    }
}
