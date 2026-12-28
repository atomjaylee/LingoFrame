import Foundation
import Testing
@testable import MediaServerKit

private let identity = ClientIdentity(appName: "ELEnglish", appVersion: "0.1.0", deviceName: "Test Mac", deviceID: "dev-1")

private func account(host: String) -> EmbyAccount {
    EmbyAccount(serverURL: URL(string: "http://\(host):8096")!, serverID: "s1", serverName: "Home",
                userID: "u1", userName: "atom", accessToken: "secret-token")
}

@Test func completedEpisodeIgnoresARecordedEndPositionWithoutErasingIt() {
    var item = EmbyItem(id: "episode", name: "Episode", type: "Episode")
    item.runTimeTicks = Ticks.from(seconds: 25)
    item.userData = UserItemData(playbackPositionTicks: Ticks.from(seconds: 23.4), played: true)
    #expect(item.resumePositionSeconds == nil)
    #expect(item.userData?.playbackPositionTicks == Ticks.from(seconds: 23.4))
    item.userData?.played = false
    #expect(item.resumePositionSeconds == 23.4)
    item.userData?.played = nil
    #expect(item.resumePositionSeconds == 23.4)
}

@Test func searchRequestsMoviesAndSeriesWithoutEpisodes() async throws {
    let session = StubProtocol.session(host: "search-types.test") { request, _ in
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "SearchTerm" }?.value == "Friends")
        #expect(query.first { $0.name == "IncludeItemTypes" }?.value == "Movie,Series")
        return .json(#"{"Items":[{"Id":"s1","Name":"Friends","Type":"Series"},{"Id":"m1","Name":"Friends Movie","Type":"Movie"}],"TotalRecordCount":2}"#)
    }
    let client = EmbyClient(account: account(host: "search-types.test"), identity: identity, session: session)
    let hits = try await client.search("Friends")
    #expect(hits.map(\.kind) == [.series, .movie])
}

@Test func apiAndSubtitleRequestsUseProductUserAgent() async throws {
    let session = StubProtocol.session(host: "user-agent.test") { request, _ in
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Pixon/0.1.0 (macOS)")
        if request.url!.path.contains("/Subtitles/") { return .json("1\n00:00:00,000 --> 00:00:01,000\nHello\n") }
        return .json(#"{"Items":[],"TotalRecordCount":0}"#)
    }
    let client = EmbyClient(account: account(host: "user-agent.test"), identity: identity, session: session)
    #expect(client.playbackHTTPHeaders == ["User-Agent": "Pixon/0.1.0 (macOS)"])
    _ = try await client.resumeItems()
    _ = try await client.subtitleText(itemID: "e1", mediaSourceID: "ms1", streamIndex: 2)
}

@Test func playbackSubtitlesUseOnlyExternalTextFromSelectedSource() throws {
    let client = EmbyClient(account: account(host: "subtitles.test"), identity: identity)
    let source = try EmbyCoding.decoder.decode(MediaSourceInfo.self, from: Data("""
    {"Id":"ms2","DefaultSubtitleStreamIndex":4,"MediaStreams":[
      {"Type":"Subtitle","Index":1,"Codec":"ass","IsExternal":false},
      {"Type":"Subtitle","Index":2,"Codec":"subrip","IsExternal":true},
      {"Type":"Subtitle","Index":3,"Codec":"pgssub","IsExternal":true,"IsTextSubtitleStream":false},
      {"Type":"Subtitle","Index":4,"Codec":"ASS","Language":"zh-CN","IsExternal":true},
      {"Type":"Subtitle","Codec":"srt","IsExternal":true}
    ]}
    """.utf8))
    let tracks = client.externalSubtitleRequests(itemID: "e1", source: source)
    #expect(tracks.map { $0.stream.index } == [4, 2])
    #expect(tracks.map { $0.request.url?.path } == [
        "/Videos/e1/ms2/Subtitles/4/Stream.ass", "/Videos/e1/ms2/Subtitles/2/Stream.srt"
    ])
    let request = try #require(tracks.first?.request)
    #expect(request.url?.host == "subtitles.test")
    #expect(request.url?.query == nil)
    #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == client.account.accessToken)
    #expect(request.value(forHTTPHeaderField: "User-Agent") == client.playbackHTTPHeaders["User-Agent"])
}

@Test func externalSubtitleFallbackHonorsDefaultAndAvoidsForcedOnlyTrack() throws {
    let client = EmbyClient(account: account(host: "subtitles.test"), identity: identity)
    var source = try EmbyCoding.decoder.decode(MediaSourceInfo.self, from: Data("""
    {"Id":"ms","DefaultSubtitleStreamIndex":-1,"MediaStreams":[
      {"Type":"Subtitle","Index":2,"Codec":"srt","IsExternal":true,"IsForced":true},
      {"Type":"Subtitle","Index":3,"Codec":"srt","IsExternal":true},
      {"Type":"Subtitle","Index":4,"Codec":"ass","IsExternal":true,"IsDefault":true}
    ]}
    """.utf8))
    #expect(client.externalSubtitleRequests(itemID: "e1", source: source).first?.stream.index == 4)
    source.mediaStreams?.removeLast()
    #expect(client.externalSubtitleRequests(itemID: "e1", source: source).first?.stream.index == 3)
    source.defaultSubtitleStreamIndex = 2
    #expect(client.externalSubtitleRequests(itemID: "e1", source: source).first?.stream.index == 2)
}

@Test func preloadingPrefixesUserAgentWithoutChangingPlaybackIdentity() async throws {
    let session = StubProtocol.session(host: "preloading.test") { request, _ in
        let preloading = request.url!.path.contains("/pre/")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == (preloading ? "pre" : "") + "Pixon/0.1.0 (macOS)")
        let auth = request.value(forHTTPHeaderField: "X-Emby-Authorization")
        #expect(auth?.contains(#"Client="ELEnglish""#) == true)
        #expect(auth?.contains(#"DeviceId="dev-1""#) == true)
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "secret-token")
        if request.url!.path.contains("/Subtitles/") { return .json("1\n00:00:00,000 --> 00:00:01,000\nHello\n") }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "UserId" }?.value == "u1")
        return .json(#"{"MediaSources":[{"Id":"ms1","Container":"mp4"}],"PlaySessionId":"ps1"}"#)
    }
    let client = EmbyClient(account: account(host: "preloading.test"), identity: identity, session: session)
    let preloading = client.forPreloading()
    #expect(preloading.playbackHTTPHeaders == ["User-Agent": "Pixon/0.1.0 (macOS)"])
    #expect(preloading.forPreloading().playbackHTTPHeaders == preloading.playbackHTTPHeaders)
    _ = try await preloading.playbackInfo(itemID: "pre", profile: .native)
    _ = try await preloading.subtitleText(itemID: "pre", mediaSourceID: "ms1", streamIndex: 2)
    let info = try await client.playbackInfo(itemID: "normal", profile: .native)
    #expect(client.playbackHTTPHeaders == ["User-Agent": "Pixon/0.1.0 (macOS)"])
    #expect(try preloading.resolveOriginalStream(itemID: "i1", info: info).url
        == client.resolveOriginalStream(itemID: "i1", info: info).url)
}

@Test func authorizationHeaderKeepsFieldsAfterUnicodeDeviceName() {
    let unicodeIdentity = ClientIdentity(appName: "ELEnglish", appVersion: "0.1.0",
                                         deviceName: "atom’s Mac Pro", deviceID: "dev-1")
    let header = unicodeIdentity.authorizationHeader(token: nil)
    #expect(header.contains(#"Device="atoms Mac Pro""#))
    #expect(header.contains(#"Version="0.1.0""#))
    #expect(header.unicodeScalars.allSatisfy { $0.isASCII })
}

@Test func normalizesAddresses() throws {
    #expect(try EmbyConnector.normalize(" 192.168.1.5:8096/ ").absoluteString == "http://192.168.1.5:8096")
    #expect(try EmbyConnector.normalize("https://emby.example.com/").absoluteString == "https://emby.example.com")
    #expect(throws: EmbyError.invalidAddress) { try EmbyConnector.normalize("") }
    #expect(throws: EmbyError.invalidAddress) { try EmbyConnector.normalize("ftp://x") }
}

@Test func probeFallsBackToEmbyPrefix() async throws {
    let session = StubProtocol.session(host: "probe.test") { request, _ in
        request.url!.path == "/emby/System/Info/Public"
            ? .json(#"{"ServerName":"Home","Version":"4.8.10.0","Id":"abc"}"#)
            : .json("Not found", status: 404)
    }
    let (url, info) = try await EmbyConnector(identity: identity, session: session).probe("probe.test")
    #expect(url.absoluteString == "http://probe.test/emby")
    #expect(info.serverName == "Home")
    #expect(info.version == "4.8.10.0")
}

@Test func probeRejectsNonEmbyServers() async {
    let session = StubProtocol.session(host: "nginx.test") { _, _ in .json("<html></html>", status: 200) }
    await #expect(throws: EmbyError.notAnEmbyServer) {
        try await EmbyConnector(identity: identity, session: session).probe("nginx.test")
    }
}

@Test(arguments: [429, 503])
func probeKeepsTemporaryFailuresWhenFallbackPathIsMissing(_ status: Int) async {
    let host = "busy-\(status).test"
    let session = StubProtocol.session(host: host) { request, _ in
        request.url!.path.hasPrefix("/emby/")
            ? .json("Not found", status: 404)
            : .json("<html>Temporary failure</html>", status: status)
    }
    await #expect(throws: EmbyError.http(status: status, message: "服务暂时不可用，请稍后重试")) {
        try await EmbyConnector(identity: identity, session: session).probe(host)
    }
}

@Test func loginSendsCredentialsAndHeaders() async throws {
    let session = StubProtocol.session(host: "login.test") { request, body in
        guard request.url!.path == "/Users/AuthenticateByName", request.httpMethod == "POST",
              let auth = request.value(forHTTPHeaderField: "X-Emby-Authorization"),
              auth.contains(#"DeviceId="dev-1""#), auth.contains(#"Version="0.1.0""#), !auth.contains("Token="),
              let json = body.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: String] }),
              json == ["Username": "atom", "Pw": "pw"]
        else { return .json("bad request", status: 400) }
        return .json(#"{"User":{"Id":"u1","Name":"atom"},"AccessToken":"tok","ServerId":"s1"}"#)
    }
    let account = try await EmbyConnector(identity: identity, session: session)
        .login(serverURL: URL(string: "http://login.test")!, info: ServerInfo(serverName: "Home"), username: "atom", password: "pw")
    #expect(account.userID == "u1")
    #expect(account.accessToken == "tok")
    #expect(account.serverName == "Home")
}

@Test func wrongPasswordIsUnauthorized() async {
    let session = StubProtocol.session(host: "deny.test") { _, _ in .json("", status: 401) }
    await #expect(throws: EmbyError.unauthorized) {
        try await EmbyConnector(identity: identity, session: session)
            .login(serverURL: URL(string: "http://deny.test")!, info: ServerInfo(), username: "a", password: "b")
    }
}

@Test func decodesItemsAndBuildsImageURLs() async throws {
    let session = StubProtocol.session(host: "items.test") { request, _ in
        guard request.value(forHTTPHeaderField: "X-Emby-Token") == "secret-token",
              request.url!.path == "/Users/u1/Items/Resume" else { return .json("", status: 404) }
        let fields = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "Fields" }?.value ?? ""
        #expect(fields.split(separator: ",").contains("UserDataLastPlayedDate"))
        return .json("""
        {"Items":[{"Id":"e1","Name":"Pilot","Type":"Episode","SeriesId":"s9","SeriesName":"Friends",
          "IndexNumber":1,"ParentIndexNumber":1,"RunTimeTicks":13200000000,
          "ImageTags":{"Primary":"p1"},"ParentBackdropItemId":"s9","ParentBackdropImageTags":["b9"],
          "UserData":{"PlaybackPositionTicks":6600000000,"Played":false,"LastPlayedDate":"2026-11-03T06:00:00.0000000Z"},"UnknownField":123}],
         "TotalRecordCount":1}
        """)
    }
    let client = EmbyClient(account: account(host: "items.test"), identity: identity, session: session)
    let items = try await client.resumeItems()
    let e = try #require(items.first)
    #expect(e.kind == .episode)
    #expect(e.episodeCode == "S01E01")
    #expect(e.progress == 0.5)
    #expect(e.resumePositionSeconds == 660)
    #expect(e.userData?.lastPlayedDate == "2026-11-03T06:00:00.0000000Z")

    let primary = try #require(client.imageURL(for: e, type: .primary, maxWidth: 300))
    #expect(primary.path == "/Items/e1/Images/Primary")
    #expect(primary.query?.contains("tag=p1") == true)
    #expect(primary.query?.contains("api_key") == false)
    let backdrop = try #require(client.imageURL(for: e, type: .backdrop, maxWidth: 1280))
    #expect(backdrop.path == "/Items/s9/Images/Backdrop/0")
}

@Test func playbackLogosPreferTheSeriesAndNeverSubstituteAPoster() throws {
    let client = EmbyClient(account: account(host: "artwork.test"), identity: identity)
    let data = Data(#"{"Id":"episode","Type":"Episode","SeriesId":"series","ParentLogoItemId":"parent","ParentLogoImageTag":"brand","ImageTags":{"Logo":"own"}}"#.utf8)
    var item = try EmbyCoding.decoder.decode(EmbyItem.self, from: data)
    let logo = try #require(client.imageURL(for: item, type: .logo, maxWidth: 240))
    #expect(logo.path == "/Items/parent/Images/Logo")
    #expect(logo.query?.contains("tag=brand") == true)
    item.parentLogoItemId = nil
    #expect(client.imageURL(for: item, type: .logo, maxWidth: 240)?.path == "/Items/series/Images/Logo")
    item.parentLogoImageTag = nil
    #expect(client.imageURL(for: item, type: .logo, maxWidth: 240)?.path == "/Items/episode/Images/Logo")
    item.imageTags = ["Primary": "poster"]
    #expect(client.imageURL(for: item, type: .logo, maxWidth: 240) == nil)
    var movie = EmbyItem(id: "movie", name: nil, type: "Movie")
    movie.imageTags = ["logo": "movie-brand"]
    #expect(client.imageURL(for: movie, type: .logo, maxWidth: 240)?.path == "/Items/movie/Images/Logo")
}

@Test func resolvesOriginalFilesForNativePlayer() throws {
    let client = EmbyClient(account: account(host: "play.test"), identity: identity)
    let mp4 = PlaybackInfoResponse(mediaSources: [MediaSourceInfo(id: "ms1", container: "mp4", supportsDirectPlay: true)],
                                   playSessionId: "ps1")
    let direct = try client.resolveStream(itemID: "i1", info: mp4, profile: .native)
    #expect(direct.method == .directPlay)
    #expect(direct.url.path == "/Videos/i1/stream.mp4")
    let query = Set(direct.url.query!.split(separator: "&").map(String.init))
    #expect(query.isSuperset(of: ["Static=true", "MediaSourceId=ms1", "PlaySessionId=ps1", "api_key=secret-token"]))

    let mkv = PlaybackInfoResponse(mediaSources: [MediaSourceInfo(
        id: "ms2", container: "mkv", supportsDirectPlay: true, supportsDirectStream: true,
        transcodingUrl: "/videos/i2/master.m3u8?MediaSourceId=ms2&VideoCodec=h264&TranscodeReasons=ContainerNotSupported")],
                                   playSessionId: "ps2")
    let directMKV = try client.resolveStream(itemID: "i2", info: mkv, profile: .native)
    #expect(directMKV.method == .directPlay)
    #expect(directMKV.url.path == "/Videos/i2/stream.mkv")

    let original = try client.resolveOriginalStream(itemID: "i2", info: mkv)
    #expect(original.method == .directPlay)
    #expect(original.url.path == "/Videos/i2/stream.mkv")
    #expect(original.url.query?.contains("api_key=secret-token") == true)

    let reasons = [URLQueryItem(name: "TranscodeReasons", value: "ContainerNotSupported,VideoCodecNotSupported")]
    #expect(EmbyClient.classify(transcodeQuery: reasons, source: mkv.mediaSources[0]) == .transcode)

    #expect(throws: EmbyError.noPlayableSource) {
        try client.resolveStream(itemID: "x", info: PlaybackInfoResponse(mediaSources: []), profile: .native)
    }

    let conversionDisabled = PlaybackInfoResponse(mediaSources: [MediaSourceInfo(
        id: "ms3", container: "mkv", supportsDirectPlay: true, supportsDirectStream: true,
        supportsTranscoding: false)], playSessionId: "ps3")
    let directWithoutServerConversion = try client.resolveStream(itemID: "i3", info: conversionDisabled, profile: .native)
    #expect(directWithoutServerConversion.method == .directPlay)
}

@Test func videoURLsCarryPlaybackIdentity() throws {
    let client = EmbyClient(account: account(host: "play.test"), identity: identity)
    let source = MediaSourceInfo(id: "ms1", container: "mp4", supportsDirectPlay: true)
    let info = PlaybackInfoResponse(mediaSources: [source], playSessionId: "ps1")
    let streams = [
        try client.resolveOriginalStream(itemID: "i1", info: info),
        try client.resolveStream(itemID: "i1", info: info, profile: .native),
    ]
    for stream in streams {
        let query = try #require(URLComponents(url: stream.url, resolvingAgainstBaseURL: false)?.queryItems)
        for (name, value) in ["UserId": "u1", "DeviceId": "dev-1", "PlaySessionId": "ps1",
                              "MediaSourceId": "ms1", "api_key": "secret-token", "Static": "true"] {
            #expect(query.filter { $0.name == name }.map(\.value) == [value])
        }
    }

    let withoutSession = try client.resolveOriginalStream(itemID: "i1", info: PlaybackInfoResponse(mediaSources: [source]))
    let query = try #require(URLComponents(url: withoutSession.url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(query.first { $0.name == "UserId" }?.value == "u1")
    #expect(query.first { $0.name == "DeviceId" }?.value == "dev-1")
    #expect(!query.contains { $0.name == "PlaySessionId" })
}

@Test func reportsUsePascalCase() async throws {
    let session = StubProtocol.session(host: "report.test") { request, body in
        guard request.url!.path == "/Sessions/Playing/Progress",
              let json = body.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
              json["ItemId"] as? String == "i1", json["PositionTicks"] as? Int == 125_000_000,
              json["PlayMethod"] as? String == "DirectPlay", json["IsPaused"] as? Bool == true
        else { return .json("bad", status: 400) }
        return Response(status: 204, body: Data())
    }
    let client = EmbyClient(account: account(host: "report.test"), identity: identity, session: session)
    try await client.reportPlaybackProgress(PlaybackReport(
        itemId: "i1", mediaSourceId: "ms1", playSessionId: "ps1", positionSeconds: 12.5, isPaused: true,
        playMethod: .directPlay, eventName: "pause"))
}

private typealias Response = StubProtocol.Response

@Test func directVideoOnlyForHighBitrateSDRFiles() throws {
    let client = EmbyClient(account: account(host: "play.test"), identity: identity)
    func eligible(_ ext: String, _ video: MediaStream?, audio: MediaStream? = nil, bitrate: Int? = 34_000_000) throws -> Bool {
        let source = MediaSourceInfo(id: "file", container: ext, bitrate: bitrate, mediaStreams: [video, audio].compactMap { $0 })
        let info = PlaybackInfoResponse(mediaSources: [source])
        return try client.resolveOriginalStream(itemID: "movie", info: info).prefersDirectVideo
    }
    let avc = MediaStream(type: "Video", codec: "H264", bitDepth: 8, videoRange: "SDR")
    let hevc = MediaStream(type: "Video", codec: "hevc", videoRange: "SDR")
    #expect(try eligible("MKV", avc))
    #expect(try eligible("mp4", hevc))
    #expect(try eligible("mkv", MediaStream(type: "Video", codec: "hevc", width: 1920, height: 1080, videoRange: "SDR")))
    #expect(try !eligible("mkv", MediaStream(type: "Video", codec: "hevc", width: 3840, height: 1634,
                                            averageFrameRate: 60, videoRange: "SDR")))
    #expect(try !eligible("mp4", MediaStream(type: "Video", codec: "h264", width: 3840, height: 2160, videoRange: "SDR")))
    #expect(try !eligible("mkv", avc, bitrate: nil))
    #expect(try !eligible("mp4", hevc, bitrate: 16 * 1024 * 1024))
    #expect(try eligible("mkv", avc, bitrate: 16 * 1024 * 1024 + 1))
    #expect(try !eligible("iso", avc))
    #expect(try !eligible("m3u8", avc))
    #expect(try !eligible("mkv", nil))
    #expect(try !eligible("mkv", MediaStream(type: "Video", codec: "hevc")))
    #expect(try !eligible("mkv", MediaStream(type: "Video", codec: "hevc", videoRange: "SDR", dvProfile: 5)))
    #expect(try !eligible("mp4", MediaStream(type: "Video", codec: "hevc", videoRange: "HDR10")))
    #expect(try !eligible("mkv", MediaStream(type: "Video", codec: "av1", videoRange: "SDR")))
    #expect(try !eligible("mkv", avc, audio: MediaStream(type: "Audio", profile: "Dolby Atmos")))
}

@Test func summarizesDolbyVisionAndAtmos() throws {
    let data = Data("""
    {"Id":"ms","Container":"mkv","DefaultAudioStreamIndex":1,"MediaStreams":[
      {"Type":"Video","Index":0,"Codec":"hevc","Width":3840,"Height":2160,"VideoRange":"HDR 10",
       "ExtendedVideoType":"DolbyVision","ExtendedVideoSubType":"DoviProfile81"},
      {"Type":"Audio","Index":1,"Codec":"truehd","Channels":8,"Profile":"Dolby TrueHD + Dolby Atmos"},
      {"Type":"Subtitle","Index":2,"Codec":"subrip","Language":"eng","IsTextSubtitleStream":true}]}
    """.utf8)
    let source = try EmbyCoding.decoder.decode(MediaSourceInfo.self, from: data)
    let s = MediaSummary(source: source)
    #expect(s.resolution == "4K")
    #expect(s.dynamicRange == .dolbyVision(profile: "8.1"))
    #expect(s.isAtmos)
    #expect(s.audio == "TrueHD 7.1")
    #expect(source.subtitleStreams.count == 1)

    var jellyfin = MediaStream(type: "Video", width: 1920, height: 1080)
    jellyfin.dvProfile = 5
    #expect(MediaSummary.dynamicRange(jellyfin) == .dolbyVision(profile: "5"))
    #expect(MediaSummary.dynamicRange(MediaStream(type: "Video", colorTransfer: "smpte2084")) == .hdr10)
}

@Test func accountStoreKeepsSeveralServersPrivately() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/accounts.json")
    let store = AccountStore(secrets: FileSecretStore(url: url))
    #expect(store.load().isEmpty)
    try store.save([account(host: "a"), account(host: "b")])
    #expect(store.load().map { $0.serverURL.host() } == ["a", "b"])
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)

    // 旧版只存一个账号，升级后仍然能读出来。
    try JSONEncoder().encode(account(host: "legacy")).write(to: url)
    #expect(store.load().map { $0.serverURL.host() } == ["legacy"])

    try store.save([])
    #expect(store.load().isEmpty)
}

@Test func readsTmdbProviderID() throws {
    let data = Data(#"{"Id":"s1","Name":"The Office","ProviderIds":{"Tmdb":"2316","Imdb":"tt0386676"}}"#.utf8)
    let item = try EmbyCoding.decoder.decode(EmbyItem.self, from: data)
    #expect(item.tmdbID == 2316)
}

@Test func streamExtensionUsesRealFormatOfStrmSources() throws {
    func source(_ container: String?, _ path: String?) throws -> MediaSourceInfo {
        var object: [String: String] = ["Id": "1"]
        object["Container"] = container
        object["Path"] = path
        return try EmbyCoding.decoder.decode(MediaSourceInfo.self, from: JSONEncoder().encode(object))
    }
    #expect(EmbyClient.streamExtension(of: try source("strm", "http://172.17.0.1:9527/d/115/Movie.ISO")) == "iso")
    #expect(EmbyClient.streamExtension(of: try source("strm", "http://172.17.0.1/a/m.iso?id=1&x=2.3")) == "iso")
    #expect(EmbyClient.streamExtension(of: try source("strm", "http://172.17.0.1/?id=abc")) == "strm")
    #expect(EmbyClient.streamExtension(of: try source("strm", nil)) == "strm")
    #expect(EmbyClient.streamExtension(of: try source("MKV", "/data/a.mp4")) == "mkv")
    #expect(EmbyClient.streamExtension(of: try source(nil, nil)) == nil)
}

@Test func isoReportsRealDurationAndRepairsFalseCompletion() async throws {
    let host = "disc-report.test"
    let session = StubProtocol.session(host: host) { request, body in
        if request.httpMethod == "GET" {
            return .json(#"{"Id":"d","UserData":{"Played":true,"PlaybackPositionTicks":0,"PlayCount":3,"IsFavorite":true,"Rating":8}}"#)
        }
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if request.url?.path == "/Users/u1/Items/d/UserData" {
            #expect(json?["Played"] as? Bool == false)
            #expect(json?["IsFavorite"] as? Bool == true)
            #expect(json?["PlayCount"] as? Int == 3)
            #expect(json?["Rating"] as? Int == 8)
            #expect(json?["PlayedPercentage"] as? Double == 25)
            return .json("", status: 403)
        }
        #expect(json?["RunTimeTicks"] as? Int == 72_000_000_000)
        #expect(json?["PositionTicks"] as? Int == 18_000_000_000)
        return .json("", status: 204)
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    let info = try EmbyCoding.decoder.decode(PlaybackInfoResponse.self, from: Data(
        #"{"MediaSources":[{"Id":"src","Container":"strm","Path":"https://media.test/a.ISO?x=1"}]}"#.utf8))
    let stream = try client.resolveOriginalStream(itemID: "d", info: info)
    #expect(stream.isDisc)
    let report = PlaybackReport(itemId: "d", mediaSourceId: "src", playSessionId: "s", positionSeconds: 1800,
                                isPaused: false, playMethod: .directPlay, durationSeconds: 7200)
    defer { client.clearDiscProgress("d") }
    client.saveDiscProgress(report, stream: stream)
    try await client.reportPlaybackStart(report)
    try await client.reportPlaybackProgress(report)
    // 模拟服务器拒绝修正，重建客户端后仍应能从本机续播。
    await #expect(throws: EmbyError.unauthorized) { try await client.reportPlaybackStopped(report) }
    let reopened = EmbyClient(account: client.account, identity: identity, session: session)
    let item = try await reopened.item("d")
    #expect(!item.isPlayed)
    #expect(item.resumePositionSeconds == 1800)
    #expect(item.progress == 0.25)
    #expect(item.userData?.isFavorite == true)
    var other = client.account
    other.userID = "other"
    let separate = EmbyClient(account: other, identity: identity, session: session)
    #expect(try await separate.item("d").isPlayed)
    client.saveDiscProgress(report, stream: stream, ended: true)
    #expect(try await reopened.item("d").resumePositionSeconds == nil)
}

@Test func missingDiscAppearsOnceInContinueWatchingUntilExplicitlyMarked() async throws {
    let host = "disc-resume.test"
    let session = StubProtocol.session(host: host) { request, _ in
        switch request.url!.path {
        case "/Users/u1/Items/Resume", "/Shows/NextUp": return .json(#"{"Items":[]}"#)
        case "/Users/u1/Items": return .json(#"{"Items":[{"Id":"d","Type":"Movie","UserData":{"Played":true}}]}"#)
        case "/Users/u1/PlayedItems/d": return .json("", status: 204)
        default: return .json("", status: 400)
        }
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    let info = try EmbyCoding.decoder.decode(PlaybackInfoResponse.self, from: Data(
        #"{"MediaSources":[{"Id":"src","Container":"iso"},{"Id":"file","Container":"mkv"}]}"#.utf8))
    let stream = try client.resolveOriginalStream(itemID: "d", info: info)
    let report = PlaybackReport(itemId: "d", mediaSourceId: "src", playSessionId: "s", positionSeconds: 12.5,
                                isPaused: true, playMethod: .directPlay, durationSeconds: 6000)
    defer { client.clearDiscProgress("d") }
    client.saveDiscProgress(report, stream: stream)
    let resume = await client.continueWatching()
    #expect(resume.map(\.item.id) == ["d"])
    #expect(resume.first?.item.resumePositionSeconds == 12.5)
    try await client.setPlayed(true, itemID: "d")
    #expect(await client.continueWatching().isEmpty)
    let ordinary = try client.resolveOriginalStream(itemID: "d", info: info, mediaSourceID: "file")
    client.saveDiscProgress(report, stream: ordinary)
    #expect(await client.continueWatching().isEmpty)
}

@Test func discBackupRespectsLaterProgressFromOtherPlayers() throws {
    let saved = DiscProgress(sourceID: "src", position: Ticks.from(seconds: 450), duration: Ticks.from(seconds: 1800),
                             savedAt: try Date("2026-12-21T08:00:00Z", strategy: .iso8601))
    var item = EmbyItem(id: "d", name: nil, type: "Movie")
    item.userData = UserItemData(lastPlayedDate: "2026-12-21T08:00:03.2345678Z",
                                 playbackPositionTicks: Ticks.from(seconds: 200), played: false)
    #expect(saved.applying(to: item).resumePositionSeconds == 200)
    #expect(saved.applying(to: item).runTimeTicks == saved.duration)
    item.userData?.lastPlayedDate = "2026-12-21T07:59:00Z"
    #expect(saved.applying(to: item).resumePositionSeconds == 450)
    item.userData = UserItemData(lastPlayedDate: "2026-12-21T09:00:00Z", playbackPositionTicks: 0, played: true)
    #expect(saved.applying(to: item).isPlayed)
    item.userData = nil
    item.mediaSources = [MediaSourceInfo(id: "another")]
    #expect(saved.applying(to: item).resumePositionSeconds == nil)
}

@Test func reviewReadsExactVersionWithoutCreatingPlaybackSession() async throws {
    let host = "clip-source.test"
    let session = StubProtocol.session(host: host) { request, _ in
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/Users/u1/Items/movie")
        return .json(#"{"Id":"movie","MediaSources":[{"Id":"first","Container":"mp4"},{"Id":"cut","Container":"mkv"}]}"#)
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    let clip = try await client.reviewStream(itemID: "movie", mediaSourceID: "cut")
    #expect(clip.mediaSource.id == "cut")
    #expect(clip.playSessionID == nil)
    #expect(clip.method == .directPlay)
    let legacy = try await client.reviewStream(itemID: "movie", mediaSourceID: nil)
    #expect(legacy.mediaSource.id == "first")
    await #expect(throws: EmbyError.noPlayableSource) {
        try await client.reviewStream(itemID: "movie", mediaSourceID: "gone")
    }
}

@Test func reviewProbesMissingMetadataWithoutPlaybackOrResumeParameters() async throws {
    let host = "clip-probe.test"
    let session = StubProtocol.session(host: host) { request, _ in
        if request.url?.path == "/Users/u1/Items/movie" { return .json(#"{"Id":"movie"}"#) }
        #expect(request.url?.path == "/Items/movie/PlaybackInfo")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "IsPlayback" }?.value == "false")
        #expect(query.first { $0.name == "AutoOpenLiveStream" }?.value == "false")
        #expect(!query.contains { $0.name == "StartTimeTicks" })
        return .json(#"{"PlaySessionId":"ignore","MediaSources":[{"Id":"source","Container":"mkv"}]}"#)
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    let clip = try await client.reviewStream(itemID: "movie", mediaSourceID: "source")
    let query = URLComponents(url: clip.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(clip.playSessionID == nil)
    #expect(!query.contains { $0.name == "PlaySessionId" || $0.name == "StartTimeTicks" })
}

@Test func browseCatalogPaginatesIncludingArtworkAndReleaseMetadata() async throws {
    let host = "browse-pages.test"
    let session = StubProtocol.session(host: host) { request, _ in
        let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        #expect(query["ParentId"] == "library")
        #expect(query["Fields"]?.contains("DateCreated") == true)
        #expect(query["EnableImages"] != "false")
        #expect(query["EnableImageTypes"]?.split(separator: ",").contains("Logo") == true)
        #expect(query["IncludeItemTypes"] == "Movie,Series")
        if query["StartIndex"] == "0" {
            return .json(#"{"Items":[{"Id":"m","Type":"Movie","DateCreated":"2026-10-19T23:47:00Z","ImageTags":{"Primary":"p"}}],"TotalRecordCount":2}"#)
        }
        #expect(query["StartIndex"] == "1")
        return .json(#"{"Items":[{"Id":"s","Type":"Series","OriginalTitle":"Example"}],"TotalRecordCount":2}"#)
    }
    let catalog = try await EmbyClient(account: account(host: host), identity: identity, session: session).catalog(in: "library")
    #expect(catalog.map(\.id) == ["m", "s"])
    #expect(catalog.first?.dateCreated == "2026-10-19T23:47:00Z")
    #expect(catalog.first?.imageTag(.primary) == "p")
    #expect(catalog.last?.originalTitle == "Example")
}

@Test func seriesHistoryRequestsOnlyTheMostRecentEpisodeOfThatSeries() async throws {
    let host = "series-history.test"
    let session = StubProtocol.session(host: host) { request, _ in
        let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        #expect(request.httpMethod == "GET")
        #expect(query["IncludeItemTypes"] == "Episode")
        #expect(query["SortBy"] == "DatePlayed")
        #expect(query["SortOrder"] == "Descending")
        #expect(query["Limit"] == "1")
        #expect(query["Recursive"] == "true")
        #expect(query["ParentId"] == "show" || query["ParentId"] == "other")
        return .json(#"{"Items":[{"Id":"e8","Type":"Episode","SeriesId":"show","SeasonId":"s2","UserData":{"Played":true,"LastPlayedDate":"2026-10-15T10:30:00Z"}}]}"#)
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    #expect(try await client.lastWatchedEpisode(of: "show")?.id == "e8")
    #expect(try await client.lastWatchedEpisode(of: "other") == nil)
}

@Test func episodeUpdatesUseIngestionRatherThanReleaseDateAndHistoryOnlyReads() async throws {
    let host = "browse-episodes.test"
    let session = StubProtocol.session(host: host) { request, _ in
        let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        #expect(request.httpMethod == "GET")
        #expect(query["SortOrder"] == "Descending")
        if query["SortBy"] == "DateCreated" {
            #expect(query["ParentId"] == "tv")
            #expect(query["IncludeItemTypes"] == "Episode")
            #expect(query["Fields"]?.contains("DateCreated") == true)
        } else {
            #expect(query["SortBy"] == "DatePlayed")
            #expect(query["IncludeItemTypes"] == "Movie,Episode")
            #expect(query["Fields"]?.contains("UserDataLastPlayedDate") == true)
        }
        return .json(#"{"Items":[{"Id":"e5","Type":"Episode","SeriesId":"show","IndexNumber":5,"DateCreated":"2026-11-10","UserData":{"Played":true,"LastPlayedDate":"2026-11-23"}}]}"#)
    }
    let client = EmbyClient(account: account(host: host), identity: identity, session: session)
    let episodes = try await client.newEpisodes(in: "tv")
    let history = try await client.watchHistory()
    #expect(episodes.first?.seriesId == "show")
    #expect(episodes.first?.indexNumber == 5)
    #expect(history.first?.isPlayed == true)
}
