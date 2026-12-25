import Foundation

/// Text helpers that make subtitle lines translate better.
enum SubtitleText {
    /// CJK / kana / hangul characters are written without spaces between words in ja/zh.
    static func isCJK(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30FF).contains(s)      // hiragana, katakana
            || (0x3400...0x9FFF).contains(s)      // CJK ideographs
            || (0xF900...0xFAFF).contains(s)
            || (0xFF66...0xFF9F).contains(s)      // half-width katakana
            || (0x3000...0x303F).contains(s)      // CJK punctuation
    }

    /// Joins two pieces of text: no space between Japanese/Chinese characters (a layout line break inside
    /// "セラ\nピスト" must not become "セラ ピスト"), a single space otherwise.
    static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespaces)
        let b = b.trimmingCharacters(in: .whitespaces)
        guard let l = a.last, let f = b.first else { return a + b }
        return (isCJK(l) && isCJK(f)) ? a + b : a + " " + b
    }

    /// Multi-line cue text → one line for the translator.
    static func flatten(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map(String.init).reduce("") { $0.isEmpty ? $1 : join($0, $1) }
    }

    private static let sentenceEnd: Set<Character> = ["。", "！", "？", "!", "?", ".", "…", "♪", "」", "』", ")", "）", "】"]

    private static func isStandalone(_ t: String) -> Bool {
        // Sound tags like 【音楽】 / (笑) / ♪ stay on their own.
        let s = t.trimmingCharacters(in: .whitespaces)
        guard let f = s.first, let l = s.last else { return true }
        return ("【[(（♪".contains(f) && "】])）♪".contains(l))
    }

    private static let jaContinuations = ["て", "で", "が", "けど", "けれど", "ので", "から", "を", "に", "は", "と", "の", "し", "も", "って", "たら", "ても", "ながら"]

    /// Conservative: only merge when the line clearly stops mid-sentence (trailing comma, a Japanese
    /// connective particle, or a Latin line followed by a lowercase continuation).
    static func continuesSentence(_ text: String, _ next: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard let last = t.last, let first = next.trimmingCharacters(in: .whitespaces).first else { return false }
        if sentenceEnd.contains(last) { return false }
        if ",、，".contains(last) { return true }
        if isCJK(last) { return jaContinuations.contains { t.hasSuffix($0) } }
        return last.isLetter && first.isLowercase
    }

    private static let middleDots: Set<Character> = ["·", "ㆍ", "・", "･", "‧", "∙"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "）", "]", "】", "」", "』", "»"]

    /// A translation without full stops and middle dots. Kept: dots inside numbers, file names and addresses
    /// (3.5, strix.app), "...", initials (U.S., J. Smith) and the number that starts a list line ("1. ").
    static func withoutStops(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let c = Array(line)
            var out = ""
            for i in c.indices {
                // "「はい。」と" → "「はい」と": no space before a closing quote.
                if c[i] == "。", i + 1 < c.count, closers.contains(c[i + 1]), !["\"", "'"].contains(c[i + 1]) { continue }
                if middleDots.contains(c[i]) || c[i] == "。" { out.append(" "); continue }
                if c[i] == ".", isFullStop(c, at: i) { continue }
                out.append(c[i])
            }
            guard out != String(line) else { return out }
            // No doubled spaces, and none left in front of a closing quote or another mark.
            out = out.split(separator: " ").joined(separator: " ")
            return out.replacing(#/ +(["”’)）\]】」』»!?！？,、，](?:\s|$))/#) { String($0.output.1) }
        }
        let result = lines.joined(separator: "\n")
        return result.contains { !$0.isWhitespace } ? result : text
    }

    private static func isFullStop(_ c: [Character], at i: Int) -> Bool {
        if i > 0, c[i - 1] == "." { return false }
        if i + 1 < c.count, c[i + 1] == "." { return false }
        var next = i + 1
        while next < c.count, closers.contains(c[next]) { next += 1 }
        guard next == c.count || c[next].isWhitespace else { return false }
        let start = (c[..<i].lastIndex { $0.isWhitespace || "\"'“‘(（[".contains($0) } ?? -1) + 1
        let word = c[start..<i]
        let more = c[next...].contains { !$0.isWhitespace }
        if start == 0, more, !word.isEmpty, word.allSatisfy(\.isNumber) { return false }
        let parts = word.split(separator: ".", omittingEmptySubsequences: false)
        let initials = !word.isEmpty && parts.allSatisfy { $0.count == 1 && $0.allSatisfy { $0.isLetter && $0.isASCII } }
        return !(initials && (more || parts.count > 1))
    }

    struct Unit {
        var range: Range<Int>
        var cue: Cue
    }

    /// Groups consecutive cues that form one sentence (no sentence-ending mark, short gap) so the
    /// translator sees the whole sentence instead of fragments. Max 4 cues / 160 chars per unit.
    static func mergeSentences(_ cues: [Cue]) -> [Unit] {
        var units: [Unit] = []
        var i = 0
        while i < cues.count {
            var text = flatten(cues[i].text)
            var j = i + 1
            if !isStandalone(text) {
                while j < cues.count, j - i < 4 {
                    let next = flatten(cues[j].text)
                    if isStandalone(next) || cues[j].start - cues[j - 1].end > 0.8 || text.count + next.count > 160 { break }
                    if !continuesSentence(text, next) { break }
                    text = join(text, next)
                    j += 1
                }
            }
            var c = cues[i]
            c.end = cues[j - 1].end
            c.text = text
            c.translation = nil
            units.append(Unit(range: i..<j, cue: c))
            i = j
        }
        return units
    }

    /// Splits a unit's translation back over its original cues in proportion to the source text length,
    /// cutting at spaces or punctuation near the ideal point.
    static func splitTranslation(_ translation: String, over cues: ArraySlice<Cue>) -> [String] {
        let n = cues.count
        let chars = Array(translation.trimmingCharacters(in: .whitespacesAndNewlines))
        guard n > 1, chars.count > 1 else { return [translation] + Array(repeating: "", count: max(0, n - 1)) }
        let weights = cues.map { Double(max(1, flatten($0.text).count)) }
        let total = weights.reduce(0, +)
        let breakable: Set<Character> = [" ", ",", "，", "、", ".", "。", "!", "?", "！", "？", "…"]
        var cuts: [Int] = []
        var acc = 0.0
        var prev = 0
        for w in weights.dropLast() {
            acc += w
            let ideal = Int((acc / total * Double(chars.count)).rounded())
            let window = max(2, chars.count / (n * 3))
            var best = -1
            var bestDist = Int.max
            let lo = max(prev + 1, ideal - window), hi = min(chars.count - 1, ideal + window)
            for p in (lo <= hi ? lo...hi : lo...lo) where p > prev && p < chars.count {
                if breakable.contains(chars[p - 1]) || chars[p] == " " {
                    let d = abs(p - ideal)
                    if d < bestDist { best = p; bestDist = d }
                }
            }
            let cut = best > prev ? best : min(chars.count - 1, max(prev + 1, ideal))
            cuts.append(cut)
            prev = cut
        }
        var pieces: [String] = []
        var start = 0
        for c in cuts + [chars.count] {
            let end = max(start, min(c, chars.count))
            pieces.append(String(chars[start..<end]).trimmingCharacters(in: .whitespaces))
            start = end
        }
        // Never leave a cue blank when its neighbour has text: borrow the neighbour's text instead.
        for k in pieces.indices where pieces[k].isEmpty {
            pieces[k] = k > 0 ? pieces[k - 1] : (pieces.first { !$0.isEmpty } ?? translation)
        }
        return pieces
    }
}

// MARK: - 용어집

extension SubtitleText {
    /// 번역문에 용어집을 적용합니다. 기기 내 번역기는 용어집을 받지 않으므로, 용어만 따로 번역한 결과(`rendered`)를
    /// 번역문에서 찾아 지정한 번역으로 바꿉니다. 원문에 그 용어가 있는 줄만 바꿉니다.
    static func applyGlossary(_ glossary: [(String, String)], to text: String, source: String, rendered: [String: String] = [:]) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (term, wanted) in glossary.sorted(by: { $0.0.count > $1.0.count }) where !term.isEmpty && !wanted.isEmpty {
            guard range(of: term, in: source) != nil, range(of: wanted, in: result) == nil else { continue }
            for form in [term, rendered[term] ?? ""] where !form.isEmpty && (form == term || form.count > 1) {
                var changed = false
                var from = result.startIndex
                while let r = range(of: form, in: result, from: from) {
                    let at = result.distance(from: result.startIndex, to: r.lowerBound)
                    result.replaceSubrange(r, with: wanted)
                    from = result.index(result.startIndex, offsetBy: at + wanted.count)
                    changed = true
                }
                if changed { break }
            }
        }
        return result
    }

    /// 대소문자를 구별하지 않고 찾습니다. 로마자 용어는 다른 낱말의 일부("Ann"과 "Annie")면 건너뜁니다.
    private static func range(of term: String, in text: String, from: String.Index? = nil) -> Range<String.Index>? {
        func isLatin(_ c: Character?) -> Bool { c.map { $0.isASCII && $0.isLetter } ?? false }
        var start = from ?? text.startIndex
        while let r = text.range(of: term, options: .caseInsensitive, range: start..<text.endIndex) {
            let before = r.lowerBound > text.startIndex ? text[text.index(before: r.lowerBound)] : nil
            let after = r.upperBound < text.endIndex ? text[r.upperBound] : nil
            if !(isLatin(term.first) && isLatin(before)) && !(isLatin(term.last) && isLatin(after)) { return r }
            start = text.index(after: r.lowerBound)
        }
        return nil
    }
}
