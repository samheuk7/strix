import Foundation
import Testing
@testable import StrixCore

@Suite struct SubtitleDraftTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("strix-draft-\(UUID().uuidString)", isDirectory: true)
    let cues = [Cue(start: 1, end: 2, text: "こんにちは"), Cue(start: 3, end: 4.5, text: "二行目\nです")]

    private func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    @Test func staysInsideRootUntilPublished() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = root.appendingPathComponent("pending")
        let path = try SubtitleDraft.save(root: pending, jobID: UUID(), lang: "ja", cues: cues,
                                          sdhCues: [Cue(start: 0, end: 1, text: "[音楽]")])
        let draft = try #require(SubtitleDraft(path: path, root: pending))
        #expect(draft.hasSDH)

        // 앱을 다시 켠 뒤에는 이 파일을 읽어 번역을 이어서 함
        let loaded = try SubtitleIO.load(URL(fileURLWithPath: path))
        #expect(loaded.map(\.text) == cues.map(\.text))
        #expect(loaded.map(\.start) == [1, 3])

        let out = root.appendingPathComponent("Movie.ja.srt"), sdh = root.appendingPathComponent("Movie.ja.sdh.srt")
        try draft.publish(to: out, sdhTo: sdh)
        #expect(try SubtitleIO.load(out).count == 2)
        #expect(try SubtitleIO.load(sdh).map(\.text) == ["[音楽]"])
        #expect(!exists(URL(fileURLWithPath: path).deletingLastPathComponent()))
        // 한 번 내보낸 원문은 다시 내보내지 않음
        #expect(SubtitleDraft(path: path, root: pending) == nil)
    }

    @Test func withoutSDHOnlyTheOriginalIsWritten() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = root.appendingPathComponent("pending")
        let path = try SubtitleDraft.save(root: pending, jobID: UUID(), lang: "en", cues: cues, sdhCues: [])
        let draft = try #require(SubtitleDraft(path: path, root: pending))
        let out = root.appendingPathComponent("a.en.srt"), sdh = root.appendingPathComponent("a.en.sdh.srt")
        try draft.publish(to: out, sdhTo: sdh)
        #expect(exists(out) && !exists(sdh))
    }

    @Test func failedPublishKeepsTheDraft() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = root.appendingPathComponent("pending")
        let path = try SubtitleDraft.save(root: pending, jobID: UUID(), lang: "ja", cues: cues, sdhCues: nil)
        let draft = try #require(SubtitleDraft(path: path, root: pending))
        let bad = root.appendingPathComponent("none/a.srt")
        #expect(throws: (any Error).self) { try draft.publish(to: bad, sdhTo: bad) }
        #expect(SubtitleDraft(path: path, root: pending) != nil)
    }

    @Test func ordinarySubtitlesAreNotDrafts() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Movie.ja.srt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        #expect(SubtitleDraft(path: file.path, root: root.appendingPathComponent("pending")) == nil)
    }

    @Test(arguments: SubtitleFormat.allCases) func convertsTranslatedFile(format: SubtitleFormat) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("Movie.ko.srt")
        try SubtitleIO.render(cues, format: .srt, content: .original).write(to: src, atomically: true, encoding: .utf8)
        let dst = root.appendingPathComponent("out.\(format.rawValue)")
        try SubtitleIO.converted(src, to: format).write(to: dst)
        let back = try SubtitleIO.load(dst)
        #expect(back.map(\.text) == cues.map(\.text))
        #expect(back.map(\.start) == [1, 3])
    }
}
