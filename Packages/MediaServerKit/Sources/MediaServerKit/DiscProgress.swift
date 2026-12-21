import CryptoKit
import Foundation
import Synchronization

/// 部分 Emby 原盘没有片长，停止后会返回已看完、位置为零。只保存续播所需的数值和编号。
struct DiscProgress: Codable, Sendable, Equatable {
    let sourceID: String
    let position: Int64
    let duration: Int64?
    let savedAt: Date

    func applying(to item: EmbyItem) -> EmbyItem {
        if let source = item.mediaSources?.first, source.id != sourceID { return item }
        guard (item.runTimeTicks ?? 0) <= 0 else { return item }
        var result = item
        var data = item.userData ?? UserItemData()
        let remoteDate = data.lastPlayedDate.flatMap {
            (try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date($0, strategy: .iso8601))
        }
        // 其他设备更新了有效进度时只补片长。停止上报和回读有时间差，短时间内返回的零进度仍用本机记录。
        if (data.playbackPositionTicks ?? 0) > 0, (remoteDate ?? savedAt) >= savedAt {
            result.runTimeTicks = duration
            return result
        }
        if let remoteDate, remoteDate.timeIntervalSince(savedAt) > 30 { return item }
        data.played = false
        data.playbackPositionTicks = position
        data.playedPercentage = nil
        data.lastPlayedDate = savedAt.ISO8601Format(.init(includingFractionalSeconds: true))
        result.userData = data
        result.runTimeTicks = duration ?? item.runTimeTicks
        return result
    }
}

extension EmbyClient {
    private static let discLock = Mutex(())

    private var discKey: String {
        let id = account.userID + "@" + account.serverURL.absoluteString
        return "discProgress." + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var discProgress: [String: DiscProgress] {
        guard let data = UserDefaults.standard.data(forKey: discKey) else { return [:] }
        return (try? PropertyListDecoder().decode([String: DiscProgress].self, from: data)) ?? [:]
    }

    private func storeDiscProgress(_ value: DiscProgress?, for id: String) {
        Self.discLock.withLock { _ in
            var entries = discProgress
            guard entries[id] != value else { return }
            entries[id] = value
            if entries.isEmpty {
                UserDefaults.standard.removeObject(forKey: discKey)
            } else if let data = try? PropertyListEncoder().encode(entries) {
                UserDefaults.standard.set(data, forKey: discKey)
            }
        }
    }

    func clearDiscProgress(_ id: String) {
        storeDiscProgress(nil, for: id)
    }

    /// 关闭窗口、退出应用前同步留存，网络请求失败也可以接着看。
    public func saveDiscProgress(_ report: PlaybackReport, stream: ResolvedStream, ended: Bool = false) {
        guard stream.isDisc else { return }
        if ended {
            clearDiscProgress(report.itemId)
            return
        }
        guard (stream.mediaSource.runTimeTicks ?? 0) <= 0, report.positionTicks > 0,
              report.positionTicks < (report.runTimeTicks ?? .max) else { return }
        storeDiscProgress(DiscProgress(sourceID: stream.mediaSource.id, position: report.positionTicks,
                                       duration: report.runTimeTicks, savedAt: Date()), for: report.itemId)
    }

    func applyingDiscProgress(to items: [EmbyItem]) -> [EmbyItem] {
        let entries = discProgress
        guard !entries.isEmpty else { return items }
        return items.map { entries[$0.id]?.applying(to: $0) ?? $0 }
    }

    /// 只修正本次停止后误报完成的原盘。保留服务器刚返回的收藏、评分和播放次数。
    func repairDiscProgressIfNeeded(_ report: PlaybackReport) async throws {
        guard report.runTimeTicks != nil, let saved = discProgress[report.itemId],
              saved.sourceID == report.mediaSourceId,
              saved.position == report.positionTicks, let duration = saved.duration else { return }
        let path = "Users/\(account.userID)/Items/\(report.itemId)"
        let item: EmbyItem = try await transport.get(path, ["Fields": "RunTimeTicks,UserDataLastPlayedDate"])
        guard item.id == report.itemId, (item.runTimeTicks ?? 0) <= 0,
              var data = item.userData, data.played == true, data.playbackPositionTicks == 0,
              data.isFavorite != nil, data.playCount != nil,
              discProgress[report.itemId] == saved, !saved.applying(to: item).isPlayed else { return }
        data.played = false
        data.playbackPositionTicks = saved.position
        data.playedPercentage = 100 * Double(saved.position) / Double(duration)
        data.lastPlayedDate = data.lastPlayedDate ?? saved.savedAt.ISO8601Format()
        try await transport.postIgnoringResult(path + "/UserData", body: data)
    }
}
