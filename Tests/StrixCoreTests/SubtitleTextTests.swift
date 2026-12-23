import Foundation
import Testing
@testable import StrixCore

@Suite("SubtitleText")
struct SubtitleTextTests {
    @Test func joinsCjkWithoutSpace() {
        #expect(SubtitleText.join("セラ", "ピスト") == "セラピスト")
        #expect(SubtitleText.join("中文", "字幕") == "中文字幕")
    }

    @Test func joinsLatinWithSingleSpace() {
        #expect(SubtitleText.join("Hello ", " world") == "Hello world")
        #expect(SubtitleText.join("", "x") == "x")
    }

    @Test func flattensLayoutLineBreaks() {
        #expect(SubtitleText.flatten("セラ\nピスト") == "セラピスト")
        #expect(SubtitleText.flatten("Hello\nworld") == "Hello world")
        #expect(SubtitleText.flatten("one line") == "one line")
    }

    @Test func detectsSentenceContinuation() {
        #expect(SubtitleText.continuesSentence("I was going", "to the store"))
        #expect(SubtitleText.continuesSentence("Well,", "Then"))
        #expect(SubtitleText.continuesSentence("そうですけど", "違います"))
        #expect(!SubtitleText.continuesSentence("Done.", "next"))
        #expect(!SubtitleText.continuesSentence("Stop", "Now"))   // uppercase start = new sentence
        #expect(!SubtitleText.continuesSentence("", "x"))
    }

    @Test func mergesFragmentsIntoOneSentence() {
        let cues = [
            Cue(start: 0, end: 1, text: "I was going"),
            Cue(start: 1.2, end: 2, text: "to the store."),
            Cue(start: 2.1, end: 3, text: "Next one."),
        ]
        let units = SubtitleText.mergeSentences(cues)
        #expect(units.count == 2)
        #expect(units[0].range == 0..<2)
        #expect(units[0].cue.text == "I was going to the store.")
        #expect(units[0].cue.start == 0)
        #expect(units[0].cue.end == 2)
        #expect(units[1].range == 2..<3)
    }

    @Test func keepsSoundTagsAndLongGapsSeparate() {
        let tagged = [Cue(start: 0, end: 1, text: "(笑)"), Cue(start: 1.1, end: 2, text: "and then")]
        #expect(SubtitleText.mergeSentences(tagged).count == 2)

        let gap = [Cue(start: 0, end: 1, text: "I was going"), Cue(start: 2.5, end: 3, text: "to the store.")]
        #expect(SubtitleText.mergeSentences(gap).count == 2)
    }

    @Test func mergesAtMostFourCues() {
        let cues = (0..<6).map { Cue(start: Double($0), end: Double($0) + 0.9, text: "word,") }
        let units = SubtitleText.mergeSentences(cues)
        #expect(units.allSatisfy { $0.range.count <= 4 })
        #expect(units.flatMap { Array($0.range) } == Array(0..<6))   // every cue covered exactly once
    }

    @Test func splitTranslationSingleCue() {
        let cues = [Cue(start: 0, end: 1, text: "Hello")]
        #expect(SubtitleText.splitTranslation("안녕하세요", over: cues[...]) == ["안녕하세요"])
    }

    @Test func splitTranslationKeepsAllTextAndNoBlanks() {
        let cues = [
            Cue(start: 0, end: 1, text: "I was going"),
            Cue(start: 1, end: 2, text: "to the store"),
            Cue(start: 2, end: 3, text: "yesterday afternoon"),
        ]
        let translation = "나는 어제 오후에 가게에 가고 있었다"
        let pieces = SubtitleText.splitTranslation(translation, over: cues[...])
        #expect(pieces.count == cues.count)
        #expect(pieces.allSatisfy { !$0.isEmpty })
        let noSpaces = { (s: String) in s.filter { !$0.isWhitespace } }
        #expect(noSpaces(pieces.joined()) == noSpaces(translation))
    }
}
