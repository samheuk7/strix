import Foundation
import Testing
@testable import StrixCore

@Suite("SoundTags")
struct SoundTagsTests {
    @Test(arguments: [
        ("[Music]", "ko", "[음악]"),
        ("(laughs)", "ko", "[웃음]"),
        ("*applause*", "ko", "[박수]"),
        ("(음악)", "ko", "[음악]"),
        ("【音楽】", "ja", "[音楽]"),
        ("(笑)", "ja", "[笑い]"),
        ("[MUSIC PLAYING]", "en", "[Music]"),
        ("[upbeat music]", "en-US", "[Music]"),
        ("♪♪", "ko", "[음악]"),
        ("♪ ♫", "zh", "[音乐]"),
    ])
    func normalizesKnownTags(input: String, language: String, expected: String) {
        #expect(SoundTags.normalize(input, language: language) == expected)
    }

    @Test func keepsSpeechAroundTags() {
        #expect(SoundTags.normalize("(laughs) 그건 아니죠", language: "ko") == "[웃음] 그건 아니죠")
        #expect(SoundTags.normalize("안녕하세요", language: "ko") == "안녕하세요")
    }

    @Test func leavesUnknownParenthesesAsWritten() {
        #expect(SoundTags.normalize("(작은 목소리로) 알겠어", language: "ko") == "(작은 목소리로) 알겠어")
        #expect(SoundTags.normalize("그 해는 (2020) 이었다", language: "ko") == "그 해는 (2020) 이었다")
    }

    @Test func detectsTagOnlyLines() {
        #expect(SoundTags.isTagOnly("[음악]"))
        #expect(SoundTags.isTagOnly("[웃음] [박수]"))
        #expect(!SoundTags.isTagOnly("[웃음] 그건 아니죠"))
        #expect(!SoundTags.isTagOnly("안녕"))
    }
}

@Suite("TranscriptPostProcessor — sound tags")
struct SoundTagPostProcessTests {
    private func seg(_ s: Double, _ e: Double, _ text: String, avg: Double = 0.9, noSpeech: Double = 0.05) -> RawSegment {
        RawSegment(start: s, end: e, text: text, tokens: [], avgProb: avg, noSpeechProb: noSpeech)
    }

    @Test func dropsMusicWhenOff() {
        let cues = TranscriptPostProcessor.process([seg(0, 3, "♪♪")], language: "ko", filterHallucinations: true)
        #expect(cues.isEmpty)
    }

    @Test func keepsMusicWhenOnEvenWithHighNoSpeechProbability() {
        let cues = TranscriptPostProcessor.process(
            [seg(0, 6, "[Music]", avg: 0.2, noSpeech: 0.9)],
            language: "ko", filterHallucinations: true, keepSoundTags: true
        )
        #expect(cues.map(\.text) == ["[음악]"])
    }

    @Test func doesNotMergeTagWithDialogue() {
        let cues = TranscriptPostProcessor.process(
            [seg(0, 1, "(laughs)"), seg(1.1, 2, "그건 아니죠")],
            language: "ko", filterHallucinations: true, keepSoundTags: true
        )
        #expect(cues.map(\.text) == ["[웃음]", "그건 아니죠"])
    }
}

@Suite("SDH and plain subtitles")
struct SDHSplitTests {
    @Test func dropsBlankAudioMarker() {
        #expect(SoundTags.normalize("[BLANK_AUDIO]", language: "ko") == "")
    }

    @Test func stripRemovesTagsKeepsDialogueAndParentheses() {
        #expect(SoundTags.strip("[웃음] 그건 아니죠") == "그건 아니죠")
        #expect(SoundTags.strip("[음악]") == "")
        #expect(SoundTags.strip("(작은 목소리로) 알겠어") == "(작은 목소리로) 알겠어")
        #expect(SoundTags.strip("첫 줄 [박수]\n둘째 줄") == "첫 줄\n둘째 줄")
    }

    @Test func plainCuesDropTagOnlyCuesAndKeepTimings() {
        let sdh = [
            Cue(start: 0, end: 2, text: "[음악]"),
            Cue(start: 2.5, end: 4, text: "[웃음] 그건 아니죠"),
            Cue(start: 4.2, end: 5, text: "좋아요"),
        ]
        let plain = SoundTags.plainCues(from: sdh)
        #expect(plain.map(\.text) == ["그건 아니죠", "좋아요"])
        #expect(plain.map(\.start) == [2.5, 4.2])
        #expect(plain.map(\.end) == [4, 5])
    }

    @Test(arguments: [
        ("Movie.ko.sdh.srt", "ko"),
        ("Movie.en.cc.srt", "en"),
        ("Movie.ko.sdh.strix.srt", "ko"),
        ("Movie.eng.forced.srt", "en"),
        ("Movie.ko.srt", "ko"),
        ("Movie.sdh.srt", ""),
    ])
    func readsLanguageBeforeFlags(name: String, expected: String) {
        #expect(SubtitleIO.guessLanguage(fromFileName: name) == expected)
    }

    @Test func detectsSDHFileNames() {
        #expect(SubtitleIO.isSDH(fileName: "Movie.ko.sdh.srt"))
        #expect(SubtitleIO.isSDH(fileName: "Movie.en.cc.srt"))
        #expect(!SubtitleIO.isSDH(fileName: "Movie.ko.srt"))
        #expect(!SubtitleIO.isSDH(fileName: "cc.ko.srt"))
    }
}
