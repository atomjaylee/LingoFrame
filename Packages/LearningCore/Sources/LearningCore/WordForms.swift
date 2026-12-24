import Foundation
import NaturalLanguage

public struct WordGroup: Identifiable, Sendable {
    public let id: String
    public let notes: [StudyNote]
}

public enum WordForms {
    /// 按收藏时的原句判断词形。复合词、缩写或无法识别的词保留原样。
    public static func base(_ word: String, sentence: String) -> String {
        base(word, sentence: sentence, tagger: NLTagger(tagSchemes: [.lexicalClass, .lemma]))
    }

    private static func base(_ word: String, sentence: String, tagger: NLTagger) -> String {
        let original = word.lowercased()
        guard word.allSatisfy(\.isLetter),
              let token = TokenizeStage.tokenize(sentence, tagger: tagger).first(where: { $0.text.lowercased() == original }),
              let lemma = token.lemma, !lemma.isEmpty else { return original }
        return lemma.lowercased()
    }

    @concurrent public static func identify(_ notes: [StudyNote], known: [UUID: String] = [:]) async -> [UUID: String] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        var result: [UUID: String] = [:]
        for note in notes {
            if Task.isCancelled { break }
            guard let word = note.word else { continue }
            result[note.id] = known[note.id] ?? base(word, sentence: note.cue.text, tagger: tagger)
        }
        return result
    }

    /// 只改变展示顺序，不合并或删除任何收藏。
    public static func group(_ notes: [StudyNote], by forms: [UUID: String]) -> [WordGroup] {
        var keys: [String] = []
        var grouped: [String: [StudyNote]] = [:]
        for note in notes {
            guard let key = forms[note.id] ?? note.word?.lowercased() else { continue }
            if grouped[key] == nil { keys.append(key) }
            grouped[key, default: []].append(note)
        }
        return keys.map { WordGroup(id: $0, notes: grouped[$0] ?? []) }
    }
}

extension StudyNote {
    /// 同一句重复出现的目标词全部挖空，不改动包含该词的长单词。
    public var reviewPrompt: String? {
        guard let word, !word.isEmpty else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: word)
        let pattern = #"(?i)(?<![\p{L}\p{N}])(?<![\p{L}\p{N}]['’-])"# + escaped
            + #"(?![\p{L}\p{N}])(?!['’-][\p{L}\p{N}])"#
        let prompt = cue.text.replacingOccurrences(of: pattern, with: "____", options: .regularExpression)
        return prompt == cue.text ? nil : prompt
    }
}
