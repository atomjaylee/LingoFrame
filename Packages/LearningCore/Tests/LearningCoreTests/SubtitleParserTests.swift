import Foundation
import Testing
@testable import LearningCore

@Test func extractsLearningTextFromStyledASSEvents() {
    #expect(SubtitleParser.plainASSDialogue("0,0,Default,,0,0,0,,{\\pos(80,60)\\c&H00FF00&}Hello, world!\\NSecond line.")
            == "Hello, world!\nSecond line.")
    #expect(SubtitleParser.plainASSDialogue("Just a normal sentence, with commas.") == "Just a normal sentence, with commas.")
}

@Test func parsesSRTWithTagsAndMultipleLines() {
    let srt = """
    1
    00:00:01,000 --> 00:00:02,500
    <i>Hang on,</i> I'm still
    trying to {\\an8}figure it out.

    2
    00:01:02,345 --> 00:01:04,000
    Nothing.

    3
    00:01:05,000 --> 00:01:06,000

    """
    let cues = SubtitleParser.parse(srt)
    #expect(cues.count == 2)
    #expect(cues[0].text == "Hang on, I'm still\ntrying to figure it out.")
    #expect(cues[1].range == TimeRange(startMs: 62_345, endMs: 64_000))
}

@Test func parsesVTTTimingWithoutHours() {
    let vtt = "WEBVTT\n\n01:02.345 --> 01:04.000 align:start\nHello\n"
    let cues = SubtitleParser.parse(vtt)
    #expect(cues.first?.range == TimeRange(startMs: 62_345, endMs: 64_000))
}

@Test func findsCueAtTime() {
    let cues = [
        SubtitleCue(range: TimeRange(startMs: 1000, endMs: 2000), text: "a"),
        SubtitleCue(range: TimeRange(startMs: 3000, endMs: 4000), text: "b"),
    ]
    #expect(cues.cue(at: MediaTime(ms: 3500))?.text == "b")
    #expect(cues.cue(at: MediaTime(ms: 2500)) == nil)
    #expect(cues.latestIndex(atOrBefore: MediaTime(ms: 500)) == nil)
    #expect(cues.latestIndex(atOrBefore: MediaTime(ms: 2500)) == 0)
    #expect(cues.latestIndex(atOrBefore: MediaTime(ms: 3000)) == 1)
}

@Test func subtitleCleanupPreservesMarkupOrderAndMalformedText() {
    let samples = [
        #"  <i>你好🌏</i>{\an8}A\NB\nC  "#, "{foo<i>}bar</i>", "<>{} <unfinished {open",
        "2 < 3 and 5 > 4", "<i>{oops</i>", "a{one{two}b}<>c", "a<>{<i>xx}b",
        #" \{\pos(20,30)}🧑🏽‍💻é\N&amp;lt;i&amp;gt;&nbsp;&amp; "#,
        #"{\move(1,2,3,4)\blur3}看板{\r} &amp;nbsp; &lt;b&gt;"#, "x\\<i>N", "x\ny", " \t\u{3000}Test "
    ]
    for line in samples {
        var expected = line.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        expected.replace(/<[^>]+>/, with: "")
        expected.replace(/\{[^}]*\}/, with: "")
        expected = expected.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
        #expect(SubtitleParser.clean(line) == expected.trimmingCharacters(in: .whitespaces))
    }
}
