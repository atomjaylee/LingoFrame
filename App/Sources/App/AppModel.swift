import AppKit
import DesignSystem
import LearningCore
import MediaServerKit
import Observation
import PlaybackKit
import SwiftUI
import TMDBKit
import Workspace

/// 一个已添加的 Emby 服务器：账号、客户端、在线状态、媒体库，以及用来和 TMDB 对号的片目。
@MainActor
@Observable
final class ServerConnection: Identifiable {
    let account: EmbyAccount
    let client: EmbyClient
    @ObservationIgnored private let libraryStore: LibraryStore
    private(set) var state: StatusDot.State = .idle
    private(set) var libraries: [EmbyItem] = []
    private(set) var inventory = ServerInventory()
    var catalog: [EmbyItem] { inventory.catalog }
    private(set) var isRefreshing = false
    private(set) var errorMessage: String?
    private(set) var loginExpired = false
    private(set) var lastRefreshed: Date?

    nonisolated var id: String { Self.id(for: account) }
    nonisolated static func id(for account: EmbyAccount) -> String { "\(account.userID)@\(account.serverURL.absoluteString)" }

    var name: String { account.serverName ?? account.serverURL.host() ?? "Emby" }
    var movieCount: Int { catalog.filter { $0.kind == .movie }.count }
    var seriesCount: Int { catalog.filter { $0.kind == .series }.count }

    init(account: EmbyAccount, identity: ClientIdentity, libraryStore: LibraryStore) {
        self.account = account
        client = EmbyClient(account: account, identity: identity)
        self.libraryStore = libraryStore
        libraries = libraryStore.cachedLibraries(serverID: Self.id(for: account))
        ImagePipeline.shared.setHeaders(client.imageHTTPHeaders, forServer: account.serverURL)
    }

    /// 检查令牌、读取媒体库和片目。令牌失效时返回 false，由调用方决定是否移除账号。
    @discardableResult
    func refresh() async -> Bool {
        guard !isRefreshing else { return true }
        isRefreshing = true
        loginExpired = false
        defer { isRefreshing = false }
        if state != .online { state = .idle }
        do {
            try await client.validate()
            let views = try await client.views().filter { ["movies", "tvshows", "mixed", nil].contains($0.collectionType) }
            // 片目可能要读很久，媒体库列表拿到就先更新，不让货架等它。
            if views != libraries {
                libraries = views
                libraryStore.saveLibraries(views, serverID: id)
            }
            // 片目在后台读取。先让已连通的服务器可以搜索和进入单库。
            state = .online
            errorMessage = nil
            let loaded = await ServerInventory.read(serverID: id, client: client, libraries: views, previous: inventory)
            guard !Task.isCancelled else { return true }
            inventory = loaded
            lastRefreshed = .now
            return true
        } catch EmbyError.unauthorized {
            state = .offline
            loginExpired = true
            errorMessage = "登录已过期，请重新登录此账号"
            return false
        } catch {
            state = .offline
            errorMessage = error.localizedDescription
            return true
        }
    }
}

@MainActor
@Observable
final class AppModel {
    let identity: ClientIdentity
    /// 全 App 唯一的播放内核；窗口切换和换片不重建原生显示管线。
    let playbackEngine = try! NativePlayerEngine()
    let themeStore = ThemeStore()
    let layoutStore: LayoutStore
    let panels = PanelRegistry()
    let recommendations = RecommendationStore()
    let study: StudyLibrary
    let libraryStore = LibraryStore()
    /// 快捷键表：学习层的默认绑定 + 播放器专用绑定。以后用户自定义的绑定追加在最后。
    let bindings = Bindings.defaults.overlaid(with: PlayerCommands.extraBindings)

    private(set) var servers: [ServerConnection] = []
    private(set) var tmdb: TMDBClient?
    var tmdbConfig: TMDBConfig {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(tmdbConfig), forKey: "tmdb.config")
            rebuildTMDB()
        }
    }
    /// 最近激活的播放会话，独立窗口里的面板通过它拿到播放数据。
    var activeSession: PlaybackSession?
    /// 单播放窗口当前要加载的请求；新请求复用同一个窗口和同一个播放内核。
    var playRequest: PlayRequest?
    var playRequestRevision: UInt64 = 0
    /// 每次停止上报送达后递增；首页、资源库和详情页把它放进加载任务的 id，关掉播放器回来就是最新进度。
    private(set) var watchProgressRevision: UInt64 = 0
    @ObservationIgnored private var preparedPlayback: PreparedPlayback?
    @ObservationIgnored private let history = ResumeHistory()
    @ObservationIgnored private var historyOpening: Task<Void, Never>?
    @ObservationIgnored private var preparationGeneration: UInt64 = 0

    @ObservationIgnored private let accountStore: AccountStore
    @ObservationIgnored private let tmdbSecret: any SecretStore
    @ObservationIgnored private let defaultTMDBSecret: FileSecretStore
    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ELEnglish", isDirectory: true)
        study = StudyLibrary(file: support.appendingPathComponent("Learning/study.json"))
        layoutStore = LayoutStore(directory: support.appendingPathComponent("Layouts", isDirectory: true))

        let defaults = UserDefaults.standard
        let deviceID = defaults.string(forKey: "device.id") ?? {
            let id = UUID().uuidString
            defaults.set(id, forKey: "device.id")
            return id
        }()
        identity = ClientIdentity(appName: "Pixon", appVersion: Self.appVersion,
                                  deviceName: Host.current().localizedName ?? "Mac", deviceID: deviceID)

        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        let stores = CredentialStoragePolicy.stores(in: support, isDebugBuild: isDebugBuild,
                                                     localOnly: defaults.bool(forKey: "credentials.localOnly"))
        accountStore = stores.accounts
        tmdbSecret = stores.tmdb

        defaultTMDBSecret = FileSecretStore(url: support.appendingPathComponent("tmdb-default.txt"))
        tmdbConfig = defaults.data(forKey: "tmdb.config").flatMap { try? JSONDecoder().decode(TMDBConfig.self, from: $0) } ?? .default
        servers = accountStore.load().map { ServerConnection(account: $0, identity: identity, libraryStore: libraryStore) }
        rebuildTMDB()

        PlayerPanels.register(in: panels)
        PlaybackSession.restoreAudio(of: playbackEngine)
        #if DEBUG
        DebugTools.install()
        #endif
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [layoutStore, study] _ in
            MainActor.assumeIsolated {
                layoutStore.flush()
                study.flush()
            }
        }
        NotificationCenter.default.addObserver(forName: PlaybackSession.watchProgressDidChange, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchProgressRevision &+= 1 }
        }
    }

    // MARK: 外观

    /// 按设置统一 App 的外观。SwiftUI 的 preferredColorScheme 在多窗口下不总能生效，所以在 AppKit 层也设置一次。
    func applyAppearance() {
        switch themeStore.appearance {
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .system: NSApp.appearance = nil
        }
    }

    // MARK: 资源库（Emby 服务器）

    var connector: EmbyConnector { EmbyConnector(identity: identity) }

    func server(_ id: String?) -> ServerConnection? {
        guard let id else { return nil }
        return servers.first { $0.id == id }
    }

    private func beginPreparation() -> UInt64 {
        preparationGeneration &+= 1
        historyOpening?.cancel()
        historyOpening = nil
        preparedPlayback?.openingTask?.cancel()
        preparedPlayback = nil
        return preparationGeneration
    }

    /// 首页和资源库共用最近几项的片头，播放时停止其余预读。
    func prepareHistory(_ items: [(serverID: String, item: EmbyItem)]) async {
        guard activeSession == nil, !items.isEmpty, !Task.isCancelled else { return }
        let generation = beginPreparation()
        for (serverID, item) in items.prefix(ResumeHistory.limit) {
            guard generation == preparationGeneration, activeSession == nil, !Task.isCancelled else { return }
            guard let client = server(serverID)?.client.forPreloading() else { continue }
            var entry: PreparedPlayback
            if let hit = history.entry(serverID: serverID, itemID: item.id), hit.startAt == item.resumePositionSeconds {
                entry = hit
            } else {
                guard let loaded = try? await PreparedPlayback.fetch(client, serverID: serverID, itemID: item.id) else { continue }
                guard generation == preparationGeneration, activeSession == nil, !Task.isCancelled else { return }
                entry = loaded
                history.store(entry)
            }
            let url = entry.stream.url
            guard !entry.stream.isDisc, !NativePlayerEngine.isPrewarmed(url: url) else { continue }
            // 上一项读片头时就能查下一项的播放信息，视频数据仍逐个下载。
            await historyOpening?.value
            guard generation == preparationGeneration, activeSession == nil, !Task.isCancelled else { return }
            let task = Task.detached(priority: .utility) {
                await NativePlayerEngine.prewarmResume(url: url, httpHeaders: client.playbackHTTPHeaders)
            }
            historyOpening = task
            entry.openingTask = task
            history.store(entry)
        }
    }

    func preparePlayback(serverID: String, itemID: String) async {
        guard activeSession == nil, let client = server(serverID)?.client.forPreloading() else { return }
        let generation = beginPreparation()
        guard let entry = try? await PreparedPlayback.fetch(client, serverID: serverID, itemID: itemID),
              !Task.isCancelled, generation == preparationGeneration, activeSession == nil else { return }
        preparedPlayback = entry
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, generation == self.preparationGeneration, self.activeSession == nil else { return }
            await PlaybackSession.prefetchSubtitles(client: client, itemID: itemID, source: entry.stream.mediaSource)
        }
        preparedPlayback?.openingTask = Task.detached(priority: .userInitiated) {
            // 续播用不到大段片头，只取索引和开头。
            if (entry.startAt ?? 0) > 0, !entry.stream.isDisc {
                await NativePlayerEngine.prewarmResume(url: entry.stream.url, httpHeaders: client.playbackHTTPHeaders)
            } else {
                await NativePlayerEngine.prewarmOpening(url: entry.stream.url, httpHeaders: client.playbackHTTPHeaders)
            }
        }
    }

    func takePreparedPlayback(serverID: String, itemID: String) -> PreparedPlayback? {
        guard var preparedPlayback else { return nil }
        guard preparedPlayback.isFresh, preparedPlayback.serverID == serverID,
              preparedPlayback.item.id == itemID else {
            preparedPlayback.openingTask?.cancel()
            self.preparedPlayback = nil
            return nil
        }
        preparedPlayback.isPrewarmed = NativePlayerEngine.isPrewarmed(url: preparedPlayback.stream.url)
        // 片头还在传输时，先让内核接管已经收到的部分。
        if preparedPlayback.isPrewarmed && !preparedPlayback.stream.isDisc { preparedPlayback.openingTask?.cancel() }
        self.preparedPlayback = nil
        return preparedPlayback
    }

    func showPlayer(_ request: PlayRequest, using _: OpenWindowAction) {
        if case .emby(let serverID, let itemID, true) = request,
           activeSession?.isWatching(serverID: serverID, itemID: itemID) == true {
            PlayerWindowController.shared.show(model: self)
            return
        }
        // 详情页预热请求可能还在网络途中；先失效，避免它回来后覆盖用户刚点开的集数。
        preparationGeneration &+= 1
        let recent = history.take(request)
        if historyOpening != recent?.openingTask { historyOpening?.cancel() }
        historyOpening = nil
        if let resource = request.resource, preparedPlayback?.serverID == resource.serverID,
           preparedPlayback?.item.id == resource.itemID {
            // 匹配的预热由播放窗口接管。
        } else {
            preparedPlayback?.openingTask?.cancel()
            preparedPlayback = recent
        }
        playRequest = request
        playRequestRevision &+= 1
        PlayerWindowController.shared.show(model: self)
    }

    /// 启动时刷新所有服务器，并把片目和 TMDB 对上号。
    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for server in servers { group.addTask { await server.refresh() } }
        }
    }

    func addServer(_ account: EmbyAccount) {
        let connection = ServerConnection(account: account, identity: identity, libraryStore: libraryStore)
        if let index = servers.firstIndex(where: { $0.id == connection.id }) {
            servers[index] = connection
        } else {
            servers.append(connection)
        }
        persistAccounts()
        // 登录成功即显示侧栏入口，大库刷新无需阻塞表单。
        Task { await connection.refresh() }
    }

    func removeServer(_ id: String) {
        if let server = server(id) { ImagePipeline.shared.setHeaders(nil, forServer: server.account.serverURL) }
        servers.removeAll { $0.id == id }
        persistAccounts()
        Task { await libraryStore.removeServer(id) }
    }

    private func persistAccounts() {
        try? accountStore.save(servers.map(\.account))
    }

    /// 资源库里有没有这部作品（按 TMDB 编号对号）。
    func match(_ ref: TMDBRef) -> LibraryMatch? {
        for server in servers {
            if let item = server.inventory.item(matching: ref) {
                return LibraryMatch(serverID: server.id, item: item)
            }
        }
        return nil
    }

    // MARK: TMDB

    private var useCustomTMDBToken = UserDefaults.standard.bool(forKey: "tmdb.useCustomToken") {
        didSet { UserDefaults.standard.set(useCustomTMDBToken, forKey: "tmdb.useCustomToken") }
    }

    // 有本机默认密钥时，启动无需先解锁旧密钥。自定义代理只能使用手动配置的密钥。
    private var defaultTMDBToken: String? {
        guard !useCustomTMDBToken, tmdbConfig.apiBase == TMDBConfig.default.apiBase,
              let data = defaultTMDBSecret.read(),
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }

    var tmdbToken: String {
        get {
            if let defaultTMDBToken { return defaultTMDBToken }
            return tmdbSecret.read().flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { tmdbSecret.delete() } else { try? tmdbSecret.write(Data(trimmed.utf8)) }
            useCustomTMDBToken = !trimmed.isEmpty
            rebuildTMDB()
        }
    }

    /// 是否正在使用手动保存的密钥。
    var hasCustomTMDBToken: Bool {
        defaultTMDBToken == nil && !tmdbToken.isEmpty
    }

    private func rebuildTMDB() {
        let token = tmdbToken
        tmdb = token.isEmpty ? nil : TMDBClient(token: token, config: tmdbConfig)
        recommendations.reset()
    }
}
