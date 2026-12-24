import Foundation
import Synchronization
import Testing
@testable import MediaServerKit

private func finale(_ number: Int?) -> EmbyItem {
    var episode = EmbyItem(id: "end", name: nil, type: "Episode")
    episode.seriesId = "show"
    episode.seasonId = "s1"
    episode.parentIndexNumber = number
    return episode
}

private final class Requests: Sendable { let list = Mutex<[String]>([]) }

private func seriesClient(host: String, requests: Requests, fail: Bool = false) -> EmbyClient {
    let session = StubProtocol.session(host: host) { request, _ in
        let url = request.url!
        if url.path.hasSuffix("/Seasons") {
            return .json(#"{"Items":[{"Id":"s3","IndexNumber":3},{"Id":"s0","IndexNumber":0},{"Id":"s2","IndexNumber":2},{"Id":"s1","IndexNumber":1}]}"#)
        }
        let season = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "SeasonId" }?.value ?? ""
        requests.list.withLock { $0.append(season) }
        if fail { return .json("{}", status: 503) }
        if season == "s2" { return .json(#"{"Items":[]}"#) }
        return .json("""
        {"Items":[{"Id":"special","Type":"Episode","ParentIndexNumber":0},
          {"Id":"wrong","Type":"Episode","SeriesId":"other","IndexNumber":1},
          {"Id":"e2","Type":"Episode","IndexNumber":2,"SeasonId":"s3"},
          {"Id":"e1","Type":"Episode","IndexNumber":1,"SeasonId":"s3"}]}
        """)
    }
    let account = EmbyAccount(serverURL: URL(string: "http://\(host)")!, serverID: nil, serverName: nil,
                              userID: "test", userName: "test", accessToken: "")
    return EmbyClient(account: account, identity: .init(appName: "Pixon", appVersion: "1",
                                                       deviceName: "Mac", deviceID: "test"), session: session)
}

@Test func skipsSpecialAndEmptySeasonsAndUsesEpisodeOrder() async throws {
    let requests = Requests()
    let client = seriesClient(host: "season-order.test", requests: requests)
    let episodes = try await client.nextSeason(after: finale(nil))
    #expect(episodes.map(\.id) == ["e1", "e2"])
    #expect(requests.list.withLock { $0 } == ["s2", "s3"])
}

@Test func finalSeasonAndSpecialsDoNotWrapAround() async throws {
    let requests = Requests()
    let client = seriesClient(host: "season-end.test", requests: requests)
    #expect(try await client.nextSeason(after: finale(3)).isEmpty)
    #expect(try await client.nextSeason(after: finale(0)).isEmpty)
    #expect(requests.list.withLock { $0.isEmpty })
}

@Test func failedSeasonRequestNeverSkipsAhead() async throws {
    let requests = Requests()
    let client = seriesClient(host: "season-fail.test", requests: requests, fail: true)
    await #expect(throws: EmbyError.self) { try await client.nextSeason(after: finale(1)) }
    #expect(requests.list.withLock { Set($0) } == ["s2"])
}
