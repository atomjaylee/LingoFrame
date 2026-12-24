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
    /// 仅新收藏的生词记录片源和原盘标题。旧记录仍按影片定位。
    public let mediaSourceID: String?
    public let discTitleID: Int?
}

public struct StudyDay: Codable, Sendable {
    public fileprivate(set) var seconds = 0
    public fileprivate(set) var sources: [StudySource] = []
}

@MainActor @Observable
public final class StudyLibrary {
    private struct Snapshot: Codable, Sendable {
        var courses: [StudyCourse] = []
        var words: [StudyNote] = []
        var sentences: [StudyNote] = []
        var days: [Date: StudyDay] = [:]
    }

    private let file: URL
    // 复习记录独立保存，旧版学习文件不用迁移，也不会因答题被重写。
    private var reviewFile: URL { file.appendingPathExtension("reviews") }
    private var reviews: [String: ReviewRecord] = [:]
    private var reviewReadFailed = false
    public private(set) var reviewError: String?
    private var readFailed = false
    private var pendingSeconds = 0
    @ObservationIgnored private let writes = DispatchQueue(label: "app.elenglish.study-save", qos: .utility)
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private var autosaving = false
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
            if FileManager.default.fileExists(atPath: reviewFile.path) {
                do {
                    reviews = try JSONDecoder().decode([String: ReviewRecord].self, from: Data(contentsOf: reviewFile))
                } catch {
                    reviewReadFailed = true
                    reviewError = "复习进度读取失败，原文件已保留。生词本仍可使用。"
                }
            }
        } catch {
            readFailed = true
            errorMessage = "学习记录读取失败，已保留原文件。本次修改无法保存。"
        }
    }

    public func toggleCourse(_ source: StudySource) {
        edit {
            if let i = courses.firstIndex(where: { $0.id == source.id }) {
                courses.remove(at: i)
            } else {
                courses.insert(StudyCourse(source: source), at: 0)
            }
        }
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
        guard !readFailed, position.isFinite, position >= 0 else { return }
        if autoEnroll || courses.contains(where: { $0.id == source.id }) {
            resume(source, position: position)
        }
        let day = Calendar.current.startOfDay(for: date)
        if days[day]?.sources.contains(where: { $0.id == source.id }) != true {
            days[day, default: StudyDay()].sources.append(source)
        }
        days[day, default: StudyDay()].seconds += 1
        pendingSeconds += 1
        if pendingSeconds >= 15 && !autosaving { autosave() }
    }

    public func hasWord(_ word: String) -> Bool {
        savedWords.contains(word.lowercased())
    }

    public func saveWord(_ word: String, source: StudySource, cue: SubtitleCue, translation: String?,
                         mediaSourceID: String? = nil, discTitleID: Int? = nil) {
        let text = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !hasWord(text) else { return }
        edit {
            words.insert(StudyNote(id: UUID(), source: source, cue: cue, translation: translation, word: text, date: .now,
                                   mediaSourceID: mediaSourceID, discTitleID: discTitleID), at: 0)
            resume(source, position: nil)
        }
    }

    public func sentence(source: StudySource, cue: SubtitleCue) -> StudyNote? {
        sentences.first { $0.source.id == source.id && $0.cue.range.start == cue.range.start && $0.cue.text == cue.text }
    }

    public func toggleSentence(source: StudySource, cue: SubtitleCue, translation: String?) {
        if let saved = sentence(source: source, cue: cue) {
            remove(saved)
        } else {
            edit {
                sentences.insert(StudyNote(id: UUID(), source: source, cue: cue, translation: translation, word: nil, date: .now,
                                           mediaSourceID: nil, discTitleID: nil), at: 0)
                resume(source, position: nil)
            }
        }
    }

    public func toggleMastery(_ note: StudyNote) {
        guard let i = words.firstIndex(where: { $0.id == note.id }) else { return }
        edit {
            words[i].mastered.toggle()
        }
    }

    public func remove(_ note: StudyNote) {
        edit {
            if note.word == nil { sentences.removeAll { $0.id == note.id } }
            else { words.removeAll { $0.id == note.id } }
        }
    }

    /// 撤销时保留原时间、例句和掌握状态，避免重复加入已在播放器重新收藏的内容。
    public func restore(_ note: StudyNote) {
        edit {
            if let word = note.word {
                guard !hasWord(word) else { return }
                let index = words.firstIndex { $0.date < note.date } ?? words.endIndex
                words.insert(note, at: index)
            } else {
                guard sentence(source: note.source, cue: note.cue) == nil else { return }
                let index = sentences.firstIndex { $0.date < note.date } ?? sentences.endIndex
                sentences.insert(note, at: index)
            }
        }
    }

    public func flush() {
        if pendingSeconds > 0 { _ = persist() }
    }

    /// 只有文件写入成功才保留编辑结果。失败时回到修改前的状态，未刷盘的学习时长仍可重试。
    private func edit(_ change: () -> Void) {
        guard !readFailed else { return }
        let previous = (courses, words, sentences)
        change()
        if !persist() { (courses, words, sentences) = previous }
    }

    private var snapshot: Snapshot {
        Snapshot(courses: courses, words: words, sentences: sentences, days: days)
    }

    private func autosave() {
        autosaving = true
        let seconds = pendingSeconds
        let revision = saveRevision
        writes.async { [weak self, snapshot, file] in
            let result = Self.write(snapshot, to: file)
            Task { @MainActor [weak self] in
                guard let self, revision == saveRevision else { return }
                autosaving = false
                errorMessage = result.error
                if result.saved { pendingSeconds -= seconds }
            }
        }
    }

    // 收藏需要当场确认能否保存，退出也要等写完。共用串行队列，旧的自动保存不能覆盖新编辑。
    private func persist() -> Bool {
        saveRevision &+= 1
        autosaving = false
        let snapshot = self.snapshot
        let result = writes.sync { Self.write(snapshot, to: file) }
        errorMessage = result.error
        if result.saved { pendingSeconds = 0 }
        return result.saved
    }

    private nonisolated static func write(_ snapshot: Snapshot, to file: URL) -> (saved: Bool, error: String?) {
        do {
            let data = try JSONEncoder().encode(snapshot)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
        } catch {
            return (false, "学习记录保存失败，请检查磁盘空间和文件权限。")
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return (true, nil)
        } catch {
            return (true, "学习记录已保存，但无法设置文件权限。")
        }
    }
}

public struct ReviewPlan: Sendable {
    public let due: [StudyNote]
    public let completed: Int
    public var total: Int { due.count + completed }
}

private struct ReviewRecord: Codable {
    let answered: Date
    let next: Date
    let interval: Int
}

extension StudyLibrary {
    public func reviewPlan(on date: Date = .now) -> ReviewPlan {
        guard !reviewReadFailed else { return ReviewPlan(due: [], completed: 0) }
        let calendar = Calendar.current
        guard let day = calendar.dateInterval(of: .day, for: date) else { return ReviewPlan(due: [], completed: 0) }
        let completed = reviews.values.filter { $0.answered >= day.start && $0.answered < day.end }.count
        let remaining = 15 - completed
        guard remaining > 0 else { return ReviewPlan(due: [], completed: completed) }
        let due = words.compactMap { note -> (StudyNote, Date)? in
            guard !note.mastered else { return nil }
            guard let record = reviews[note.id.uuidString] else { return (note, note.date) }
            guard record.next < day.end, record.answered < day.start else { return nil }
            return (note, record.next)
        }.sorted { $0.1 < $1.1 }
        return ReviewPlan(due: due.prefix(remaining).map(\.0), completed: completed)
    }

    /// 只允许回答仍在今日队列中的词。保存成功后再翻页，写入失败时可以重试。
    @discardableResult
    public func review(_ note: StudyNote, remembered: Bool, on date: Date = .now) -> Bool {
        guard !readFailed, !reviewReadFailed, reviewPlan(on: date).due.contains(where: { $0.id == note.id }) else { return false }
        let key = note.id.uuidString
        let previous = reviews[key]?.interval ?? 0
        let interval = remembered ? ([3, 7, 14, 30].first { $0 > previous } ?? 30) : 1
        let calendar = Calendar.current
        guard let next = calendar.date(byAdding: .day, value: interval, to: calendar.startOfDay(for: date)) else { return false }
        var updated = reviews
        updated[key] = ReviewRecord(answered: date, next: next, interval: interval)
        do {
            let data = try JSONEncoder().encode(updated)
            try data.write(to: reviewFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reviewFile.path)
            reviews = updated
            reviewError = nil
            return true
        } catch {
            reviewError = "无法保存复习进度，请检查磁盘空间和文件权限后重试。"
            return false
        }
    }
}
