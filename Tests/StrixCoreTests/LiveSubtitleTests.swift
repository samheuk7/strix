import Foundation
import Testing
@testable import StrixCore

@Suite("LiveSubtitle")
struct LiveSubtitleTests {
    private func seg(_ s: Double, _ e: Double, _ text: String) -> RawSegment {
        RawSegment(start: s, end: e, text: text, tokens: [], avgProb: 0.9, noSpeechProb: 0.05)
    }

    @Test func makesCueFromSegment() {
        let cue = LiveSubtitle.cue(from: seg(12, 14.5, "  안녕하세요 "), language: "ko", soundTags: false, filterHallucinations: true)
        #expect(cue?.text == "안녕하세요")
        #expect(cue?.start == 12)
        #expect(cue?.end == 14.5)
    }

    @Test func skipsEmptyNoiseAndHallucinations() {
        #expect(LiveSubtitle.cue(from: seg(0, 1, "♪♪"), language: "ko", soundTags: false, filterHallucinations: true) == nil)
        #expect(LiveSubtitle.cue(from: seg(0, 1, "시청해주셔서 감사합니다"), language: "ko", soundTags: false, filterHallucinations: true) == nil)
        #expect(LiveSubtitle.cue(from: seg(0, 1, "시청해주셔서 감사합니다"), language: "ko", soundTags: false, filterHallucinations: false) != nil)
        #expect(LiveSubtitle.cue(from: seg(3, 3, "말"), language: "ko", soundTags: false, filterHallucinations: true) == nil)
    }

    @Test func keepsSoundTagsWhenSDHIsOn() {
        let cue = LiveSubtitle.cue(from: seg(0, 2, "♪♪"), language: "ko", soundTags: true, filterHallucinations: true)
        #expect(cue?.text == "[음악]")
    }

    @Test func insertsInStartOrderAndReplacesSameStart() {
        var cues: [Cue] = []
        LiveSubtitle.insert(Cue(start: 10, end: 12, text: "b"), into: &cues)
        LiveSubtitle.insert(Cue(start: 2, end: 4, text: "a"), into: &cues)
        LiveSubtitle.insert(Cue(start: 20, end: 22, text: "c"), into: &cues)
        #expect(cues.map(\.text) == ["a", "b", "c"])

        LiveSubtitle.insert(Cue(start: 10.02, end: 12.5, text: "b2"), into: &cues)
        #expect(cues.map(\.text) == ["a", "b2", "c"])
    }
}

@Suite("LiveSubtitle — pieces ahead of the playhead")
struct LivePieceTests {
    typealias Span = LiveSubtitle.Span

    @Test func firstPieceAtPlayheadIsShort() {
        #expect(LiveSubtitle.nextPiece(playhead: 0, covered: [], duration: 600) == Span(start: 0, end: 4))
        #expect(LiveSubtitle.nextPiece(playhead: 125, covered: [], duration: 600) == Span(start: 125, end: 129))
    }

    @Test func laterPiecesAreFullLength() {
        let covered = [Span(start: 0, end: 4)]
        #expect(LiveSubtitle.nextPiece(playhead: 0.5, covered: covered, duration: 600) == Span(start: 4, end: 14))
        let more = covered + [Span(start: 4, end: 14)]
        #expect(LiveSubtitle.nextPiece(playhead: 2, covered: more, duration: 600) == Span(start: 14, end: 24))
    }

    @Test func fillsAheadThenWaits() {
        let covered = [Span(start: 0, end: 4), Span(start: 4, end: 14), Span(start: 14, end: 24),
                       Span(start: 24, end: 34), Span(start: 34, end: 44)]
        #expect(LiveSubtitle.nextPiece(playhead: 3, covered: covered, duration: 600) == nil)
        #expect(LiveSubtitle.nextPiece(playhead: 10, covered: covered, duration: 600) == Span(start: 44, end: 54))
    }

    @Test func seekStartsShortAtNewSpotAndStopsBeforeCoveredSpan() {
        let covered = [Span(start: 0, end: 44)]
        #expect(LiveSubtitle.nextPiece(playhead: 300, covered: covered, duration: 600) == Span(start: 300, end: 304))
        // Seeking back to just before a covered span: the piece ends where the span begins.
        let ahead = [Span(start: 302, end: 312)]
        #expect(LiveSubtitle.nextPiece(playhead: 300, covered: ahead, duration: 600) == Span(start: 300, end: 302))
    }

    @Test func stopsAtEndOfVideo() {
        #expect(LiveSubtitle.nextPiece(playhead: 595, covered: [], duration: 600) == Span(start: 595, end: 599))
        #expect(LiveSubtitle.nextPiece(playhead: 597, covered: [], duration: 600) == Span(start: 597, end: 600))
        #expect(LiveSubtitle.nextPiece(playhead: 599.9, covered: [], duration: 600) == nil)
        #expect(LiveSubtitle.nextPiece(playhead: 595, covered: [Span(start: 595, end: 600)], duration: 600) == nil)
    }

    @Test func startsAheadByProcessingTime() {
        // Recognizing takes ~3 s: the first piece starts 3 s ahead so its lines arrive in time.
        #expect(LiveSubtitle.nextPiece(playhead: 100, covered: [], duration: 600, lead: 3) == Span(start: 103, end: 107))
        // Covered up to 101 but that's inside the lead: jump ahead, don't fill the past.
        #expect(LiveSubtitle.nextPiece(playhead: 100, covered: [Span(start: 90, end: 101)], duration: 600, lead: 3)
                == Span(start: 103, end: 107))
        // Covered well past the lead: continue right after it with a full piece.
        #expect(LiveSubtitle.nextPiece(playhead: 100, covered: [Span(start: 90, end: 110)], duration: 600, lead: 3)
                == Span(start: 110, end: 120))
    }

    @Test func coverage() {
        let covered = [Span(start: 10, end: 20)]
        #expect(LiveSubtitle.isCovered(15, by: covered))
        #expect(!LiveSubtitle.isCovered(20, by: covered))
        #expect(!LiveSubtitle.isCovered(5, by: covered))
    }
}

@Suite("LiveSubtitle — per-Mac tuning")
struct LiveTuningTests {
    @Test func audioContextFollowsPieceLength() {
        #expect(LiveSubtitle.audioContext(forSeconds: 0) == 0)
        #expect(LiveSubtitle.audioContext(forSeconds: 3) == 256)       // floor
        #expect(LiveSubtitle.audioContext(forSeconds: 4) == 320)       // 200 + 64 → 264 → 320
        #expect(LiveSubtitle.audioContext(forSeconds: 10) == 576)      // 500 + 64 → 564 → 576
        #expect(LiveSubtitle.audioContext(forSeconds: 40) == 1500)     // never past the full window
    }

    @Test func appleSiliconUsesGPUAndPerformanceCores() {
        let t = LiveSubtitle.tuning(appleSilicon: true, gpuFamilyApple7: true, performanceCores: 4, physicalCores: 8)
        #expect(t.useGPU)
        #expect(t.threads == 4)
        #expect(t.firstLength == 3)
        let big = LiveSubtitle.tuning(appleSilicon: true, gpuFamilyApple7: true, performanceCores: 12, physicalCores: 16)
        #expect(big.threads == 8)
    }

    @Test func intelStaysOnCPUAndLeavesACoreForPlayback() {
        let i9 = LiveSubtitle.tuning(appleSilicon: false, gpuFamilyApple7: false, performanceCores: 8, physicalCores: 8)
        #expect(!i9.useGPU)
        #expect(i9.threads == 7)
        #expect(i9.families.first == "small")
        let dualCore = LiveSubtitle.tuning(appleSilicon: false, gpuFamilyApple7: false, performanceCores: 2, physicalCores: 2)
        #expect(dualCore.threads == 2)
        #expect(dualCore.families.first == "base")
    }
}

@Suite("LiveSubtitle — lines follow the sound")
struct LiveTimingTests {
    /// 16 kHz samples: silence, then a tone from `on` to `off` seconds, then silence up to `total`.
    func audio(total: Double, on: Double, off: Double) -> [Float] {
        let n = Int(total * 16_000)
        return (0..<n).map { i in
            let t = Double(i) / 16_000
            return t >= on && t < off ? Float(sin(t * 2 * .pi * 220) * 0.3) : 0.001
        }
    }

    @Test func lineStartsWhenSpeechStarts() {
        let e = LiveSubtitle.frameEnergies(audio(total: 6, on: 2.0, off: 4.0))
        let th = LiveSubtitle.speechThreshold(e)
        let r = LiveSubtitle.tighten(start: 0, end: 5.5, energies: e, threshold: th)
        #expect(abs(r.start - 1.9) < 0.1)   // whisper said 0.0; speech starts at 2.0 (0.1 s lead-in)
        #expect(abs(r.end - 4.35) < 0.1)
    }

    @Test func keepsTimesWhenThereIsNoSound() {
        let e = LiveSubtitle.frameEnergies(audio(total: 4, on: 10, off: 11))
        let r = LiveSubtitle.tighten(start: 1, end: 3, energies: e, threshold: 0.5)
        #expect(r.start == 1 && r.end == 3)
    }

    @Test func cutsPieceInThePause() {
        // Speech 0–3.6 s and 4.4–8 s: the pause around 4 s is where the piece should end.
        let a = audio(total: 8, on: 0, off: 3.6) .enumerated().map { i, v in
            let t = Double(i) / 16_000
            return t >= 4.4 ? Float(sin(t * 2 * .pi * 220) * 0.3) : v
        }
        let cut = LiveSubtitle.quietestCut(energies: LiveSubtitle.frameEnergies(a), from: 2.8, to: 5.5)
        #expect(cut > 3.6 && cut < 4.4)
    }
}

@Suite("LiveSubtitle — word times")
struct LiveWordTests {
    func token(_ text: String, _ a: Double, _ b: Double) -> WordToken { WordToken(text: text, start: a, end: b, prob: 0.9) }

    @Test func usesWordTimesInsteadOfWholeSeconds() {
        let seg = RawSegment(start: 4.0, end: 8.0, text: "Hello there",
                             tokens: [token(" Hello", 4.62, 5.10), token(" there", 5.20, 5.71)], avgProb: 0.9, noSpeechProb: 0)
        let b = LiveSubtitle.wordBounds(seg)
        #expect(b?.start == 4.62)
        #expect(b?.end == 5.71)
    }

    @Test func splitsLongLineAtSentenceEnd() {
        let seg = RawSegment(start: 0, end: 10, text: "いらっしゃいませ。どうぞ。",
                             tokens: [token("いらっしゃ", 0.5, 1.2), token("いませ。", 1.2, 2.0),
                                      token("どう", 6.0, 6.6), token("ぞ。", 6.6, 7.2)], avgProb: 0.9, noSpeechProb: 0)
        let parts = LiveSubtitle.split(seg)
        #expect(parts.count == 2)
        #expect(parts[0].text == "いらっしゃいませ。")
        #expect(parts[1].start == 6.0)
    }

    @Test func keepsShortLineWhole() {
        let seg = RawSegment(start: 0, end: 3, text: "a b c d",
                             tokens: [token("a", 0, 0.5), token(" b", 0.6, 1), token(" c", 1.1, 2), token(" d", 2.1, 3)],
                             avgProb: 0.9, noSpeechProb: 0)
        #expect(LiveSubtitle.split(seg).count == 1)
    }
}
