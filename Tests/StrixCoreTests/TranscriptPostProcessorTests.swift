import Foundation
import Testing
@testable import StrixCore

@Suite("TranscriptPostProcessor — repeat collapse")
struct RepeatCollapseTests {
    @Test(arguments: [
        ("あああああああ", "あああ…"),          // character run
        ("no no no no no", "no no…"),           // word loop
        ("そうそうそうそう", "そうそう…"),       // unspaced unit loop
        ("hello world", "hello world"),         // untouched
        ("aaaaa", "aaaaa"),                     // 5 is below the run threshold
        ("", ""),
    ])
    func collapses(_ input: String, _ expected: String) {
        #expect(TranscriptPostProcessor.collapseRepeatsLinear(input) == expected)
    }

    @Test func handlesLongInputQuickly() {
        // A runaway loop must not blow up (the old regex version backtracked catastrophically).
        let input = String(repeating: "thank you ", count: 5_000)
        let out = TranscriptPostProcessor.collapseRepeatsLinear(input)
        #expect(out.count < 100)
    }
}

@Suite("TranscriptPostProcessor — layout")
struct LayoutTests {
    @Test func layoutRulesPerLanguage() {
        let ko = TranscriptPostProcessor.SubtitleLayoutRules.forLanguage("ko", overrideWidth: 0)
        #expect(ko.maxLineWidth == 24)
        #expect(ko.isCJK)
        let ja = TranscriptPostProcessor.SubtitleLayoutRules.forLanguage("ja", overrideWidth: 0)
        #expect(ja.maxLineWidth == 20)
        let en = TranscriptPostProcessor.SubtitleLayoutRules.forLanguage("en", overrideWidth: 0)
        #expect(en.maxLineWidth == 42)
        #expect(!en.isCJK)
        #expect(en.maxCueWidth == 84)
        // Overrides are clamped to a readable minimum.
        #expect(TranscriptPostProcessor.SubtitleLayoutRules.forLanguage("en", overrideWidth: 5).maxLineWidth == 12)
        #expect(TranscriptPostProcessor.SubtitleLayoutRules.forLanguage("en", overrideWidth: 30).maxLineWidth == 30)
    }

    @Test func displayWidthCountsWideCharsTwiceInLatinMode() {
        #expect(TranscriptPostProcessor.displayWidth("abc", isCJK: false) == 3)
        #expect(TranscriptPostProcessor.displayWidth("한국어", isCJK: false) == 6)
        #expect(TranscriptPostProcessor.displayWidth("한국어", isCJK: true) == 3)
    }

    @Test func shortTextIsOneChunk() {
        #expect(TranscriptPostProcessor.splitTextIntoChunks("Short line.", maxWidth: 40, isCJK: false) == ["Short line."])
    }

    @Test func splitsLongTextWithinWidthWithoutLosingText() {
        let text = "This is a sentence. And another one here, with more words to split up nicely."
        let chunks = TranscriptPostProcessor.splitTextIntoChunks(text, maxWidth: 20, isCJK: false)
        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { $0.count <= 20 })
        #expect(chunks.joined().filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
    }

    @Test func prefersSentenceBoundary() {
        let chunks = TranscriptPostProcessor.splitTextIntoChunks("First part here. Second part", maxWidth: 20, isCJK: false)
        #expect(chunks.first == "First part here.")
    }

    @Test func wrapLeavesShortTextAlone() {
        #expect(TranscriptPostProcessor.wrapLines("  short  ", maxLineWidth: 20, isCJK: false) == "short")
    }

    @Test(arguments: [
        ("The quick brown fox jumps over the lazy dog", "en", false),
        ("오늘은 날씨가 정말 좋아서 산책을 나가고 싶어요", "ko", true),
    ])
    func wrapsIntoAtMostTwoLines(_ text: String, _ lang: String, _ cjk: Bool) {
        let wrapped = TranscriptPostProcessor.wrapLines(text, maxLineWidth: 16, isCJK: cjk, language: lang)
        let lines = wrapped.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(wrapped.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
    }
}

@Suite("TranscriptPostProcessor — finalize")
struct FinalizeTests {
    @Test func sortsAndDropsEmpty() {
        let out = TranscriptPostProcessor.finalizeCues([
            Cue(start: 5, end: 6, text: "b"),
            Cue(start: 0, end: 1, text: "a"),
            Cue(start: 2, end: 3, text: "   \n "),
        ])
        #expect(out.map(\.text) == ["a", "b"])
    }

    @Test func mergesEchoedDuplicates() {
        let out = TranscriptPostProcessor.finalizeCues([
            Cue(start: 0, end: 1, text: "Hello."),
            Cue(start: 1.5, end: 2.5, text: "hello"),
        ])
        #expect(out.count == 1)
        #expect(out[0].end == 2.5)
    }

    @Test func keepsDuplicatesFarApart() {
        let out = TranscriptPostProcessor.finalizeCues([
            Cue(start: 0, end: 1, text: "Hello"),
            Cue(start: 10, end: 11, text: "Hello"),
        ])
        #expect(out.count == 2)
    }

    @Test func fixesZeroLengthAndOverlongCues() {
        let zero = TranscriptPostProcessor.finalizeCues([Cue(start: 1, end: 1, text: "abc")])
        #expect(zero[0].end == 2)
        let long = TranscriptPostProcessor.finalizeCues([Cue(start: 0, end: 100, text: "hi")])
        #expect(long[0].end == 5)
    }

    @Test func removesOverlaps() {
        let out = TranscriptPostProcessor.finalizeCues([
            Cue(start: 0, end: 3, text: "first"),
            Cue(start: 2, end: 4, text: "second"),
            Cue(start: 2.05, end: 5, text: "third"),
        ])
        #expect(out.count == 3)
        for (a, b) in zip(out, out.dropFirst()) {
            #expect(a.end <= b.start, "\(a.text) overlaps \(b.text)")
        }
        #expect(out.allSatisfy { $0.end > $0.start })
    }
}

@Suite("TranscriptPostProcessor — process")
struct ProcessTests {
    static func seg(_ s: Double, _ e: Double, _ text: String, avg: Double = 0.9, noSpeech: Double = 0.05) -> RawSegment {
        RawSegment(start: s, end: e, text: text, tokens: [], avgProb: avg, noSpeechProb: noSpeech)
    }

    @Test func dropsHallucinationsWhenFiltering() {
        let segs = [Self.seg(0, 2, "Real speech here."), Self.seg(3, 5, "Thank you for watching!", noSpeech: 0.5)]
        let filtered = TranscriptPostProcessor.process(segs, language: "en", filterHallucinations: true)
        #expect(filtered.map(\.text) == ["Real speech here."])
        let kept = TranscriptPostProcessor.process(segs, language: "en", filterHallucinations: false)
        #expect(kept.count == 2)
    }

    @Test func dropsPunctuationOnlyAndLowConfidenceSilence() {
        let segs = [
            Self.seg(0, 1, "..."),
            Self.seg(2, 9, "mumble mumble words", avg: 0.2),   // long + very low probability
            Self.seg(10, 11, "Okay."),
        ]
        let out = TranscriptPostProcessor.process(segs, language: "en", filterHallucinations: true)
        #expect(out.map(\.text) == ["Okay."])
    }

    @Test func coalescesShortFragments() {
        let segs = [Self.seg(0, 1, "so I think"), Self.seg(1.2, 2, "we should go.")]
        let out = TranscriptPostProcessor.process(segs, language: "en", filterHallucinations: true)
        #expect(out.count == 1)
        #expect(out[0].text == "so I think we should go.")
        #expect(out[0].start == 0)
        #expect(out[0].end == 2)
    }

    @Test func splitsLongSegmentsIntoReadableCues() {
        let long = "This is a fairly long sentence that keeps going. It has a second sentence as well, " +
            "and then a third clause that pushes it far past what fits on screen at once."
        let out = TranscriptPostProcessor.process([Self.seg(0, 12, long)], language: "en", filterHallucinations: true)
        #expect(out.count > 1)
        for cue in out {
            #expect(cue.text.split(separator: "\n").count <= 2)
        }
        for (a, b) in zip(out, out.dropFirst()) {
            #expect(a.end <= b.start)
        }
    }
}

@Suite("SubtitleCleaner")
struct SubtitleCleanerTests {
    @Test func removesNoiseAndHallucinations() {
        let input = [
            Cue(start: 0, end: 1, text: "♪♪"),
            Cue(start: 2, end: 3, text: "시청해주셔서 감사합니다"),
            Cue(start: 4, end: 5, text: "  진짜 대사  "),
        ]
        #expect(SubtitleCleaner.clean(input, filterHallucinations: true).map(\.text) == ["진짜 대사"])
        #expect(SubtitleCleaner.clean(input, filterHallucinations: false).map(\.text) == ["시청해주셔서 감사합니다", "진짜 대사"])
    }
}
