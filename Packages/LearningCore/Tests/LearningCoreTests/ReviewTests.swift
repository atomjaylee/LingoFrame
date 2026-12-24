import Foundation
import Testing
@testable import LearningCore

@MainActor
struct ReviewTests {
    private let source = StudySource(serverID: "A", itemID: "42", title: "Movie")
    private let cue = SubtitleCue(range: TimeRange(startMs: 1500, endMs: 3000), text: "Run, run! A runner can't outrun you.")
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("study.json")
    private var progress: URL { file.appendingPathExtension("reviews") }
    private var today: Date { Calendar.current.startOfDay(for: .now) }
    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: today)! }
    private func clean() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    @Test func legacyRecordsRemainByteForByteIntactDuringReview() throws {
        defer { clean() }
        // 旧版四个字段，包含在学进度、两种掌握状态、收藏句和学习时长。
        let old = Data(#"""
        {"courses":[{"source":{"serverID":"A","itemID":"42","title":"Movie"},"position":61}],
         "words":[
           {"id":"00000000-0000-0000-0000-000000000001","source":{"serverID":"A","itemID":"42","title":"Movie"},"cue":{"text":"Run!","range":{"start":{"ms":1000},"end":{"ms":2000}}},"translation":"跑！","word":"Run","date":100,"mastered":false},
           {"id":"00000000-0000-0000-0000-000000000002","source":{"serverID":"B","itemID":"42","title":"Other"},"cue":{"text":"He was running.","range":{"start":{"ms":2000},"end":{"ms":3000}}},"word":"running","date":90,"mastered":true}],
         "sentences":[{"id":"00000000-0000-0000-0000-000000000003","source":{"serverID":"A","itemID":"42","title":"Movie"},"cue":{"text":"Run!","range":{"start":{"ms":1000},"end":{"ms":2000}}},"date":200,"mastered":false}],
         "days":[0,{"seconds":72,"sources":[{"serverID":"A","itemID":"42","title":"Movie"}]}]}
        """#.utf8)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try old.write(to: file)
        let study = StudyLibrary(file: file)
        #expect(study.errorMessage == nil)
        #expect(study.reviewPlan().due.compactMap(\.word) == ["Run"])
        let note = try #require(study.words.first)
        #expect(study.review(note, remembered: true))
        #expect(try FileManager.default.attributesOfItem(atPath: progress.path)[.posixPermissions] as? Int == 0o600)
        let restored = StudyLibrary(file: file)
        #expect(restored.reviewPlan().due.isEmpty)
        #expect(restored.reviewPlan().completed == 1)
        #expect(restored.words.last?.mastered == true)
        #expect(restored.words.first?.translation == "跑！")
        #expect(restored.courses.first?.position == 61)
        #expect(restored.sentences.first?.cue.range.start.ms == 1000)
        #expect(restored.days.values.first?.seconds == 72)
        #expect(try Data(contentsOf: file) == old)
        restored.toggleMastery(note)
        let roundTrip = StudyLibrary(file: file)
        #expect(roundTrip.words.map(\.id) == study.words.map(\.id))
        #expect(roundTrip.sentences.map(\.id) == study.sentences.map(\.id))
        #expect(roundTrip.words.last?.source.serverID == "B")
        #expect(roundTrip.days.values.first?.seconds == 72)
    }

    @Test func dailyLimitSurvivesReopeningAndResetsTomorrow() throws {
        defer { clean() }
        let study = StudyLibrary(file: file)
        for i in 0..<19 { study.saveWord("word\(i)", source: source, cue: cue, translation: nil) }
        let first = study.reviewPlan()
        #expect(first.due.count == 15)
        for word in first.due.prefix(6) { #expect(study.review(word, remembered: false)) }
        let reopened = StudyLibrary(file: file)
        #expect(reopened.reviewPlan().completed == 6)
        #expect(reopened.reviewPlan().due.count == 9)
        for word in reopened.reviewPlan().due { #expect(reopened.review(word, remembered: true)) }
        #expect(reopened.reviewPlan().due.isEmpty)
        #expect(reopened.reviewPlan(on: day(1)).completed == 0)
        #expect(reopened.reviewPlan(on: day(1)).due.count == 10)
    }

    @Test func spacingMasteryUndoAndDuplicateAnswers() throws {
        defer { clean() }
        let study = StudyLibrary(file: file)
        study.saveWord("run", source: source, cue: cue, translation: nil)
        let note = try #require(study.words.first)
        #expect(note.reviewPrompt == "____, ____! A runner can't outrun you.")
        #expect(study.review(note, remembered: true))
        #expect(!study.review(note, remembered: false))
        #expect(study.reviewPlan(on: day(2)).due.isEmpty)
        #expect(study.review(note, remembered: true, on: day(3)))
        #expect(study.reviewPlan(on: day(9)).due.isEmpty)
        #expect(study.review(note, remembered: false, on: day(10)))
        study.toggleMastery(note)
        #expect(study.reviewPlan(on: day(11)).due.isEmpty)
        #expect(!study.review(note, remembered: true, on: day(11)))
        study.toggleMastery(note)
        study.remove(note)
        #expect(!study.review(note, remembered: true, on: day(11)))
        study.restore(note)
        #expect(study.reviewPlan(on: day(10)).due.isEmpty)
        #expect(study.review(note, remembered: true, on: day(11)))
        #expect(study.reviewPlan(on: day(14)).due.count == 1)
        for offset in [14, 21, 35, 65] {
            #expect(study.reviewPlan(on: day(offset - 1)).due.isEmpty)
            #expect(study.review(note, remembered: true, on: day(offset)))
        }
        #expect(study.reviewPlan(on: day(94)).due.isEmpty)
        #expect(study.reviewPlan(on: day(95)).due.count == 1)
    }

    @Test func damagedOrUnwritableProgressDoesNotAdvanceOrOverwrite() throws {
        defer { clean() }
        let study = StudyLibrary(file: file)
        study.saveWord("run", source: source, cue: cue, translation: nil)
        let old = try Data(contentsOf: file)
        let note = try #require(study.words.first)
        let broken = Data("broken".utf8)
        try broken.write(to: progress)
        let reopened = StudyLibrary(file: file)
        #expect(reopened.reviewError != nil)
        #expect(!reopened.review(note, remembered: true))
        #expect(try Data(contentsOf: progress) == broken)
        try FileManager.default.removeItem(at: progress)
        try FileManager.default.createDirectory(at: progress, withIntermediateDirectories: false)
        #expect(!study.review(note, remembered: false))
        #expect(study.reviewError != nil)
        #expect(study.reviewPlan().due.count == 1)
        #expect(try Data(contentsOf: file) == old)
    }

    @Test func groupingDoesNotMergeSourcesOrMastery() async throws {
        defer { clean() }
        let study = StudyLibrary(file: file)
        let other = StudySource(serverID: "B", itemID: "42", title: "Other")
        study.saveWord("Run", source: source, cue: cue, translation: nil)
        study.toggleMastery(try #require(study.words.first))
        study.saveWord("running", source: other, cue: SubtitleCue(range: cue.range, text: "She was running out of time."), translation: "快没时间了。")
        study.saveWord("well-known", source: other, cue: cue, translation: nil)
        let old = try Data(contentsOf: file)
        let forms = await WordForms.identify(study.words)
        let groups = WordForms.group(study.words, by: forms)
        #expect(groups.map(\.id) == ["well-known", "run"])
        let variants = try #require(groups.last?.notes)
        #expect(variants.compactMap(\.word) == ["running", "Run"])
        #expect(variants.map(\.mastered) == [false, true])
        #expect(variants.map(\.source.serverID) == ["B", "A"])
        #expect(study.words.first?.reviewPrompt == nil)
        #expect(try Data(contentsOf: file) == old)
    }
}

@Test func dictionaryKeepsFullEntryAndRejectsUnrelatedPinyin() throws {
    let raw = "movie | BrE muːvi | noun ① (film) 电影 diànyǐng ② 电影业▸ an example"
    let entry = try #require(DictionaryEntry(word: "movie", text: raw))
    #expect(entry.summary == "电影")
    #expect(entry.full == raw)
    #expect(DictionaryEntry(word: "run", text: "瞤 rún （瞤）〈文〉①动 眼皮跳动。") == nil)
    #expect(DictionaryEntry(word: "run", text: "  ") == nil)
    #expect(DictionaryEntry(word: "test", text: "a short definition")?.summary == "a short definition")
}

@MainActor
@Test func failedLibraryEditsRollBackAndCanBeRetried() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("study.json")
    let study = StudyLibrary(file: file)
    let source = StudySource(serverID: "S", itemID: "movie", title: "Movie")
    let cue = SubtitleCue(range: TimeRange(startMs: 900, endMs: 1800), text: "We can go.")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    study.saveWord("can", source: source, cue: cue, translation: nil)
    #expect(study.errorMessage != nil)
    #expect(!study.hasWord("can"))
    #expect(study.courses.isEmpty)
    study.toggleSentence(source: source, cue: cue, translation: nil)
    #expect(study.sentences.isEmpty)
    try FileManager.default.removeItem(at: file)
    study.saveWord("can", source: source, cue: cue, translation: nil)
    let note = try #require(StudyLibrary(file: file).words.first)
    #expect(study.errorMessage == nil)
    try FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("copy"))
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    study.toggleMastery(note)
    #expect(study.words.first?.mastered == false)
    study.remove(note)
    #expect(study.hasWord("can"))
}

@MainActor
@Test func reviewMasksWholeWordsButKeepsContractionsAndHyphenatedForms() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let study = StudyLibrary(file: dir.appendingPathComponent("study.json"))
    let source = StudySource(serverID: "S", itemID: "movie", title: "Movie")
    let cue = SubtitleCue(range: TimeRange(startMs: 1, endMs: 1000), text: "Can I? I can't, but ‘can’ is a can-do word.")
    study.saveWord("can", source: source, cue: cue, translation: nil)
    #expect(study.words.first?.reviewPrompt == "____ I? I can't, but ‘____’ is a can-do word.")
}
