import Foundation

/// 登录成功后保存的账号信息。accessToken 是敏感信息，只能存进 CredentialStore。
public struct EmbyAccount: Hashable, Codable, Sendable {
    public var serverURL: URL
    public var serverID: String?
    public var serverName: String?
    public var userID: String
    public var userName: String
    public var accessToken: String

    public init(serverURL: URL, serverID: String?, serverName: String?, userID: String, userName: String,
                accessToken: String) {
        self.serverURL = serverURL
        self.serverID = serverID
        self.serverName = serverName
        self.userID = userID
        self.userName = userName
        self.accessToken = accessToken
    }
}

/// 连接和登录：探测服务器地址、用户名密码登录。
public struct EmbyConnector: Sendable {
    let identity: ClientIdentity
    let session: URLSession

    public init(identity: ClientIdentity, session: URLSession = .shared) {
        self.identity = identity
        self.session = session
    }

    /// 把用户输入的地址规范化：补 http://、去掉末尾斜杠。
    public static func normalize(_ address: String) throws -> URL {
        var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw EmbyError.invalidAddress }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host() != nil else { throw EmbyError.invalidAddress }
        return url
    }

    /// 探测服务器。有些部署需要 /emby 前缀，两种都试。返回实际可用的根地址。
    public func probe(_ address: String) async throws -> (url: URL, info: ServerInfo) {
        let base = try Self.normalize(address)
        var candidates = [base]
        if !base.path.lowercased().hasSuffix("/emby") { candidates.append(base.appendingPathComponent("emby")) }
        var lastError: Error = EmbyError.notAnEmbyServer
        var unavailable: EmbyError?
        for candidate in candidates {
            do {
                let info: ServerInfo = try await Transport(baseURL: candidate, identity: identity, token: nil, session: session)
                    .get("System/Info/Public")
                guard info.id != nil || info.serverName != nil else { continue }
                return (candidate, info)
            } catch let error as EmbyError {
                if case .network = error { throw error }
                if case .http(let status, _) = error, status == 429 || (500...599).contains(status) {
                    let busy = EmbyError.http(status: status, message: "服务暂时不可用，请稍后重试")
                    if status == 429 { throw busy }
                    unavailable = busy
                }
                lastError = error
            }
        }
        // 备用路径不存在，不能据此断定刚才返回临时错误的地址填错了。
        if let unavailable { throw unavailable }
        if case .decoding = lastError as? EmbyError { throw EmbyError.notAnEmbyServer }
        if case .http = lastError as? EmbyError { throw EmbyError.notAnEmbyServer }
        throw lastError
    }

    public func login(serverURL: URL, info: ServerInfo, username: String, password: String) async throws -> EmbyAccount {
        struct Body: Encodable { let username: String; let pw: String }
        struct Response: Decodable {
            struct User: Decodable { let id: String; let name: String? }
            let user: User
            let accessToken: String
            let serverId: String?
        }
        let response: Response = try await Transport(baseURL: serverURL, identity: identity, token: nil, session: session)
            .post("Users/AuthenticateByName", body: Body(username: username, pw: password))
        return EmbyAccount(serverURL: serverURL, serverID: response.serverId ?? info.id, serverName: info.serverName,
                           userID: response.user.id, userName: response.user.name ?? username,
                           accessToken: response.accessToken)
    }
}

/// 登录后的 Emby 客户端。值类型、无状态，可以在任意线程使用。
public struct EmbyClient: Sendable {
    public let account: EmbyAccount
    var transport: Transport

    public init(account: EmbyAccount, identity: ClientIdentity, session: URLSession = .shared) {
        self.account = account
        transport = Transport(baseURL: account.serverURL, identity: identity, token: account.accessToken, session: session)
    }

    /// 媒体请求不携带接口认证头到重定向地址。
    /// 预加载也用正式 UA：播放引擎只在请求头完全一致时接管预热的数据，UA 不同会从头再取一次直链。
    public var playbackHTTPHeaders: [String: String] { ["User-Agent": transport.identity.userAgent] }

    /// 预加载的接口请求使用单独的 UA，用户、设备和认证信息保持一致，不影响正式播放。
    public func forPreloading() -> EmbyClient {
        var client = self
        client.transport.isPreloading = true
        return client
    }

    private var user: String { "Users/\(account.userID)" }
    static let listFields = "PrimaryImageAspectRatio,ProductionYear,Overview,PremiereDate,RunTimeTicks,Genres,OfficialRating,CommunityRating,ProviderIds,UserDataLastPlayedDate"

    // MARK: 用户与媒体库

    /// 验证令牌是否仍然有效。
    public func validate() async throws {
        let _: EmbyItemLike = try await transport.get(user)
    }

    public func views() async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("\(user)/Views")
        return page.items
    }

    public func resumeItems(limit: Int = 24) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("\(user)/Items/Resume", [
            "Limit": "\(limit)", "MediaTypes": "Video", "Fields": Self.listFields,
            "EnableUserData": "true", "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Thumb",
        ])
        let entries = discProgress
        guard !entries.isEmpty else { return page.items }
        var resume = applyingDiscProgress(to: page.items)
        let seen = Set(resume.map(\.id))
        let missing = entries.filter { !seen.contains($0.key) }
            .sorted { $0.value.savedAt > $1.value.savedAt }.prefix(limit).map(\.key)
        if !missing.isEmpty, let extra: ItemsPage = try? await transport.get("\(user)/Items", [
            "Ids": missing.joined(separator: ","), "Fields": Self.listFields,
            "EnableUserData": "true", "EnableImageTypes": "Primary,Backdrop,Thumb",
        ]) {
            resume += applyingDiscProgress(to: extra.items).filter {
                missing.contains($0.id) && !$0.isPlayed && $0.resumePositionSeconds != nil
            }
        }
        return Array(resume.sorted { ($0.userData?.lastPlayedDate ?? "") > ($1.userData?.lastPlayedDate ?? "") }.prefix(limit))
    }

    public func nextUp(limit: Int = 24, seriesID: String? = nil) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("Shows/NextUp", [
            "UserId": account.userID, "Limit": "\(limit)", "SeriesId": seriesID, "Fields": Self.listFields,
            "EnableUserData": "true", "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Thumb",
        ])
        return page.items
    }

    /// 「继续观看」：没看完的条目，加上看完一集后的下一集（同一部剧已有没看完的就不重复）。
    /// 下一集本身没播放过，用整部剧的最近播放时间排序，和没看完的条目放在同一条时间线上。
    public func continueWatching(limit: Int = 24) async -> [(item: EmbyItem, lastPlayed: String?)] {
        await resumePage(limit: limit).entries
    }

    func resumePage(limit: Int = 24) async -> (entries: [(item: EmbyItem, lastPlayed: String?)], complete: Bool) {
        async let resumeRequest = resumeItems(limit: limit)
        async let nextUpRequest = nextUp(limit: limit)
        let (unfinished, following) = (try? await resumeRequest, try? await nextUpRequest)
        let resume = unfinished ?? []
        let nextUp = following ?? []
        let seen = Set(resume.map(\.id)), busySeries = Set(resume.compactMap(\.seriesId))
        let upcoming = nextUp.filter { !seen.contains($0.id) && !busySeries.contains($0.seriesId ?? "") }
        let seriesIDs = Array(Set(upcoming.compactMap(\.seriesId)))
        var seriesPlayed: [String: String] = [:]
        if !seriesIDs.isEmpty, let page: ItemsPage = try? await transport.get("\(user)/Items", [
            "Ids": seriesIDs.joined(separator: ","), "Fields": "UserDataLastPlayedDate", "EnableUserData": "true",
        ]) {
            for series in page.items { seriesPlayed[series.id] = series.userData?.lastPlayedDate }
        }
        let entries = resume.map { (item: $0, lastPlayed: $0.userData?.lastPlayedDate) }
            + upcoming.map { (item: $0, lastPlayed: $0.seriesId.flatMap { seriesPlayed[$0] }) }
        return (entries.sorted { ($0.lastPlayed ?? "") > ($1.lastPlayed ?? "") }, unfinished != nil && following != nil)
    }

    public func latest(in parentID: String, limit: Int = 24) async throws -> [EmbyItem] {
        let items: [EmbyItem] = try await transport.get("\(user)/Items/Latest", [
            "ParentId": parentID, "Limit": "\(limit)", "Fields": Self.listFields,
            "EnableUserData": "true", "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Thumb",
        ])
        return applyingDiscProgress(to: items)
    }

    public enum Sort: String, Sendable, CaseIterable {
        case name = "SortName"
        case dateAdded = "DateCreated"
        case premiereDate = "PremiereDate"
        case rating = "CommunityRating"

        public var title: String {
            switch self {
            case .name: "名称"
            case .dateAdded: "加入时间"
            case .premiereDate: "上映时间"
            case .rating: "评分"
            }
        }
    }

    public func items(in parentID: String, types: [String] = ["Movie", "Series"], sort: Sort = .name,
                      descending: Bool = false, start: Int = 0, limit: Int = 60) async throws -> ItemsPage {
        var page: ItemsPage = try await transport.get("\(user)/Items", [
            "ParentId": parentID, "Recursive": "true", "IncludeItemTypes": types.joined(separator: ","),
            "SortBy": sort == .name ? "SortName" : "\(sort.rawValue),SortName",
            "SortOrder": descending ? "Descending" : "Ascending",
            "StartIndex": "\(start)", "Limit": "\(limit)", "Fields": Self.listFields,
            "EnableUserData": "true", "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Thumb",
            "EnableTotalRecordCount": "true",
        ])
        page.items = applyingDiscProgress(to: page.items)
        return page
    }

    /// 全部媒体库按作品合并。只请求海报所需的标签，不在拉取片目时下载图片或播放信息。
    public func catalog(in parentID: String) async throws -> [EmbyItem] {
        var catalog: [EmbyItem] = []
        var seen = Set<String>()
        var start = 0
        repeat {
            try Task.checkCancellation()
            let page: ItemsPage = try await transport.get("\(user)/Items", [
                "ParentId": parentID, "Recursive": "true", "IncludeItemTypes": "Movie,Series",
                "Fields": "ProviderIds,ProductionYear,UserDataLastPlayedDate,DateCreated,OriginalTitle,RunTimeTicks,Genres",
                "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Thumb,Logo", "EnableUserData": "true",
                "SortBy": "DateCreated,SortName", "SortOrder": "Descending", "EnableTotalRecordCount": "true",
                "StartIndex": "\(start)", "Limit": "2000",
            ])
            let fresh = page.items.filter { seen.insert($0.id).inserted }
            if fresh.isEmpty { break }
            catalog += fresh
            start += page.items.count
            // 兼容服务端限制单页数量、忽略分页参数或不返回总数的情况。
            if let count = page.totalRecordCount, count > 0 {
                if start >= count { break }
            } else if page.items.count < 2000 { break }
        } while true
        return applyingDiscProgress(to: catalog)
    }

    /// 剧集按单集入库时间取新，不能用剧集创建时间代替。
    public func newEpisodes(in libraryID: String, limit: Int = 100) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("\(user)/Items", [
            "ParentId": libraryID, "Recursive": "true", "IncludeItemTypes": "Episode",
            "SortBy": "DateCreated", "SortOrder": "Descending", "Limit": "\(limit)",
            "Fields": "DateCreated,UserDataLastPlayedDate,RunTimeTicks", "ImageTypeLimit": "1",
            "EnableUserData": "true", "EnableImageTypes": "Primary,Backdrop,Thumb",
        ])
        return page.items
    }

    /// 观看记录包含已看完的作品；不改变继续观看与下一集的请求和顺序。
    public func watchHistory(limit: Int = 120) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("\(user)/Items", [
            "Recursive": "true", "IncludeItemTypes": "Movie,Episode",
            "SortBy": "DatePlayed", "SortOrder": "Descending", "Limit": "\(limit)",
            "Fields": Self.listFields, "EnableUserData": "true", "ImageTypeLimit": "1",
            "EnableImageTypes": "Primary,Backdrop,Thumb",
        ])
        return applyingDiscProgress(to: page.items).filter { $0.userData?.lastPlayedDate != nil }
    }

    /// 已看完的单集不会出现在续播列表里。详情页只查这部剧最近看过的一集。
    public func lastWatchedEpisode(of seriesID: String) async throws -> EmbyItem? {
        let page: ItemsPage = try await transport.get("\(user)/Items", [
            "ParentId": seriesID, "Recursive": "true", "IncludeItemTypes": "Episode",
            "SortBy": "DatePlayed", "SortOrder": "Descending", "Limit": "1",
            "Fields": "UserDataLastPlayedDate,RunTimeTicks", "EnableUserData": "true", "EnableImages": "false",
        ])
        return applyingDiscProgress(to: page.items).first {
            $0.kind == .episode && $0.seriesId == seriesID &&
                ($0.userData?.lastPlayedDate != nil || $0.resumePositionSeconds != nil || $0.isPlayed)
        }
    }

    public func search(_ term: String, limit: Int = 40) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("\(user)/Items", [
            "SearchTerm": term, "Recursive": "true", "IncludeItemTypes": "Movie,Series",
            "Limit": "\(limit)", "Fields": Self.listFields, "EnableUserData": "true", "ImageTypeLimit": "1",
        ])
        return applyingDiscProgress(to: page.items)
    }

    public func item(_ id: String) async throws -> EmbyItem {
        let item: EmbyItem = try await transport.get("\(user)/Items/\(id)", [
            "Fields": "MediaSources,MediaStreams,Overview,Genres,ProviderIds,RunTimeTicks,UserDataLastPlayedDate",
        ])
        return discProgress[id]?.applying(to: item) ?? item
    }

    public func seasons(of seriesID: String) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("Shows/\(seriesID)/Seasons", [
            "UserId": account.userID, "Fields": "PrimaryImageAspectRatio", "EnableUserData": "true",
        ])
        return page.items
    }

    public func episodes(of seriesID: String, season seasonID: String?) async throws -> [EmbyItem] {
        let page: ItemsPage = try await transport.get("Shows/\(seriesID)/Episodes", [
            "UserId": account.userID, "SeasonId": seasonID, "Fields": "Overview,PrimaryImageAspectRatio,RunTimeTicks,UserDataLastPlayedDate",
            "EnableUserData": "true", "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Thumb",
        ])
        return applyingDiscProgress(to: page.items)
    }

    /// 只在季末查询。跳过特别篇和空季，网络错误不能当成空季继续往后跳。
    public func nextSeason(after item: EmbyItem) async throws -> [EmbyItem] {
        guard item.kind == .episode, let series = item.seriesId, item.parentIndexNumber != 0 else { return [] }
        let seasons = try await seasons(of: series)
        guard let current = item.parentIndexNumber ?? seasons.first(where: { $0.id == item.seasonId })?.indexNumber,
              current > 0 else { return [] }
        let later = seasons.filter { ($0.indexNumber ?? 0) > current && $0.id != item.seasonId }
            .sorted { ($0.indexNumber ?? 0) < ($1.indexNumber ?? 0) }
        for season in later {
            try Task.checkCancellation()
            let rows = try await episodes(of: series, season: season.id).filter {
                $0.kind == .episode && $0.id != item.id
                    && ($0.parentIndexNumber == nil || $0.parentIndexNumber == season.indexNumber)
                    && ($0.seriesId == nil || $0.seriesId == series)
                    && ($0.seasonId == nil || $0.seasonId == season.id)
            }
            if !rows.isEmpty {
                return rows.sorted { ($0.indexNumber ?? .max) < ($1.indexNumber ?? .max) }
            }
        }
        return []
    }

    public func setPlayed(_ played: Bool, itemID: String) async throws {
        if played {
            try await transport.postIgnoringResult("\(user)/PlayedItems/\(itemID)", body: Optional<Empty>.none)
        } else {
            try await transport.delete("\(user)/PlayedItems/\(itemID)")
        }
        clearDiscProgress(itemID)
    }

    // MARK: 图片

    /// 请求图片时的认证头。多数服务器的图片接口是公开的，但也有要求令牌的，统一带上。
    public var imageHTTPHeaders: [String: String] { authenticationHeaders }

    private var authenticationHeaders: [String: String] {
        guard let token = transport.token else { return [:] }
        return ["X-Emby-Token": token, "X-Emby-Authorization": transport.identity.authorizationHeader(token: token)]
    }

    /// 图片地址。剧集单集没有横图时会回退到所属剧的背景图。
    public func imageURL(for item: EmbyItem, type: ImageType, maxWidth: Int) -> URL? {
        typealias Target = (id: String, tag: String, path: String)
        func target(_ id: String?, _ tag: String?, _ path: String) -> Target? {
            guard let id, let tag else { return nil }
            return (id, tag, path)
        }
        let primary = target(item.id, item.imageTag(.primary), "Primary")
            ?? target(item.seriesId, item.seriesPrimaryImageTag, "Primary")
        let backdrop = target(item.id, item.backdropImageTags?.first, "Backdrop/0")
            ?? target(item.parentBackdropItemId, item.parentBackdropImageTags?.first, "Backdrop/0")
        let resolved: Target? = switch type {
        case .primary: primary
        case .backdrop: backdrop
        case .thumb:
            target(item.id, item.imageTag(.thumb), "Thumb")
                ?? target(item.parentThumbItemId, item.parentThumbImageTag, "Thumb")
                ?? (item.kind == .episode ? primary : nil)
                ?? backdrop
        case .logo:
            target(item.kind == .episode ? item.parentLogoItemId ?? item.seriesId : nil, item.parentLogoImageTag, "Logo")
                ?? target(item.id, item.imageTag(.logo), "Logo")
        }
        guard let resolved else { return nil }
        return transport.url("Items/\(resolved.id)/Images/\(resolved.path)",
                             ["maxWidth": "\(maxWidth)", "tag": resolved.tag, "quality": "90"])
    }

    // MARK: 播放

    public func playbackInfo(itemID: String, startSeconds: Double? = nil, mediaSourceID: String? = nil,
                             audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                             profile: DeviceProfile) async throws -> PlaybackInfoResponse {
        struct Body: Encodable {
            let deviceProfile: DeviceProfile
            let mediaSourceId: String?
            let audioStreamIndex: Int?
            let subtitleStreamIndex: Int?
        }
        return try await transport.post("Items/\(itemID)/PlaybackInfo", [
            "UserId": account.userID, "IsPlayback": "true", "AutoOpenLiveStream": "true",
            "StartTimeTicks": startSeconds.map { "\(Ticks.from(seconds: $0))" },
            "MaxStreamingBitrate": "\(profile.maxStreamingBitrate)",
            "MediaSourceId": mediaSourceID,
            "AudioStreamIndex": audioStreamIndex.map(String.init),
            "SubtitleStreamIndex": subtitleStreamIndex.map(String.init),
        ], body: Body(deviceProfile: profile, mediaSourceId: mediaSourceID, audioStreamIndex: audioStreamIndex,
                      subtitleStreamIndex: subtitleStreamIndex))
    }

    /// 直放原文件时，外挂字幕需要独立注册。优先注册默认轨，保留 ASS/SSA 的样式。
    public func externalSubtitleRequests(itemID: String, source: MediaSourceInfo) -> [(stream: MediaStream, request: URLRequest)] {
        var tracks: [(stream: MediaStream, request: URLRequest)] = []
        for stream in source.subtitleStreams where stream.isExternal == true {
            guard let index = stream.index, index >= 0 else { continue }
            let format: String
            switch stream.codec?.lowercased() {
            case "ass", "ssa": format = "ass"
            case "vtt", "webvtt": format = "vtt"
            case "srt", "subrip": format = "srt"
            default:
                guard stream.isTextSubtitleStream == true else { continue }
                format = "srt"
            }
            let url = transport.url("Videos/\(itemID)/\(source.id)/Subtitles/\(index)/Stream.\(format)")
            var request = URLRequest(url: url)
            request.allHTTPHeaderFields = authenticationHeaders
            request.setValue(transport.identity.userAgent, forHTTPHeaderField: "User-Agent")
            tracks.append((stream, request))
        }
        // 部分服务器只标记单条字幕的默认属性。没有指定时，优先完整对白，保留强制字幕供手选。
        if let preferred = tracks.firstIndex(where: { $0.stream.index == source.defaultSubtitleStreamIndex })
            ?? tracks.firstIndex(where: { $0.stream.isDefault == true })
            ?? tracks.firstIndex(where: { $0.stream.isForced != true }), preferred > 0 {
            tracks.insert(tracks.remove(at: preferred), at: 0)
        }
        return tracks
    }

    /// 下载一条字幕的文本。内嵌和外挂的文本字幕（SRT、ASS、VTT 等）都由服务器统一转成 SRT。
    /// 图形字幕（PGS、VobSub）没有文本，不能用这个接口。
    public func subtitleText(itemID: String, mediaSourceID: String, streamIndex: Int) async throws -> String {
        let url = transport.url("Videos/\(itemID)/\(mediaSourceID)/Subtitles/\(streamIndex)/Stream.srt")
        let data = try await transport.raw(method: "GET", url: url, body: nil)
        return String(decoding: data, as: UTF8.self)
    }

    /// 根据 PlaybackInfo 选出播放地址：能直接播就直接播原文件，否则用服务器给的转码地址。
    public func resolveStream(itemID: String, info: PlaybackInfoResponse, profile: DeviceProfile,
                              mediaSourceID: String? = nil) throws -> ResolvedStream {
        guard let source = info.mediaSources.first(where: { $0.id == mediaSourceID }) ?? info.mediaSources.first else {
            throw EmbyError.noPlayableSource
        }
        if source.supportsDirectPlay ?? false, profile.allowsDirectPlay(container: source.container) {
            let ext = source.container.map { ".\($0.lowercased())" } ?? ""
            let url = transport.url("Videos/\(itemID)/stream\(ext)", [
                "Static": "true", "MediaSourceId": source.id, "PlaySessionId": info.playSessionId,
                "UserId": account.userID, "DeviceId": transport.identity.deviceID, "api_key": account.accessToken,
            ])
            return ResolvedStream(url: url, method: .directPlay, mediaSource: source, playSessionID: info.playSessionId)
        }
        guard let path = source.transcodingUrl,
              var components = URLComponents(string: account.serverURL.absoluteString + (path.hasPrefix("/") ? path : "/" + path))
        else {
            throw EmbyError.serverConversionUnavailable(container: source.container?.uppercased() ?? "当前格式")
        }
        var query = components.queryItems ?? []
        if !query.contains(where: { $0.name.lowercased() == "api_key" }) {
            query.append(URLQueryItem(name: "api_key", value: account.accessToken))
        }
        components.queryItems = query
        guard let url = components.url else { throw EmbyError.noPlayableSource }
        return ResolvedStream(url: url, method: Self.classify(transcodeQuery: query, source: source), mediaSource: source,
                              playSessionID: info.playSessionId)
    }

    /// 播放地址的扩展名。strm 片源的容器是 strm，真实格式要看它指向的路径，比如 xxx.iso。
    static func streamExtension(of source: MediaSourceInfo) -> String? {
        let container = source.container?.lowercased()
        guard container == nil || container == "strm", let path = source.path else { return container }
        let name = path.split(separator: "?").first.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return container }
        let ext = name[name.index(after: dot)...].lowercased()
        return (1...5).contains(ext.count) && ext.allSatisfy { $0.isLetter || $0.isNumber } ? ext : container
    }

    /// 复习只读取原文件，不申请正式播放会话，也不沿用正片的会话编号。
    public func reviewStream(itemID: String, mediaSourceID: String?) async throws -> ResolvedStream {
        let item = try await item(itemID)
        guard item.id == itemID else { throw EmbyError.noPlayableSource }
        var sources = item.mediaSources ?? []
        if sources.isEmpty {
            struct Probe: Encodable { let deviceProfile = DeviceProfile.native }
            let info: PlaybackInfoResponse = try await transport.post("Items/\(itemID)/PlaybackInfo", [
                "UserId": account.userID, "IsPlayback": "false", "AutoOpenLiveStream": "false",
                "MediaSourceId": mediaSourceID,
            ], body: Probe())
            sources = info.mediaSources
        }
        if let mediaSourceID { sources = sources.filter { $0.id == mediaSourceID } }
        let info = PlaybackInfoResponse(mediaSources: sources, playSessionId: nil, errorCode: nil)
        return try resolveOriginalStream(itemID: itemID, info: info)
    }

    /// 原文件直放地址。客户端自己处理容器和解码，不依赖 Emby 的转码或转封装权限。
    public func resolveOriginalStream(itemID: String, info: PlaybackInfoResponse,
                                      mediaSourceID: String? = nil) throws -> ResolvedStream {
        guard let source = info.mediaSources.first(where: { $0.id == mediaSourceID }) ?? info.mediaSources.first else {
            throw EmbyError.noPlayableSource
        }
        let ext = Self.streamExtension(of: source).map { ".\($0)" } ?? ""
        let url = transport.url("Videos/\(itemID)/stream\(ext)", [
            "Static": "true", "MediaSourceId": source.id, "api_key": account.accessToken,
            "UserId": account.userID, "DeviceId": transport.identity.deviceID, "PlaySessionId": info.playSessionId,
        ])
        return ResolvedStream(url: url, method: .directPlay, mediaSource: source, playSessionID: info.playSessionId)
    }

    /// 根据转码原因判断服务器是「只转封装」还是「真正转码」：原因只和容器有关时，视频和音频都是原样复制。
    static func classify(transcodeQuery query: [URLQueryItem], source: MediaSourceInfo) -> PlayMethod {
        let reasons = query.first { $0.name.lowercased() == "transcodereasons" }?.value?
            .split(separator: ",").map(String.init) ?? []
        if reasons.isEmpty { return source.supportsDirectStream == true ? .directStream : .transcode }
        return reasons.allSatisfy { $0.contains("Container") } ? .directStream : .transcode
    }

    public func reportPlaybackStart(_ report: PlaybackReport) async throws {
        try await transport.postIgnoringResult("Sessions/Playing", body: report)
    }

    public func reportPlaybackProgress(_ report: PlaybackReport) async throws {
        try await transport.postIgnoringResult("Sessions/Playing/Progress", body: report)
    }

    public func reportPlaybackStopped(_ report: PlaybackReport) async throws {
        try await transport.postIgnoringResult("Sessions/Playing/Stopped", body: report)
        try await repairDiscProgressIfNeeded(report)
    }

    /// 停止服务器端的转码进程，切换或关闭播放时调用，避免服务器空转。
    public func stopEncoding(playSessionID: String) async throws {
        try await transport.delete("Videos/ActiveEncodings", [
            "DeviceId": transport.identity.deviceID, "PlaySessionId": playSessionID,
        ])
    }
}

/// validate() 只关心请求是否成功，用一个最宽松的类型接住返回值。
private struct EmbyItemLike: Decodable {}
