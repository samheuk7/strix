import Foundation
import Testing
@testable import StrixCore

@Suite("TranscriptQuality")
struct TranscriptQualityTests {
    @Test(arguments: ["、 � ガ 。", ",, 何 だ 。", "が 、 。", "で�", "。 でも", ". マ 子 。"])
    func brokenLines(_ text: String) {
        #expect(TranscriptQuality.isBrokenLine(text))
    }

    @Test(arguments: ["エレーキ書用だから40×30", "使用される証明写真は\nこちらでよろしいでしょうか", "...and then we left.",
                      "Quoi ? Non !", "그래, 알았어.", "え?なんか始まった", "[음악]", "Wait ... what?", ""])
    func normalLines(_ text: String) {
        #expect(!TranscriptQuality.isBrokenLine(text))
    }

    @Test func oneOddLineDoesNotBreakAWindow() {
        #expect(!TranscriptQuality.isBroken(["。 でも", "写真は", "以上", "よいしょ"]))
        #expect(TranscriptQuality.isBroken(["が 、 。", "です", "で�"]))
        #expect(!TranscriptQuality.isBroken([]))
    }

    @Test func warnsOnlyAboutIncompleteSubtitles() {
        let dense = (0..<60).map { Cue(start: Double($0) * 10, end: Double($0) * 10 + 3, text: "대사") }
        #expect(TranscriptQuality.warning(cues: dense, duration: 600, brokenSpeechShare: 0) == nil)
        #expect(TranscriptQuality.warning(cues: dense, duration: 600, brokenSpeechShare: 0.1)?.contains("10%") == true)
        #expect(TranscriptQuality.warning(cues: Array(dense.prefix(2)), duration: 600, brokenSpeechShare: 0)?.contains("2줄") == true)
    }
}
