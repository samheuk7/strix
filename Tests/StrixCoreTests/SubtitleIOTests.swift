import Foundation
import Testing
@testable import StrixCore

@Suite("SubtitleIO — timestamps")
struct TimestampTests {
    @Test func parsesHoursMinutesSecondsWithComma() throws {
        let t = try #require(SubtitleIO.parseTimestamp("00:01:02,345"))
        #expect(abs(t - 62.345) < 0.0001)
    }

    @Test func parsesMinutesSecondsWithDot() throws {
        let t = try #require(SubtitleIO.parseTimestamp("01:02.345"))
        #expect(abs(t - 62.345) < 0.0001)
    }

    @Test func ignoresSurroundingSpaces() throws {
        let t = try #require(SubtitleIO.parseTimestamp(" 01:00:00.000 "))
        #expect(t == 3600)
    }

    @Test(arguments: ["", "12", "abc", "00:xx:01,000"])
    func rejectsInvalid(_ s: String) {
        #expect(SubtitleIO.parseTimestamp(Substring(s)) == nil)
    }

    @Test func formatsSrtTime() {
        #expect(SubtitleIO.srtTime(3723.456) == "01:02:03,456")
        #expect(SubtitleIO.srtTime(3723.456, sep: ".") == "01:02:03.456")
        #expect(SubtitleIO.srtTime(0) == "00:00:00,000")
        #expect(SubtitleIO.srtTime(-5) == "00:00:00,000")
    }
}

@Suite("SubtitleIO — parsing")
struct ParsingTests {
    @Test func parsesSrt() {
        let srt = """
        1
        00:00:01,000 --> 00:00:02,500
        Hello

        2
        00:00:03,000 --> 00:00:04,000
        <i>Second</i> line
        continues here

        """
        let cues = SubtitleIO.parseSRT(srt)
        #expect(cues.count == 2)
        #expect(cues[0].start == 1.0)
        #expect(cues[0].end == 2.5)
        #expect(cues[0].text == "Hello")
        #expect(cues[1].text == "Second line\ncontinues here")
    }

    @Test func parsesSrtWithCRLF() {
        let srt = "1\r\n00:00:01,000 --> 00:00:02,000\r\nA\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nB\r\n"
        let cues = SubtitleIO.parseSRT(srt)
        #expect(cues.map(\.text) == ["A", "B"])
    }

    @Test func skipsCuesWithEmptyText() {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n<b></b>\n\n2\n00:00:03,000 --> 00:00:04,000\nkept\n"
        #expect(SubtitleIO.parseSRT(srt).map(\.text) == ["kept"])
    }

    @Test func parsesVttWithHeaderAndCueSettings() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:02.500 align:start position:10%
        First

        00:03.000 --> 00:04.000
        Second
        """
        let cues = SubtitleIO.parseSRT(vtt)
        #expect(cues.count == 2)
        #expect(cues[0].end == 2.5)
        #expect(cues[1].start == 3.0)
        #expect(cues[1].text == "Second")
    }

    @Test func parsesSmi() {
        let smi = """
        <SAMI><BODY>
        <SYNC Start=1000><P Class=KRCC>안녕<br>하세요
        <SYNC Start=3000><P Class=KRCC>&nbsp;
        <SYNC Start=5000><P Class=KRCC>마지막
        </BODY></SAMI>
        """
        let cues = SubtitleIO.parseSMI(smi)
        #expect(cues.count == 2)
        #expect(cues[0].start == 1.0)
        #expect(cues[0].end == 3.0)
        #expect(cues[0].text == "안녕\n하세요")
        // The last cue has no following SYNC, so it lasts 3 seconds.
        #expect(cues[1].start == 5.0)
        #expect(cues[1].end == 8.0)
    }

    @Test func parsesAssEventsOnly() {
        let ass = """
        [Script Info]
        Title: test

        [V4+ Styles]
        Format: Name, Fontname, Fontsize
        Style: Default,Arial,52

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:05.00,0:00:06.00,Default,,0,0,0,,Later
        Dialogue: 0,0:00:01.25,0:00:02.50,Default,,0,0,0,,Hello, {\\i1}world\\Nnext
        """
        let cues = SubtitleIO.parseASS(ass)
        #expect(cues.count == 2)
        // Sorted by start time.
        #expect(cues[0].start == 1.25)
        #expect(cues[0].end == 2.5)
        // Commas inside the text field survive; override tags are removed; \N becomes a newline.
        #expect(cues[0].text == "Hello, world\nnext")
        #expect(cues[1].text == "Later")
    }

    @Test func stripTagsRemovesMarkupAndTrims() {
        #expect(SubtitleIO.stripTags("  <font color=red>Hi</font> ") == "Hi")
    }
}

@Suite("SubtitleIO — rendering")
struct RenderingTests {
    static let cues = [
        Cue(start: 1.5, end: 4.0, text: "First line\nsecond line"),
        Cue(start: 5.0, end: 7.25, text: "Next"),
    ]

    @Test func srtRoundTrip() {
        let out = SubtitleIO.render(Self.cues, format: .srt, content: .original)
        #expect(out.hasPrefix("1\n00:00:01,500 --> 00:00:04,000\nFirst line\nsecond line\n"))
        let back = SubtitleIO.parseSRT(out)
        #expect(back.map(\.start) == Self.cues.map(\.start))
        #expect(back.map(\.end) == Self.cues.map(\.end))
        #expect(back.map(\.text) == Self.cues.map(\.text))
    }

    @Test func vttRoundTrip() {
        let out = SubtitleIO.render(Self.cues, format: .vtt, content: .original)
        #expect(out.hasPrefix("WEBVTT\n\n00:00:01.500 --> 00:00:04.000\n"))
        let back = SubtitleIO.parseSRT(out)
        #expect(back.map(\.text) == Self.cues.map(\.text))
        #expect(back.map(\.end) == Self.cues.map(\.end))
    }

    @Test func smiRoundTrip() {
        let out = SubtitleIO.render(Self.cues, format: .smi, content: .original, title: "T")
        let back = SubtitleIO.parseSMI(out)
        #expect(back.map(\.text) == Self.cues.map(\.text))
        #expect(back.map(\.start) == Self.cues.map(\.start))
        #expect(back.map(\.end) == Self.cues.map(\.end))
    }

    @Test func assRoundTrip() {
        let out = SubtitleIO.render(Self.cues, format: .ass, content: .original, title: "T")
        let back = SubtitleIO.parseASS(out)
        #expect(back.map(\.text) == Self.cues.map(\.text))
        #expect(back.map(\.start) == Self.cues.map(\.start))
        #expect(back.map(\.end) == Self.cues.map(\.end))
    }

    @Test func contentSelection() {
        var c = Cue(start: 0, end: 1, text: "原文")
        #expect(SubtitleIO.text(of: c, .translation) == "原文")   // falls back to the original
        #expect(SubtitleIO.text(of: c, .bilingual) == "原文")
        c.translation = "번역"
        #expect(SubtitleIO.text(of: c, .original) == "原文")
        #expect(SubtitleIO.text(of: c, .translation) == "번역")
        #expect(SubtitleIO.text(of: c, .bilingual) == "번역\n原文")
        c.translation = "原文"
        #expect(SubtitleIO.text(of: c, .bilingual) == "原文")    // no duplicate line
    }

    @Test func smiEscapesHtml() {
        #expect(SubtitleIO.escapeHTML("a < b & c > d") == "a &lt; b &amp; c &gt; d")
    }
}

@Suite("SubtitleIO — files")
struct FileTests {
    @Test func decodesUtf8AndStripsBom() {
        let data = Data("\u{FEFF}hello".utf8)
        #expect(SubtitleIO.decode(data) == "hello")
    }

    @Test func decodesCp949() throws {
        let cp949 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        let data = try #require("안녕하세요 자막".data(using: cp949))
        #expect(String(data: data, encoding: .utf8) == nil)   // really not UTF-8
        #expect(SubtitleIO.decode(data) == "안녕하세요 자막")
    }

    @Test(arguments: [
        ("Movie.ko.srt", "ko"), ("Movie.kor.smi", "ko"), ("Movie.eng.srt", "en"),
        ("Movie.zh-tw.srt", "zh-Hant"), ("Movie.jpn.ass", "ja"), ("Movie.srt", ""), ("Movie.xx.srt", ""),
    ])
    func guessesLanguageFromFileName(_ name: String, _ expected: String) {
        #expect(SubtitleIO.guessLanguage(fromFileName: name) == expected)
    }

    @Test func findsSidecarsNextToVideo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["Movie.mkv", "Movie.ko.srt", "Movie.srt", "movie.eng.SMI", "Other.srt", "Movie.txt"] {
            try Data().write(to: dir.appendingPathComponent(name))
        }
        let found = SubtitleIO.sidecars(for: dir.appendingPathComponent("Movie.mkv").path).map(\.lastPathComponent)
        #expect(Set(found) == ["Movie.ko.srt", "Movie.srt", "movie.eng.SMI"])
    }

    @Test func loadPicksParserByExtension() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cues = [Cue(start: 1, end: 2, text: "one"), Cue(start: 3, end: 4, text: "two")]
        for format in SubtitleFormat.allCases {
            let url = dir.appendingPathComponent("sample.\(format.rawValue)")
            try SubtitleIO.render(cues, format: format, content: .original).write(to: url, atomically: true, encoding: .utf8)
            let loaded = try SubtitleIO.load(url)
            #expect(loaded.map(\.text) == ["one", "two"], "format \(format.rawValue)")
        }
    }
}
