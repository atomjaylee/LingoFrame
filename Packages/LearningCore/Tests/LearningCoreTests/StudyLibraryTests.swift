import Foundation
import Testing
@testable import LearningCore

@MainActor
@Test func studyLibraryKeepsSourcesSeparateAndRestoresProgress() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("study.json")
    let library = StudyLibrary(file: url)
    let a = StudySource(serverID: "Home", itemID: "1", title: "A")
    let b = StudySource(serverID: "Ora", itemID: "1", title: "B")
    let day = Calendar.current.startOfDay(for: .now)
    let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: day))
    library.toggleCourse(a)
    #expect(library.days.isEmpty)
    library.recordSecond(a, position: 14, date: yesterday)
    library.recordSecond(a, position: 90, date: day)
    library.recordSecond(b, position: 3, date: day)
    library.recordSecond(a, position: 7, date: day)
    library.flush()
    let restored = StudyLibrary(file: url)
    #expect(restored.courses.map(\.source) == [a, b])
    #expect(restored.courses.first?.position == 7)
    #expect(restored.days[day]?.seconds == 3)
    #expect(restored.days[yesterday]?.seconds == 1)
    restored.toggleCourse(a)
    restored.recordSecond(a, position: 8, date: day, autoEnroll: false)
    #expect(restored.courses.map(\.source) == [b])
    #expect(restored.days[day]?.seconds == 4)
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
}

@MainActor
@Test func studyNotesKeepContextAndAllowReview() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("study.json")
    let library = StudyLibrary(file: url)
    let a = StudySource(serverID: "Home", itemID: "1", title: "A")
    let b = StudySource(serverID: "Ora", itemID: "1", title: "B")
    let cue = SubtitleCue(range: TimeRange(startMs: 1500, endMs: 3000), text: "Come home.")
    library.saveWord("Home", source: a, cue: cue, translation: "回家。")
    library.saveWord("home", source: b, cue: cue, translation: nil)
    let word = try #require(library.words.first)
    #expect(library.words.count == 1)
    #expect(word.source == a)
    library.toggleMastery(word)
    library.toggleSentence(source: a, cue: cue, translation: "回家。")
    library.toggleSentence(source: b, cue: cue, translation: nil)
    #expect(library.sentences.count == 2)
    library.toggleSentence(source: b, cue: cue, translation: nil)
    library.toggleCourse(a)
    let restored = StudyLibrary(file: url)
    #expect(restored.hasWord("HOME"))
    #expect(restored.words.first?.mastered == true)
    #expect(restored.sentences.count == 1)
    #expect(restored.sentences.first?.translation == "回家。")
    #expect(restored.words.first?.cue.range.start.seconds == 1.5)
    restored.remove(word)
    #expect(!restored.hasWord("home"))
    #expect(StudyLibrary(file: url).words.isEmpty)
    #expect(restored.sentences.count == 1)
}

@MainActor
@Test func damagedStudyFileIsNotOverwritten() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let data = Data("broken".utf8)
    try data.write(to: url)
    let library = StudyLibrary(file: url)
    library.toggleCourse(StudySource(serverID: "Home", itemID: "1", title: "A"))
    #expect(library.errorMessage != nil)
    #expect(try Data(contentsOf: url) == data)
}

@MainActor
@Test func studyUndoPreservesOrderAndMasteryWithoutDuplicates() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("study.json")
    let library = StudyLibrary(file: url)
    let source = StudySource(serverID: "Home", itemID: "1", title: "A")
    let cue = SubtitleCue(range: TimeRange(startMs: 1000, endMs: 2500), text: "Come home.")
    library.saveWord("Come", source: source, cue: cue, translation: nil)
    try library.toggleMastery(#require(library.words.first))
    library.saveWord("home", source: source, cue: cue, translation: nil)
    let note = try #require(library.words.last)
    library.remove(note)
    library.restore(note)
    #expect(library.hasWord("come"))
    library.restore(note)
    library.toggleSentence(source: source, cue: cue, translation: "回家。")
    let sentence = try #require(library.sentences.first)
    library.remove(sentence)
    library.restore(sentence)
    let restored = StudyLibrary(file: url)
    #expect(restored.words.compactMap(\.word) == ["home", "Come"])
    #expect(restored.words.last?.mastered == true)
    #expect(restored.sentences.first?.id == sentence.id)
}

@MainActor
@Test func autosaveKeepsLaterSecondsAndEditsWhenClosing() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("study.json")
    let library = StudyLibrary(file: url)
    let source = StudySource(serverID: "Home", itemID: "1", title: "A")
    let day = Calendar.current.startOfDay(for: .now)
    for second in 1...15 { library.recordSecond(source, position: Double(second), date: day) }
    library.saveWord("Home", source: source, cue: SubtitleCue(range: TimeRange(startMs: 0, endMs: 1000),
                                                           text: "Come home."), translation: nil)
    for second in 16...32 { library.recordSecond(source, position: Double(second), date: day) }
    library.flush()
    let restored = StudyLibrary(file: url)
    #expect(restored.days[day]?.seconds == 32)
    #expect(restored.courses.first?.position == 32)
    #expect(restored.hasWord("Home"))
    #expect(library.errorMessage == nil)
}

@MainActor
@Test func failedAutosaveRetriesOnFlush() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data().write(to: dir)
    let url = dir.appendingPathComponent("study.json")
    let library = StudyLibrary(file: url)
    let source = StudySource(serverID: "Home", itemID: "1", title: "A")
    for second in 1...15 { library.recordSecond(source, position: Double(second)) }
    for _ in 0..<100 where library.errorMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(library.errorMessage != nil)
    try FileManager.default.removeItem(at: dir)
    library.flush()
    #expect(library.errorMessage == nil)
    #expect(StudyLibrary(file: url).courses.first?.position == 15)
}
