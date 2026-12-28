import Foundation
import MediaServerKit
import Testing

private func sample(_ id: String, _ name: String, _ type: String, tmdb: String? = nil,
                    created: String? = nil, series: String? = nil, number: Int? = nil) -> EmbyItem {
    var item = EmbyItem(id: id, name: name, type: type)
    if let tmdb { item.providerIds = ["Tmdb": tmdb] }
    item.dateCreated = created
    item.seriesId = series
    item.indexNumber = number
    return item
}

@Test func bannerKeepsOneLandscapeAndAPosterIfTheOtherSourcesFail() throws {
    let account = EmbyAccount(serverURL: URL(string: "https://example.test")!, serverID: "A",
                              serverName: nil, userID: "sample", userName: "sample", accessToken: "")
    let client = EmbyClient(account: account, identity: ClientIdentity(appName: "test", appVersion: "1", deviceName: "test", deviceID: "1"))
    var film = sample("1", "电影", "Movie")
    film.imageTags = ["Primary": "poster"]
    let alternate = URL(filePath: "/example.jpg")
    let poster = try #require(client.imageURL(for: film, type: .primary, maxWidth: 2560))
    #expect(film.bannerURLs(using: client, alternate: nil, waiting: true).isEmpty)
    #expect(film.bannerURLs(using: client, alternate: alternate, waiting: false) == [alternate, poster])
    film.backdropImageTags = ["landscape"]
    let landscape = try #require(client.imageURL(for: film, type: .backdrop, maxWidth: 2560))
    #expect(film.bannerURLs(using: client, alternate: nil, waiting: true) == [landscape])
    #expect(film.bannerURLs(using: client, alternate: alternate, waiting: false) == [landscape, alternate, poster])
}

@Test func searchRetriesOnlyMissingServersAndDiscardsUnrelatedResults() {
    var results = LibrarySearchResults()
    let movie = sample("1", "星际穿越", "Movie")
    #expect(results.begin(term: "星际", scope: nil, online: ["A", "B"]) == ["A", "B"])
    results.receive([movie], from: "B")
    results.receive(nil, from: "A")
    #expect(results.failed == ["A"])
    #expect(results.begin(term: "星际", scope: nil, online: ["A", "B"]) == ["A"])
    #expect(results.entries.map(\.serverID) == ["B"])
    results.receive([movie], from: "A")
    #expect(results.entries.map(\.serverID) == ["A", "B"])
    #expect(results.failed.isEmpty)
    #expect(results.begin(term: "星际", scope: nil, online: ["A"]).isEmpty)
    #expect(results.entries.map(\.serverID) == ["A"])
    #expect(results.begin(term: "星际", scope: "B", online: ["A", "B"]) == ["B"])
    #expect(results.entries.isEmpty)
    results.receive([], from: "B")
    #expect(results.begin(term: "星际", scope: "B", online: ["A", "B"]).isEmpty)
    #expect(results.begin(term: "沙丘", scope: "B", online: ["A", "B"]) == ["B"])
    #expect(results.begin(term: "", scope: nil, online: ["A", "B"]).isEmpty)
    #expect(results.entries.isEmpty)
}

@Test func detailUsesNewerResumeFromTheSameServerEvenAfterRewinding() throws {
    var movie = sample("same", "星际穿越", "Movie")
    movie.userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"lastPlayedDate":"2026-05-20T15:15:15Z","playbackPositionTicks":3980000000}"#.utf8))
    let selected = LibraryMatch(serverID: "A", item: movie)
    var recent = movie
    recent.userData?.lastPlayedDate = "2026-05-20T15:15:16.000Z"
    recent.userData?.playbackPositionTicks = 1560000000
    let same = LibraryMatch(serverID: "A", item: recent)
    let other = LibraryMatch(serverID: "B", item: recent)
    #expect(selected.playbackItem(detail: movie, resume: same).resumePositionSeconds == 156)
    #expect(selected.playbackItem(detail: movie, resume: other).resumePositionSeconds == 398)
    #expect(selected.playbackItem(detail: recent, resume: selected).resumePositionSeconds == 156)
    #expect(selected.playbackItem(detail: nil, resume: same).resumePositionSeconds == 156)
    recent.userData?.played = true
    #expect(selected.playbackItem(detail: recent, resume: selected).isPlayed)
}

@Test func mediaIndexCombinesOnlyKnownWorksAndKeepsServerVersions() throws {
    let a = sample("a", "星际穿越", "Movie", tmdb: "157336", created: "2024-05-01")
    var b = sample("b", "Interstellar", "Movie", tmdb: "157336", created: "2026-05-01")
    b.userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"lastPlayedDate":"2026-05-20","playbackPositionTicks":49450000000}"#.utf8))
    let show = sample("c", "星际穿越", "Series", tmdb: "157336")
    let unknown = sample("4", "星际穿越", "Movie")
    let index = MediaIndex(sources: [("A", [a, show, unknown, a]), ("B", [b, unknown])])
    #expect(index.titles.count == 4)
    #expect(index.match(serverID: "B", itemID: "b")?.item == b)
    #expect(index.match(serverID: "A", itemID: "b") == nil)
    #expect(index.titles.first?.item.id == "b")
    let match = LibraryMatch(serverID: "A", item: a)
    #expect(index.editions(of: match).map(\.serverID) == ["A", "B"])
    #expect(index.editions(of: match)[1].item.resumePositionSeconds == 4945)
    #expect(index.editions(of: match)[0].item.resumePositionSeconds == nil)
    #expect(index.titles.filter { $0.item.tmdbID == nil }.count == 2)
}

@Test func episodeUpdatesRetainTheirServerAndSeparateResumeFromLatest() {
    let series = sample("1", "剧名", "Series", tmdb: "9")
    let older = sample("e3", "第三集", "Episode", created: "2026-10-02", series: "1", number: 3)
    let newer = sample("e5", "第五集", "Episode", created: "2026-12-23", series: "1", number: 5)
    let other = sample("other", "新剧", "Episode", created: "2026-11-05", series: "2", number: 1)
    let updates = EpisodeUpdate.group(serverID: "A", libraries: [("drama", [older, newer]), ("tv", [other])])
    #expect(updates.map(\.episode.item.id) == ["e5", "other"])
    #expect(updates.first?.libraryID == "drama")
    let index = MediaIndex(sources: [("A", [series]), ("B", [series])])
    let watch = LibraryMatch(serverID: "A", item: older)
    #expect(index.parent(of: watch).item == series)
    #expect(index.parent(of: watch).serverID == "A")
    #expect(updates[0].isNewer(than: watch))
    #expect(!updates[0].isNewer(than: LibraryMatch(serverID: "B", item: older)))
    #expect(!updates[0].isNewer(than: updates[0].episode))
}

@Test func detailFindsTheLastWatchedEpisodeInsteadOfTheNextUnplayedOne() throws {
    var episodes = (1...20).map { (n: Int) in sample("e\(n)", "单集", "Episode", series: "show", number: n) }
    episodes[18].userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"played":true,"lastPlayedDate":"2026-09-02T08:00:00Z"}"#.utf8))
    episodes[11].userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"played":true,"lastPlayedDate":"2026-09-03T08:00:00Z"}"#.utf8))
    let watched = DetailEpisodeFocus(episodes: episodes, preferredID: nil, fallbackID: "e13", pageSize: 5)
    #expect(watched.id == "e12")
    #expect(watched.firstID == "e10")
    let active = DetailEpisodeFocus(episodes: episodes, preferredID: "e20", fallbackID: "e13", pageSize: 4)
    #expect(active.firstID == "e17")
    #expect(active.id == "e20")
}

@Test func detailSelectsTheRightSeasonAndBlockEvenWithGaps() throws {
    let seasons = [sample("s1", "一", "Season", number: 1), sample("s2", "二", "Season", number: 2)]
    var episodes = (1...95).map { sample("e\($0)", "单集", "Episode", series: "show", number: $0 + 5) }
    episodes[60].seasonId = "s2"
    episodes[60].parentIndexNumber = 1
    #expect(DetailEpisodeFocus.seasonID(for: episodes[60], in: seasons) == "s2")
    episodes[60].seasonId = nil
    #expect(DetailEpisodeFocus.seasonID(for: episodes[60], in: seasons) == "s1")
    episodes[60].userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"playbackPositionTicks":800000000}"#.utf8))
    let position = DetailEpisodeFocus(episodes: episodes, preferredID: "another-season", fallbackID: "e1", pageSize: 4)
    #expect(position.id == "e61")
    #expect(position.block == 2)
    var titleOnly = episodes[60]
    titleOnly.name = "分集名称"
    titleOnly.userData = nil
    let updated = DetailEpisodeFocus.mergingProgress(episodes[60], into: titleOnly)
    #expect(updated.name == "分集名称")
    #expect(updated.resumePositionSeconds == 80)
    #expect(DetailEpisodeFocus.mergingProgress(episodes[60], into: episodes[0]).userData == nil)
    #expect(DetailEpisodeFocus(episodes: [episodes[0]], preferredID: "other", fallbackID: "other", pageSize: 4).id == nil)
    #expect(DetailEpisodeFocus(episodes: [], preferredID: nil, fallbackID: nil, pageSize: 4).id == nil)
}

@Test func savedTitleOmitsAddressesAndMediaData() throws {
    var item = sample("m1", "示例", "Movie", tmdb: "5")
    item.overview = "not needed"
    let saved = SavedTitle(LibraryMatch(serverID: "user@https://example.test", item: item))
    let data = try JSONEncoder().encode(saved)
    let raw = String(decoding: data, as: UTF8.self)
    #expect(!raw.contains("example.test"))
    #expect(!raw.contains("overview"))
    let restored = try JSONDecoder().decode(SavedTitle.self, from: data)
    #expect(restored.item.displayName == "示例")
    #expect(restored.key == saved.key)
}

@Test func moviesAndChildrensShowsKeepSeparateLanes() {
    #expect(UpdateLane.classify("动画电影", collection: "movies") == .movies)
    #expect(UpdateLane.classify("儿童", collection: "tvshows") == .children)
    #expect(UpdateLane.classify("动漫", collection: "tvshows") == .anime)
    #expect(UpdateLane.classify("欧美剧", collection: "tvshows") == .shows)
}

@Test func filteringChoosesTheCorrectEditionBeforeCheckingProgress() throws {
    let a = sample("movie", "电影", "Movie", tmdb: "42")
    var b = sample("movie", "电影", "Movie", tmdb: "42")
    b.genres = ["科幻"]
    b.userData = try JSONDecoder().decode(UserItemData.self, from: Data(#"{"playbackPositionTicks":49450000000}"#.utf8))
    let index = MediaIndex(sources: [("A", [a]), ("B", [b])])
    var query = LibraryQuery(serverID: "B", genre: "科幻", progress: .watching)
    let result = query.results(in: index, online: ["A","B"], resume: [])
    #expect(result.count == 1)
    #expect(result.first?.serverID == "B")
    #expect(result.first?.item.resumePositionSeconds == 4945)
    #expect(query.results(in: index, online: ["A"], resume: []).isEmpty)
    query.serverID = "A"
    #expect(query.results(in: index, online: ["A","B"], resume: []).isEmpty)
}

@Test func clearingFiltersKeepsCurrentKindAndSort() {
    var query = LibraryQuery(serverID: "B", genre: "纪录", kind: .movie, progress: .watching, sort: .name)
    #expect(query.filterCount == 3)
    query.clearFilters()
    #expect(query.filterCount == 0)
    #expect(query == LibraryQuery(kind: .movie, sort: .name))
    query.clearFilters()
    #expect(query == LibraryQuery(kind: .movie, sort: .name))
}

@Test func libraryDatesHandleBothEmbyAndJellyfinPrecision() throws {
    let date = try #require(EmbyItem.timestamp("2026-12-25T22:19:16Z"))
    let short = try #require(EmbyItem.timestamp("2026-12-25T22:19:16.324Z"))
    let precise = try #require(EmbyItem.timestamp("2026-12-25T22:19:16.3240000Z"))
    #expect(abs(precise.timeIntervalSince(date) - 0.324) < 0.001)
    #expect(abs(precise.timeIntervalSince(short)) < 0.001)
    #expect(EmbyItem.timestamp(nil) == nil)
    #expect(EmbyItem.timestamp("unknown") == nil)
}

@Test func newestLiveResumeWinsAcrossTwoVersionsUntilAServerIsSelected() throws {
    let a = sample("same-id", "影片", "Movie", tmdb: "703")
    let b = sample("same-id", "影片", "Movie", tmdb: "703")
    let recent = [LibraryMatch(serverID: "B", item: b), LibraryMatch(serverID: "A", item: a)]
    let catalog = MediaIndex(sources: [("A", [a]), ("B", [b])])
    let all: Set<String> = ["A", "B"]
    var filter = LibraryQuery(progress: .watching)
    #expect(filter.results(in: catalog, online: all, resume: recent).first?.serverID == "B")
    filter.serverID = "A"
    #expect(filter.results(in: catalog, online: all, resume: recent).first?.serverID == "A")
    filter.serverID = nil
    #expect(filter.results(in: catalog, online: ["A"], resume: recent).first?.serverID == "A")
}

@Test func backfilledEpisodesDoNotReplaceTheLatestAvailableEpisode() throws {
    let newest = sample("ep16", "16", "Episode", created: "2026-12-20", series: "x", number: 16)
    let backfill = sample("ep1", "1", "Episode", created: "2026-12-21", series: "x", number: 1)
    let updates = EpisodeUpdate.group(serverID: "main", libraries: [("lib", [backfill, newest])])
    let entry = try #require(updates.first)
    #expect(updates.count == 1)
    #expect(entry.created == "2026-12-21")
    #expect(entry.episode.item.indexNumber == 16)
}

@Test func libraryCoverUsesItsOwnImagesInServerOrder() throws {
    let account = EmbyAccount(serverURL: try #require(URL(string: "https://emby.example/emby")),
                              serverID: "server", serverName: "Emby", userID: "member",
                              userName: "viewer", accessToken: "")
    let client = EmbyClient(account: account, identity: ClientIdentity(appName: "Pixon", appVersion: "1",
                                                                      deviceName: "Mac", deviceID: "test"))
    var library = sample("collection", "电视剧", "CollectionFolder")
    library.imageTags = ["Primary": "front", "Thumb": "small"]
    library.backdropImageTags = ["back"]
    let urls = library.libraryCoverURLs(using: client)
    #expect(urls.map(\.path) == ["/emby/Items/collection/Images/Primary",
                                 "/emby/Items/collection/Images/Thumb",
                                 "/emby/Items/collection/Images/Backdrop/0"])
    library.imageTags?["Primary"] = "changed"
    #expect(library.libraryCoverURLs(using: client).first != urls.first)
    library.imageTags = ["thumb": "small"]
    #expect(library.libraryCoverURLs(using: client) == Array(urls.dropFirst()))
    library.imageTags = nil
    #expect(library.libraryCoverURLs(using: client) == Array(urls.suffix(1)))
    library.backdropImageTags = nil
    library.parentBackdropItemId = "parent"
    library.parentBackdropImageTags = ["other"]
    library.parentThumbItemId = "parent"
    library.parentThumbImageTag = "unrelated"
    #expect(library.libraryCoverURLs(using: client).isEmpty)
}
