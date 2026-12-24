import Foundation
import Observation

/// 学习进度按服务器和单集隔离，不保存播放链接。
public struct StudySource: Codable, Hashable, Identifiable, Sendable {
    public let serverID: String
    public let itemID: String
    public let title: String
    public var id: String { serverID + "|" + itemID }

    public init(serverID: String, itemID: String, title: String) {
        self.serverID = serverID
        self.itemID = itemID
        self.title = title
    }
}

public struct StudyCourse: Identifiable, Codable, Sendable {
    public let source: StudySource
    public var position: Double?
    public var id: String { source.id }
}

public struct StudyNote: Identifiable, Codable, Sendable {
    public let id: UUID
    public let source: StudySource
    public let cue: SubtitleCue
    public let translation: String?
    public let word: String?
    public var mastered = false
    public let date: Date
}

public struct StudyDay: Codable, Sendable {
    public fileprivate(set) var seconds = 0
    public fileprivate(set) var sources: [StudySource] = []
}

@MainActor @Observable
public final class StudyLibrary {
    private struct Snapshot: Codable {
        var courses: [StudyCourse] = []
        var words: [StudyNote] = []
        var sentences: [StudyNote] = []
        var days: [Date: StudyDay] = [:]
    }

    private let file: URL
    private var readFailed = false
    private var pendingSeconds = 0
    public private(set) var courses: [StudyCourse] = []
    // 字幕中的每个词都要判断是否已收藏，只在生词本变化时更新索引。
    private var savedWords = Set<String>()
    public private(set) var words: [StudyNote] = [] {
        didSet { savedWords = Set(words.compactMap { $0.word?.lowercased() }) }
    }
    public private(set) var sentences: [StudyNote] = []
    public private(set) var days: [Date: StudyDay] = [:]
    public private(set) var errorMessage: String?

    public init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let saved = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
            courses = saved.courses
            words = saved.words
            sentences = saved.sentences
            days = saved.days
        } catch {
            readFailed = true
            errorMessage = "学习记录读取失败，已保留原文件。本次修改无法保存。"
        }
    }

    public func toggleCourse(_ source: StudySource) {
        if let i = courses.firstIndex(where: { $0.id == source.id }) {
            courses.remove(at: i)
        } else {
            courses.insert(StudyCourse(source: source), at: 0)
        }
        persist()
    }

    private func resume(_ source: StudySource, position: Double?) {
        if courses.first?.id == source.id {
            if let position { courses[0].position = position }
            return
        }
        let index = courses.firstIndex { $0.id == source.id }
        let last = index.map { courses.remove(at: $0) }
        courses.insert(StudyCourse(source: source, position: position ?? last?.position), at: 0)
    }

    /// 按实际学习秒数累计，拖动、倍速和单句循环不改变计时速度。
    public func recordSecond(_ source: StudySource, position: Double, date: Date = .now, autoEnroll: Bool = true) {
        guard position.isFinite, position >= 0 else { return }
        if autoEnroll || courses.contains(where: { $0.id == source.id }) {
            resume(source, position: position)
        }
        let day = Calendar.current.startOfDay(for: date)
        if days[day]?.sources.contains(where: { $0.id == source.id }) != true {
            days[day, default: StudyDay()].sources.append(source)
        }
        days[day, default: StudyDay()].seconds += 1
        pendingSeconds += 1
        if pendingSeconds >= 15 { persist() }
    }

    public func hasWord(_ word: String) -> Bool {
        savedWords.contains(word.lowercased())
    }

    public func saveWord(_ word: String, source: StudySource, cue: SubtitleCue, translation: String?) {
        let text = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !hasWord(text) else { return }
        words.insert(StudyNote(id: UUID(), source: source, cue: cue, translation: translation, word: text, date: .now), at: 0)
        resume(source, position: nil)
        persist()
    }

    public func sentence(source: StudySource, cue: SubtitleCue) -> StudyNote? {
        sentences.first { $0.source.id == source.id && $0.cue.range.start == cue.range.start && $0.cue.text == cue.text }
    }

    public func toggleSentence(source: StudySource, cue: SubtitleCue, translation: String?) {
        if let saved = sentence(source: source, cue: cue) {
            remove(saved)
        } else {
            sentences.insert(StudyNote(id: UUID(), source: source, cue: cue, translation: translation, word: nil, date: .now), at: 0)
            resume(source, position: nil)
            persist()
        }
    }

    public func toggleMastery(_ note: StudyNote) {
        guard let i = words.firstIndex(where: { $0.id == note.id }) else { return }
        words[i].mastered.toggle()
        persist()
    }

    public func remove(_ note: StudyNote) {
        if note.word == nil { sentences.removeAll { $0.id == note.id } }
        else { words.removeAll { $0.id == note.id } }
        persist()
    }

    /// 撤销时保留原时间、例句和掌握状态，避免重复加入已在播放器重新收藏的内容。
    public func restore(_ note: StudyNote) {
        if let word = note.word {
            guard !hasWord(word) else { return }
            let index = words.firstIndex { $0.date < note.date } ?? words.endIndex
            words.insert(note, at: index)
        } else {
            guard sentence(source: note.source, cue: note.cue) == nil else { return }
            let index = sentences.firstIndex { $0.date < note.date } ?? sentences.endIndex
            sentences.insert(note, at: index)
        }
        persist()
    }

    public func flush() {
        if pendingSeconds > 0 { persist() }
    }

    private func persist() {
        guard !readFailed else { return }
        do {
            let data = try JSONEncoder().encode(Snapshot(courses: courses, words: words, sentences: sentences, days: days))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            pendingSeconds = 0
            errorMessage = nil
        } catch {
            errorMessage = "学习记录保存失败，请检查磁盘空间和文件权限。"
        }
    }
}
