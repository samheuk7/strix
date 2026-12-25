import Foundation

struct Cue: Identifiable, Hashable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
    var translation: String? = nil
    var confidence: Double? = nil

    enum CodingKeys: String, CodingKey { case start, end, text, translation, confidence }
}

enum SubtitleFormat: String, CaseIterable, Identifiable {
    case srt, vtt, smi, ass
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }

    /// 파일 확장자에 맞는 형식 (SAMI는 smi와, SSA는 ass와 같음).
    init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "sami": self = .smi
        case "ssa": self = .ass
        default: self.init(rawValue: fileExtension.lowercased())
        }
    }
}

enum SubtitleIO {
    // MARK: Reading

    static func load(_ url: URL) throws -> [Cue] {
        let text = decode(try Data(contentsOf: url))
        switch url.pathExtension.lowercased() {
        case "smi", "sami": return parseSMI(text)
        case "ass", "ssa": return parseASS(text)
        case "vtt": return parseSRT(text) // same timing grammar once headers are skipped
        default: return parseSRT(text)
        }
    }

    /// Korean SMI files are very often CP949; Japanese files often Shift-JIS.
    static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s.replacingOccurrences(of: "\u{FEFF}", with: "") }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        let cp949 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        if let s = String(data: data, encoding: cp949) { return s }
        if let s = String(data: data, encoding: .shiftJIS) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    static func parseTimestamp(_ s: Substring) -> Double? {
        // 00:01:02,345 | 00:01:02.345 | 01:02.345
        let clean = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    static func parseSRT(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let arrow = line.range(of: "-->") {
                let startS = line[line.startIndex..<arrow.lowerBound]
                let endPart = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? ""
                if let s = parseTimestamp(startS), let e = parseTimestamp(endPart) {
                    var body: [String] = []
                    i += 1
                    while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        body.append(lines[i]); i += 1
                    }
                    let t = stripTags(body.joined(separator: "\n"))
                    if !t.isEmpty { cues.append(Cue(start: s, end: e, text: t)) }
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    static func parseSMI(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let pattern = try! NSRegularExpression(pattern: #"<sync\s+start\s*=\s*"?(\d+)"?[^>]*>(.*?)(?=<sync|</body|\z)"#,
                                               options: [.caseInsensitive, .dotMatchesLineSeparators])
        let ns = text as NSString
        var pending: (Double, String)?
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let start = (Double(ns.substring(with: m.range(at: 1))) ?? 0) / 1000
            var body = ns.substring(with: m.range(at: 2))
            body = body.replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
                .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
            let t = stripTags(body).replacingOccurrences(of: "&nbsp;", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if let p = pending, !p.1.isEmpty { cues.append(Cue(start: p.0, end: start, text: p.1)) }
            pending = (start, t)
        }
        if let p = pending, !p.1.isEmpty { cues.append(Cue(start: p.0, end: p.0 + 3, text: p.1)) }
        return cues
    }

    static func parseASS(_ text: String) -> [Cue] { ASSDocument(text).cues }

    static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Writing

    enum Content { case original, translation, bilingual }

    static func text(of c: Cue, _ content: Content) -> String {
        switch content {
        case .original: return c.text
        case .translation: return c.translation ?? c.text
        case .bilingual:
            if let t = c.translation, !t.isEmpty, t != c.text { return t + "\n" + c.text }
            return c.text
        }
    }

    static func srtTime(_ t: Double, sep: String = ",") -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, sep, ms % 1000)
    }

    static func render(_ cues: [Cue], format: SubtitleFormat, content: Content, title: String = "", fontSize: Int = 52) -> String {
        switch format {
        case .srt:
            return cues.enumerated().map { i, c in
                "\(i + 1)\n\(srtTime(c.start)) --> \(srtTime(c.end))\n\(text(of: c, content))\n"
            }.joined(separator: "\n")
        case .vtt:
            return "WEBVTT\n\n" + cues.map { c in
                "\(srtTime(c.start, sep: ".")) --> \(srtTime(c.end, sep: "."))\n\(text(of: c, content))\n"
            }.joined(separator: "\n")
        case .smi:
            var out = "<SAMI>\n<HEAD>\n<TITLE>\(escapeHTML(title))</TITLE>\n<STYLE TYPE=\"text/css\">\n<!--\nP { margin-left:8pt; margin-right:8pt; margin-bottom:2pt; margin-top:2pt; text-align:center; font-size:14pt; font-family:sans-serif; color:white; }\n.KRCC { Name:Korean; lang:ko-KR; SAMIType:CC; }\n-->\n</STYLE>\n</HEAD>\n<BODY>\n"
            for c in cues {
                let body = escapeHTML(text(of: c, content)).replacingOccurrences(of: "\n", with: "<br>")
                out += "<SYNC Start=\(Int(c.start * 1000))><P Class=KRCC>\(body)\n"
                out += "<SYNC Start=\(Int(c.end * 1000))><P Class=KRCC>&nbsp;\n"
            }
            return out + "</BODY>\n</SAMI>\n"
        case .ass:
            var out = """
            [Script Info]
            Title: \(title)
            ScriptType: v4.00+
            PlayResX: 1920
            PlayResY: 1080
            WrapStyle: 0

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
            Style: Default,Apple SD Gothic Neo,\(fontSize),&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,3,1,2,60,60,50,1
            Style: Orig,Apple SD Gothic Neo,\(Int(Double(fontSize) * 0.7)),&H00D0D0D0,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,1,2,60,60,50,1

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

            """
            for c in cues {
                let line: String
                if content == .bilingual, let t = c.translation, !t.isEmpty {
                    line = t.replacingOccurrences(of: "\n", with: "\\N") + "\\N{\\rOrig}" + c.text.replacingOccurrences(of: "\n", with: "\\N")
                } else {
                    line = text(of: c, content).replacingOccurrences(of: "\n", with: "\\N")
                }
                out += "Dialogue: 0,\(ASSDocument.time(c.start)),\(ASSDocument.time(c.end)),Default,,0,0,0,,\(line)\n"
            }
            return out
        }
    }

    /// Contents of a subtitle file in another format (the same format is kept as it is, styles included).
    static func converted(_ url: URL, to format: SubtitleFormat, title: String = "") throws -> Data {
        if url.pathExtension.lowercased() == format.rawValue { return try Data(contentsOf: url) }
        return Data(render(try load(url), format: format, content: .original, title: title).utf8)
    }

    static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: Sidecar discovery

    /// Finds subtitle files next to a video: "Movie.srt", "Movie.ko.srt", "Movie.eng.smi", …
    /// Files that belong to another video in the folder ("10.srt" for "1.mp4") are left out.
    static func sidecars(for videoPath: String) -> [URL] {
        let url = URL(fileURLWithPath: videoPath)
        let dir = url.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return SidecarIndex(names: names).subtitles(of: url.lastPathComponent).map { dir.appendingPathComponent($0) }
    }

    /// Flags that may follow the language in a subtitle file name ("Movie.ko.sdh.srt", "Movie.en.forced.srt").
    static let fileNameFlags: Set<String> = ["sdh", "cc", "forced", "strix", "default"]

    /// "Movie.ko.sdh.srt" / "Movie.en.cc.srt" → subtitles for the deaf and hard of hearing.
    static func isSDH(fileName name: String) -> Bool {
        let parts = (name as NSString).deletingPathExtension.lowercased().split(separator: ".").dropFirst()
        return parts.contains("sdh") || parts.contains("cc")
    }

    static func guessLanguage(fromFileName name: String) -> String {
        var parts = (name as NSString).deletingPathExtension.lowercased().split(separator: ".")
        while parts.count > 2, let tail = parts.last, fileNameFlags.contains(String(tail)) || tail.hasPrefix("strix") { parts.removeLast() }
        guard parts.count > 1, let last = parts.last else { return "" }
        let map: [String: String] = [
            "ko": "ko", "kor": "ko", "kr": "ko",
            "en": "en", "eng": "en", "en-us": "en", "en-gb": "en",
            "ja": "ja", "jpn": "ja", "jp": "ja",
            "zh": "zh", "chi": "zh", "chs": "zh", "zh-cn": "zh", "zh-hans": "zh",
            "cht": "zh-Hant", "zht": "zh-Hant", "tw": "zh-Hant", "zh-tw": "zh-Hant", "zh-hk": "zh-Hant", "zh-hant": "zh-Hant",
            "es": "es", "spa": "es",
            "fr": "fr", "fre": "fr", "fra": "fr",
            "de": "de", "ger": "de", "deu": "de",
            "it": "it", "ita": "it",
            "pt": "pt", "por": "pt", "pt-br": "pt",
            "ru": "ru", "rus": "ru",
            "ar": "ar", "ara": "ar", "ar-ae": "ar",
            "hi": "hi", "hin": "hi",
            "th": "th", "tha": "th",
            "vi": "vi", "vie": "vi",
            "id": "id", "ind": "id",
            "nl": "nl", "nld": "nl", "dut": "nl",
            "pl": "pl", "pol": "pl",
            "tr": "tr", "tur": "tr",
            "uk": "uk", "ukr": "uk",
        ]
        return map[String(last)] ?? ""
    }
}

// MARK: - Post-processing that makes Whisper output usable

enum SubtitleCleaner {
    /// Phrases Whisper is known to hallucinate on silence / music / non-speech.
    static var hallucinations: [String] { TranscriptPostProcessor.hallucinationPhrases }

    static func clean(_ input: [Cue], filterHallucinations: Bool) -> [Cue] {
        var out: [Cue] = []
        for var c in input {
            c.text = collapseRepeats(c.text.trimmingCharacters(in: .whitespacesAndNewlines))
            if c.text.isEmpty { continue }
            if !c.text.contains(where: { $0.isLetter || $0.isNumber }) { continue }
            if filterHallucinations {
                let lower = c.text.lowercased()
                if hallucinations.contains(where: { lower.contains($0.lowercased()) }) && c.text.count < 42 { continue }
                if let p = c.confidence, p < 0.35, c.end - c.start > 6 { continue }
            }
            out.append(c)
        }
        return TranscriptPostProcessor.finalizeCues(out)
    }

    /// O(n) repeat compressor delegated to TranscriptPostProcessor (no regex backtracking).
    static func collapseRepeats(_ s: String) -> String {
        TranscriptPostProcessor.collapseRepeatsLinear(s)
    }
}
