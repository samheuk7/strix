import Foundation
import Testing
@testable import StrixCore

@Suite("Subtitle editing")
struct SubtitleEditingTests {
    private let ass = """
    [Script Info]
    Title: t
    [V4+ Styles]
    Format: Name, Fontname
    Style: Sign,Arial
    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Comment: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,메모
    Dialogue: 0,0:00:01.00,0:00:02.00,Sign,,0,0,0,,{\\an8\\pos(1,2)}간판, {\\i1}하나{\\i0}
    Dialogue: 1,0:00:03.00,0:00:04.00,Default,,0,0,0,,둘\\N셋
    """

    @Test func unchangedASSStaysTheSame() {
        let doc = ASSDocument(ass)
        #expect(doc.cues.map(\.text) == ["간판, 하나", "둘\n셋"])
        #expect(doc.updated(with: doc.cues) == ass)
    }

    @Test func editingASSKeepsStylesAndOtherLines() {
        let doc = ASSDocument(ass)
        var cues = doc.cues
        cues[0].text = "새 간판"
        cues[1].start = 3.5
        cues.insert(Cue(start: 2, end: 3, text: "추가"), at: 1)
        let out = doc.updated(with: cues).components(separatedBy: "\n")
        #expect(out.contains("Dialogue: 0,0:00:01.00,0:00:02.00,Sign,,0,0,0,,{\\an8\\pos(1,2)}새 간판"))
        #expect(out.contains("Dialogue: 1,0:00:03.50,0:00:04.00,Default,,0,0,0,,둘\\N셋"))
        #expect(out.contains { $0.hasPrefix("Dialogue: 0,0:00:02.00,0:00:03.00,Sign") && $0.hasSuffix("추가") })
        #expect(out.contains { $0.hasPrefix("Comment:") } && out.contains("Style: Sign,Arial"))
        cues.remove(at: 0)
        #expect(!doc.updated(with: cues).contains("간판"))
    }

    @Test func undoGroupsTypingInOneLine() {
        var cues = [Cue(start: 0, end: 1, text: "a"), Cue(start: 1, end: 2, text: "b")]
        var h = CueHistory(cues)
        var recorded = [h.record(cues, delay: 0, key: "0")]
        for t in ["ab", "abc"] { cues[0].text = t; recorded.append(h.record(cues, delay: 0, key: "0")) }
        cues[1].text = "x"
        recorded.append(h.record(cues, delay: 0, key: "1"))
        #expect(recorded == [false, true, true, true])
        let undone = [h.undo(), h.undo(), h.undo()].map { $0?.cues.map(\.text) }
        #expect(undone == [["abc", "b"], ["a", "b"], nil])
        #expect(!h.canUndo)
    }

    // MARK: 광고를 자른 영상의 자막

    @Test func subtitlesFollowTheRealLengthOfEachPart() {
        // 20초부터 남기려 했지만 키프레임이 17초에 있어 3초 더 들어간 경우
        let ranges = CutTimeline.actualRanges([TimeRange(start: 0, end: 10), TimeRange(start: 20, end: 30)], lengths: [10, 13])
        #expect(ranges == [TimeRange(start: 0, end: 10), TimeRange(start: 17, end: 30)])
        let cues = [Cue(start: 1, end: 2, text: "앞"), Cue(start: 12, end: 14, text: "광고"), Cue(start: 21, end: 22, text: "뒤")]
        let out = CutTimeline.remap(cues, keeping: ranges)
        #expect(out.map(\.text) == ["앞", "뒤"])
        #expect(out.map(\.start) == [1, 14])
    }

    // MARK: 용어집

    @Test func glossaryReplacesTheTranslatedTerm() {
        let g = [("Ann", "앤"), ("Shield", "쉴드")]
        #expect(SubtitleText.applyGlossary(g, to: "방패가 왔다", source: "The Shield is here", rendered: ["Shield": "방패"]) == "쉴드가 왔다")
        #expect(SubtitleText.applyGlossary(g, to: "방패를 들어", source: "Raise your guard", rendered: ["Shield": "방패"]) == "방패를 들어")
        #expect(SubtitleText.applyGlossary(g, to: "Ann과 Annie", source: "ann and Annie") == "앤과 Annie")
        #expect(SubtitleText.applyGlossary(g, to: "애니", source: "Annie", rendered: ["Ann": "애니"]) == "애니")
    }

    // MARK: 작업 목록

    @Test func failedAndUnreviewedJobsStayInTheList() {
        var job = Job(videoID: 1, title: "t", kind: .cutAds)
        job.state = .done
        #expect(!job.survivesRestart)
        job.cuts = [CutCandidate(start: 1, end: 5, reason: "", selected: true)]
        #expect(job.needsCutReview && job.survivesRestart)
        job.cutsApproved = true
        #expect(!job.survivesRestart)
        job.state = .failed
        #expect(job.survivesRestart)
    }
}
