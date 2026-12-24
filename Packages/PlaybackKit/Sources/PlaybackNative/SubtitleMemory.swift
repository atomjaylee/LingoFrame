import AetherEngine
import Foundation

/// 字幕编号由内核在每次打开时分配，跨集只匹配语言、类型和同类顺序。
enum SubtitleChoice: Codable {
    case off
    case track(language: String, codec: String, external: Bool, forced: Bool, ordinal: Int)

    private static func language(_ track: TrackInfo) -> String {
        let code = (track.language ?? "und").lowercased().replacingOccurrences(of: "_", with: "-")
        let name = track.name.lowercased()
        let tags = code.split(separator: "-")
        let words = name.split { !$0.isLetter }
        if ["chs", "zh-cn", "zh-sg"].contains(code) || tags.contains("hans")
            || words.contains("chs") || ["简体", "簡體", "简中", "簡中", "simplified"].contains(where: name.contains) { return "zh-Hans" }
        if ["cht", "zh-tw", "zh-hk", "zh-mo"].contains(code) || tags.contains("hant")
            || words.contains("cht") || ["繁体", "繁體", "繁中", "traditional"].contains(where: name.contains) { return "zh-Hant" }
        if ["zh", "chi", "zho"].contains(String(tags.first ?? "")) || name.contains("中文") { return "zh" }
        return Locale.Language(identifier: code).languageCode?.identifier ?? code
    }

    static func pick(_ tracks: [TrackInfo], preferences: [Self] = []) -> Int? {
        for preference in preferences {
            switch preference {
            case .off: return nil
            case let .track(lang, codec, external, forced, ordinal):
                let matching = tracks.filter { language($0) == lang && $0.isForced == forced }
                let exact = matching.filter { $0.codec == codec && $0.isExternal == external }
                if exact.indices.contains(ordinal) { return exact[ordinal].id }
                if lang != "und", let same = matching.first { return same.id }
            }
        }
        // 同一语言优先完整对白，避免把只翻译路牌的强制字幕当作正片字幕。
        for forced in [false, true] {
            for lang in ["zh-Hans", "zh-Hant", "zh"] {
                if let match = tracks.first(where: { $0.isForced == forced && language($0) == lang }) { return match.id }
            }
        }
        return tracks.first(where: \.isDefault)?.id ?? tracks.first?.id
    }

    init?(id: Int?, tracks: [TrackInfo]) {
        guard let id else { self = .off; return }
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return nil }
        let track = tracks[index]
        let lang = Self.language(track)
        let ordinal = tracks[..<index].count {
            Self.language($0) == lang && $0.codec == track.codec && $0.isExternal == track.isExternal && $0.isForced == track.isForced
        }
        self = .track(language: lang, codec: track.codec, external: track.isExternal, forced: track.isForced, ordinal: ordinal)
    }
}

extension AudioMemory {
    private func subtitleKeys(_ title: Int?) -> [String] {
        [key(title), title == nil ? seriesKey : nil].compactMap { $0.map { $0 + ".subtitle" } }
    }

    func saveSubtitle(_ id: Int?, tracks: [TrackInfo], title: Int?, defaults: UserDefaults = .standard) {
        guard let choice = SubtitleChoice(id: id, tracks: tracks),
              let data = try? JSONEncoder().encode(choice) else { return }
        for key in subtitleKeys(title) { defaults.set(data, forKey: key) }
    }

    func subtitleID(in tracks: [TrackInfo], title: Int?, defaults: UserDefaults = .standard) -> Int? {
        let saved = subtitleKeys(title).compactMap { key -> SubtitleChoice? in
            guard let data = defaults.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(SubtitleChoice.self, from: data)
        }
        return SubtitleChoice.pick(tracks, preferences: saved)
    }
}
