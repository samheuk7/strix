import Foundation

/// ASS/SSA 자막을 고칠 때 스타일, 위치, 효과를 그대로 두고 바꾼 줄만 다시 씁니다.
struct ASSDocument {
    private struct Line {
        var cue: Cue?           // 대사가 아닌 줄은 nil
        var raw: String
        var fields: [String] = []
        var text = 0, start = 0, end = 0
    }

    private var lines: [Line] = []
    private let newline: String

    /// 시작 시각 순서의 대사. 저장할 때 id로 원래 줄을 찾습니다.
    var cues: [Cue] { lines.compactMap(\.cue).sorted { $0.start < $1.start } }

    init(_ source: String) {
        newline = source.contains("\r\n") ? "\r\n" : "\n"
        var format: [String] = []
        var inEvents = false
        for raw in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            var entry = Line(cue: nil, raw: raw)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
            } else if inEvents, line.lowercased().hasPrefix("format:") {   // [V4+ Styles] also has a Format: line
                format = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } else if inEvents, line.lowercased().hasPrefix("dialogue:") {
                let fields = line.dropFirst(9).split(separator: ",", maxSplits: max(0, format.count - 1), omittingEmptySubsequences: false)
                if let s = format.firstIndex(of: "start"), let e = format.firstIndex(of: "end"), let t = format.firstIndex(of: "text"),
                   fields.count > max(s, e, t), let start = SubtitleIO.parseTimestamp(fields[s]), let end = SubtitleIO.parseTimestamp(fields[e]) {
                    let text = Self.plain(String(fields[t]))
                    if !text.isEmpty {
                        entry.cue = Cue(start: start, end: end, text: text)
                        entry.fields = fields.map(String.init)
                        (entry.text, entry.start, entry.end) = (t, s, e)
                    }
                }
            }
            lines.append(entry)
        }
    }

    private static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
    }

    static func time(_ t: Double) -> String {
        let cs = Int((max(0, t) * 100).rounded())
        return String(format: "%d:%02d:%02d.%02d", cs / 360_000, (cs / 6000) % 60, (cs / 100) % 60, cs % 100)
    }

    private static func render(_ cue: Cue, from old: Line) -> String {
        var f = old.fields
        if old.cue?.start != cue.start { f[old.start] = time(cue.start) }
        if old.cue?.end != cue.end { f[old.end] = time(cue.end) }
        if old.cue?.text != cue.text {
            // 줄 맨 앞의 위치·스타일 지정({\an8\pos(…)})은 남김
            let lead = f[old.text].range(of: #"^(\{[^}]*\})+"#, options: .regularExpression).map { String(f[old.text][$0]) } ?? ""
            f[old.text] = lead + cue.text.replacingOccurrences(of: "\n", with: "\\N")
        }
        return "Dialogue:" + f.joined(separator: ",")
    }

    /// 고친 대사를 반영한 전체 내용. 바꾸지 않은 줄은 한 글자도 달라지지 않고, 새 줄은 바로 앞 대사의 스타일을 따릅니다.
    func updated(with edited: [Cue]) -> String {
        let old = Dictionary(lines.filter { $0.cue != nil }.map { ($0.cue!.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let firstLine = lines.first(where: { $0.cue != nil }) else { return lines.map(\.raw).joined(separator: newline) }
        let list = edited.sorted { $0.start < $1.start }
        let kept = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var added: [UUID: [String]] = [:]     // 앞 대사 → 그 뒤에 넣을 새 줄
        var head: [String] = []
        var previous: Line?
        for c in list {
            if let line = old[c.id] { previous = line; continue }
            var base = previous ?? firstLine
            base.cue = nil
            let text = Self.render(c, from: base)
            if let id = previous?.cue?.id { added[id, default: []].append(text) } else { head.append(text) }
        }
        var out: [String] = []
        for line in lines {
            guard let cue = line.cue else { out.append(line.raw); continue }
            if cue.id == firstLine.cue?.id { out += head }
            if let c = kept[cue.id] {
                out.append(c.start == cue.start && c.end == cue.end && c.text == cue.text ? line.raw : Self.render(c, from: line))
            }
            out += added[cue.id] ?? []
        }
        return out.joined(separator: newline)
    }
}

/// 자막을 고치는 동안의 실행 취소 기록.
struct CueHistory {
    private struct Step { var cues: [Cue]; var delay: Double }
    private var steps: [Step] = []
    private var current: Step
    private var lastKey = ""

    init(_ cues: [Cue] = [], delay: Double = 0) { current = Step(cues: cues, delay: delay) }

    var canUndo: Bool { !steps.isEmpty }

    /// 고친 뒤에 부릅니다. 같은 줄을 이어서 입력하는 동안은 한 번에 되돌립니다. 바뀐 것이 없으면 false.
    mutating func record(_ cues: [Cue], delay: Double, key: String) -> Bool {
        guard cues != current.cues else { return false }
        if key.isEmpty || key != lastKey || steps.isEmpty {
            steps.append(current)
            if steps.count > 100 { steps.removeFirst() }
        }
        lastKey = key
        current = Step(cues: cues, delay: delay)
        return true
    }

    mutating func undo() -> (cues: [Cue], delay: Double)? {
        guard let step = steps.popLast() else { return nil }
        current = step
        lastKey = ""
        return (step.cues, step.delay)
    }
}
