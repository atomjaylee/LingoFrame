import AetherEngine
import CryptoKit
import Foundation

/// 不持久化播放地址和流编号。不同片源里，同一条音轨的编号可能不同。
public struct AudioMemory: Sendable {
    public struct Track: Sendable {
        let id: Int
        let language: String
        let codec: String

        public init(id: Int, language: String?, codec: String?) {
            self.id = id
            let lang = language?.lowercased() ?? "und"
            self.language = Locale.Language(identifier: lang).languageCode?.identifier ?? lang
            let format = codec?.lowercased() ?? ""
            self.codec = format == "dca" ? "dts" : format
        }

        init(_ track: TrackInfo) {
            self.init(id: track.id, language: track.language, codec: track.codec)
        }
    }

    struct Choice: Codable, Equatable, Sendable {
        let language: String
        let codec: String
        let ordinal: Int

        func match(in tracks: [Track]) -> Int? {
            tracks.lazy.filter { $0.language == language && $0.codec == codec }.dropFirst(ordinal).first?.id
        }
    }

    private let itemKey: String
    private let seriesKey: String?
    private let sourceID: String?

    public init(account: String, item: String, series: String?, sourceID: String? = nil) {
        self.sourceID = sourceID
        let scope = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        itemKey = "audio.item.\(scope).\(item)"
        seriesKey = series.map { "audio.series.\(scope).\($0)" }
    }

    func key(_ title: Int?) -> String {
        title.map { "\(itemKey).title.\($0)" } ?? itemKey
    }

    func save(id: Int, tracks: [Track], title: Int?, defaults: UserDefaults = .standard) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        let track = tracks[index]
        let ordinal = tracks[..<index].count { $0.language == track.language && $0.codec == track.codec }
        let choice = Choice(language: track.language, codec: track.codec, ordinal: ordinal)
        guard let data = try? JSONEncoder().encode(choice) else { return }
        defaults.set(data, forKey: key(title))
        if let seriesKey, title == nil { defaults.set(data, forKey: seriesKey) }
    }

    func choices(title: Int?, defaults: UserDefaults = .standard) -> [Choice] {
        [key(title), title == nil ? seriesKey : nil].compactMap { key in
            guard let key, let data = defaults.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(Choice.self, from: data)
        }
    }

    func discTarget(title: Int, defaults: UserDefaults = .standard) -> DiscAudioTarget {
        let picks = choices(title: title, defaults: defaults)
        // 音轨偏好可以跨版本，探测量只对同一片源、标题和音轨有效。
        let track = picks.first.map { "\($0.language).\($0.codec).\($0.ordinal)" } ?? "default"
        let probeKey = sourceID.map { "\(key(title)).probe.\($0).\(track)" }
        return DiscAudioTarget(title: title, choices: picks, probeKey: probeKey)
    }

    public func preferredID(in tracks: [Track]) -> Int? {
        choices(title: nil).lazy.compactMap { $0.match(in: tracks) }.first
    }
}

struct DiscAudioTarget: Sendable, Equatable {
    var title = 0
    var choices: [AudioMemory.Choice] = []
    var probeKey: String?

    func budgets(size: Int64, defaults: UserDefaults = .standard) -> [Int64?] {
        let all = RemoteDiscSource.probeBudgets
        guard let probeKey,
              let saved = defaults.dictionary(forKey: probeKey) as? [String: Int64],
              saved["size"] == size, let bytes = saved["bytes"], let index = all.firstIndex(of: bytes)
        else { return all }
        return Array(all[index...])
    }

    func recordProbe(_ bytes: Int64?, size: Int64, ready: Bool, defaults: UserDefaults = .standard) {
        guard ready, let probeKey, let bytes, RemoteDiscSource.probeBudgets.contains(bytes) else { return }
        defaults.set(["size": size, "bytes": bytes], forKey: probeKey)
    }

    func pick(_ tracks: [TrackInfo]) -> TrackInfo? {
        let candidates = tracks.map(AudioMemory.Track.init)
        for choice in choices {
            if let id = choice.match(in: candidates) { return tracks.first { $0.id == id } }
        }
        let main = tracks.filter { !$0.isCommentary && !$0.isVisualImpaired }
        return main.first(where: \.isDefault) ?? main.first ?? tracks.first
    }

    static func complete(_ track: TrackInfo?) -> Bool {
        guard let track else { return false }
        return track.channels > 0 && track.sampleRate > 0
    }

    static func requiresNative(profile: Int?, compatibility: Int?) -> Bool {
        profile == 5 || profile == 20 || (profile == 10 && compatibility == 0)
    }
}
