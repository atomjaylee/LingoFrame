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

    public init(account: String, item: String, series: String?) {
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

    public func preferredID(in tracks: [Track]) -> Int? {
        choices(title: nil).lazy.compactMap { $0.match(in: tracks) }.first
    }
}

struct DiscAudioTarget: Sendable, Equatable {
    var title = 0
    var choices: [AudioMemory.Choice] = []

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
