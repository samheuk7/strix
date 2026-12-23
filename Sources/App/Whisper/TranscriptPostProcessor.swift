import Foundation
import NaturalLanguage

// MARK: - Multi-Signal Transcript Post-Processing & Subtitle Layout

enum TranscriptPostProcessor {
    /// Known Whisper silence/outro hallucination phrases.
    static let hallucinationPhrases: [String] = [
        "ご視聴ありがとうございました", "ご覧いただきありがとうございます", "チャンネル登録", "字幕作成", "字幕制作", "最後までご視聴",
        "高評価よろしくお願いします", "おやすみなさい",
        "시청해주셔서 감사합니다", "시청해 주셔서 감사합니다", "구독과 좋아요", "구독 좋아요", "MBC 뉴스", "KBS 뉴스", "한글자막", "자막 제공",
        "thank you for watching", "thanks for watching", "please subscribe", "subtitles by", "amara.org", "transcribed by",
        "字幕由", "请不吝点赞", "订阅", "明镜与点点",
    ]

    /// Converts raw segments from WhisperBackend into clean, naturally wrapped, monotonic subtitle cues.
    static func process(
        _ rawSegments: [RawSegment],
        language: String,
        filterHallucinations: Bool,
        lineLength: Int = 0,
        keepSoundTags: Bool = false
    ) -> [Cue] {
        let sorted = rawSegments.sorted { $0.start < $1.start }
        var filtered: [RawSegment] = []
        filtered.reserveCapacity(sorted.count)

        for seg in sorted {
            var text = collapseRepeatsLinear(seg.text.trimmingCharacters(in: .whitespacesAndNewlines))
            // Sound tags ([음악], [웃음] …) for viewers who can't hear; a bare "♪" line becomes [음악].
            if keepSoundTags { text = SoundTags.normalize(text, language: language) }
            guard !text.isEmpty else { continue }
            guard !isPunctuationOnly(text) else { continue }
            let isSoundTag = keepSoundTags && SoundTags.isTagOnly(text)

            // Music and laughter have a high no-speech probability by nature, so tag-only lines skip the gate.
            if filterHallucinations && !isSoundTag {
                // Stage 1: Decoder-level acoustic & probability gate
                if seg.noSpeechProb > 0.65 && seg.avgProb < 0.45 { continue }
                if seg.avgProb < 0.30 && (seg.end - seg.start) > 5.0 { continue }

                // Stage 2: Lexical hallucination gate (strict on short lines / high no-speech probability)
                let lower = text.lowercased()
                if text.count < 42,
                   hallucinationPhrases.contains(where: { lower.contains($0.lowercased()) }),
                   (seg.noSpeechProb > 0.25 || seg.avgProb < 0.85 || text.count < 24) {
                    continue
                }
            }

            var updated = seg
            updated.text = text
            filtered.append(updated)
        }

        // Stage 3: Coalesce unpunctuated short fragments separated by tiny pauses, then split & wrap with reused NLTokenizer
        let rules = SubtitleLayoutRules.forLanguage(language, overrideWidth: lineLength)
        let coalesced = coalesceFragmentSegments(filtered, rules: rules)
        let tokenizer = NLTokenizer(unit: .word)
        let nlLang: NLLanguage? = (!language.isEmpty && language != "auto" && language != "und")
            ? NLLanguage(rawValue: language)
            : nil
        var laidOut: [Cue] = []
        laidOut.reserveCapacity(coalesced.count)
        for seg in coalesced {
            laidOut += layoutSegment(seg, rules: rules, language: language, tokenizer: tokenizer, nlLanguage: nlLang)
        }

        return finalizeCues(laidOut)
    }

    /// Merges adjacent short unpunctuated fragments separated by tiny pauses (<= 0.45s) into natural sentences.
    private static func coalesceFragmentSegments(_ segments: [RawSegment], rules: SubtitleLayoutRules) -> [RawSegment] {
        guard segments.count > 1 else { return segments }
        var out: [RawSegment] = []
        out.reserveCapacity(segments.count)

        for seg in segments {
            guard var prev = out.last else {
                out.append(seg)
                continue
            }
            let gap = seg.start - prev.end
            let prevEndsHard = prev.text.last.map { hardBreaks.contains($0) } ?? false
            let joiner = (rules.isCJK && !prev.text.hasSuffix(" ") && !seg.text.hasPrefix(" ")) ? "" : " "
            let combinedText = prev.text + joiner + seg.text
            let combinedDur = seg.end - prev.start

            if !prevEndsHard,
               !SoundTags.isTagOnly(prev.text), !SoundTags.isTagOnly(seg.text),
               gap >= -0.05 && gap <= 0.45,
               combinedDur <= 5.5,
               displayWidth(combinedText, isCJK: rules.isCJK) <= rules.maxCueWidth {
                prev.end = max(prev.end, seg.end)
                prev.text = combinedText
                prev.tokens += seg.tokens
                prev.avgProb = (prev.avgProb + seg.avgProb) * 0.5
                prev.noSpeechProb = min(prev.noSpeechProb, seg.noSpeechProb)
                out[out.count - 1] = prev
            } else {
                out.append(seg)
            }
        }
        return out
    }

    // MARK: - O(n) N-gram & Character Loop Compressor (No Catastrophic Regex Backtracking)

    /// Compresses runaway Whisper token loops like "あああああああ" or "no no no no no" in O(n) time.
    static func collapseRepeatsLinear(_ input: String) -> String {
        guard !input.isEmpty else { return "" }

        // 1) Character run collapse: > 4 consecutive identical characters -> 3 + ellipsis
        var chars = Array(input)
        var collapsedChars: [Character] = []
        collapsedChars.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            var j = i + 1
            while j < chars.count && chars[j] == chars[i] { j += 1 }
            let run = j - i
            if run >= 6 && !chars[i].isWhitespace {
                collapsedChars.append(chars[i])
                collapsedChars.append(chars[i])
                collapsedChars.append(chars[i])
                collapsedChars.append("…")
            } else {
                collapsedChars.append(contentsOf: chars[i..<j])
            }
            i = j
        }
        chars = collapsedChars

        // 2) Word-level N-gram loop collapse (1..4 words repeating >= 3 times)
        let afterChars = String(chars)
        let words = afterChars.split(whereSeparator: \.isWhitespace).map(String.init)
        let afterWords = words.count >= 3 ? collapseWordLoops(words, maxN: 4, minRepeats: 3).joined(separator: " ") : afterChars

        // 3) Unspaced substring repeat collapse (e.g. CJK "そうそうそうそう")
        let unitCollapsed = collapseUnitRepeats(Array(afterWords), maxUnit: 12, minRepeats: 4)
        return String(unitCollapsed)
    }

    private static func collapseUnitRepeats(_ s: [Character], maxUnit: Int, minRepeats: Int) -> [Character] {
        var out: [Character] = []
        out.reserveCapacity(s.count)
        var i = 0
        while i < s.count {
            var matched = false
            let limit = min(maxUnit, (s.count - i) / minRepeats)
            if limit >= 2 {
                for len in 2...limit {
                    if s[i..<(i + len)].contains(where: \.isWhitespace) { continue }
                    var reps = 1
                    while i + (reps + 1) * len <= s.count {
                        var same = true
                        for k in 0..<len where s[i + k] != s[i + reps * len + k] {
                            same = false; break
                        }
                        if !same { break }
                        reps += 1
                    }
                    if reps >= minRepeats {
                        out.append(contentsOf: s[i..<(i + len)])
                        out.append(contentsOf: s[i..<(i + len)])
                        out.append("…")
                        i += reps * len
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                out.append(s[i])
                i += 1
            }
        }
        return out
    }

    private static func collapseWordLoops(_ words: [String], maxN: Int, minRepeats: Int) -> [String] {
        func norm(_ w: String) -> String {
            w.lowercased().trimmingCharacters(in: .punctuationCharacters)
        }
        var out: [String] = []
        var i = 0
        while i < words.count {
            var collapsed = false
            let maxSpan = min(maxN, (words.count - i) / minRepeats)
            if maxSpan >= 1 {
                for n in 1...maxSpan {
                    var reps = 1
                    while i + (reps + 1) * n <= words.count {
                        var equal = true
                        for k in 0..<n {
                            if norm(words[i + k]) != norm(words[i + reps * n + k]) { equal = false; break }
                        }
                        if !equal { break }
                        reps += 1
                    }
                    if reps >= minRepeats {
                        out.append(contentsOf: words[i..<(i + n)])
                        out.append(contentsOf: words[i..<(i + n)])
                        if let last = out.last, !last.hasSuffix("…") {
                            out[out.count - 1] = last + "…"
                        }
                        i += reps * n
                        collapsed = true
                        break
                    }
                }
            }
            if !collapsed {
                out.append(words[i])
                i += 1
            }
        }
        return out
    }

    private static func isPunctuationOnly(_ text: String) -> Bool {
        for ch in text {
            if ch.isLetter || ch.isNumber { return false }
        }
        return true
    }

    // MARK: - Readable Subtitle Layout

    struct SubtitleLayoutRules {
        var maxLineWidth: Int
        var maxLines: Int = 2
        var maxDuration: Double = 6.5
        var isCJK: Bool

        var maxCueWidth: Int { maxLineWidth * maxLines }

        static func forLanguage(_ lang: String, overrideWidth: Int) -> SubtitleLayoutRules {
            let code = lang.lowercased()
            let cjk = ["ko", "ja", "zh", "yue"].contains(code)
            let defaultWidth = code == "ja" || code == "zh" || code == "yue" ? 20 : (code == "ko" ? 24 : 42)
            let width = overrideWidth > 0 ? overrideWidth : defaultWidth
            return SubtitleLayoutRules(maxLineWidth: max(12, width), isCJK: cjk)
        }
    }

    private static func layoutSegment(
        _ seg: RawSegment,
        rules: SubtitleLayoutRules,
        language: String = "",
        tokenizer: NLTokenizer? = nil,
        nlLanguage: NLLanguage? = nil
    ) -> [Cue] {
        let flat = seg.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return [] }

        // Fits comfortably in a single cue -> just wrap neatly into <= 2 lines
        if displayWidth(flat, isCJK: rules.isCJK) <= rules.maxCueWidth && (seg.end - seg.start) <= rules.maxDuration {
            let wrapped = wrapLines(flat, maxLineWidth: rules.maxLineWidth, isCJK: rules.isCJK, language: language, tokenizer: tokenizer, nlLanguage: nlLanguage)
            return [Cue(start: seg.start, end: seg.end, text: wrapped, confidence: seg.avgProb)]
        }

        // Split long segment at sentence boundaries / commas / token pauses
        let parts = splitTextIntoChunks(flat, maxWidth: rules.maxCueWidth, isCJK: rules.isCJK)
        guard parts.count > 1 else {
            let wrapped = wrapLines(flat, maxLineWidth: rules.maxLineWidth, isCJK: rules.isCJK, language: language, tokenizer: tokenizer, nlLanguage: nlLanguage)
            return [Cue(start: seg.start, end: seg.end, text: wrapped, confidence: seg.avgProb)]
        }

        // Allocate timestamps using real per-token timings when available, falling back to proportional character weight
        let timedBounds = alignChunkTimings(parts: parts, tokens: seg.tokens, segStart: seg.start, segEnd: seg.end)
        var out: [Cue] = []
        for (idx, part) in parts.enumerated() {
            let (s, e) = timedBounds[idx]
            let wrapped = wrapLines(part, maxLineWidth: rules.maxLineWidth, isCJK: rules.isCJK, language: language, tokenizer: tokenizer, nlLanguage: nlLanguage)
            out.append(Cue(start: s, end: max(s + 0.35, e), text: wrapped, confidence: seg.avgProb))
        }
        return out
    }

    /// Maps each split text chunk to exact token-level `[start, end)` timestamps when tokens carry valid timings.
    private static func alignChunkTimings(
        parts: [String],
        tokens: [WordToken],
        segStart: Double,
        segEnd: Double
    ) -> [(Double, Double)] {
        let validTokens = tokens.filter { !$0.text.isEmpty && $0.end >= $0.start && $0.start >= segStart - 0.5 && $0.end <= segEnd + 0.5 }
        let totalChars = max(1, parts.reduce(0) { $0 + $1.count })
        let totalDur = max(0.8, segEnd - segStart)

        if validTokens.count >= parts.count {
            // Build normalized cumulative character positions for tokens
            var tokEntries: [(charPos: Int, start: Double, end: Double)] = []
            var pos = 0
            for t in validTokens {
                let cleaned = t.text.replacingOccurrences(of: "\n", with: " ")
                tokEntries.append((pos, t.start, t.end))
                pos += cleaned.count
            }
            if pos > 0 {
                var out: [(Double, Double)] = []
                var charCursor = 0
                for (idx, part) in parts.enumerated() {
                    let partStartPos = charCursor
                    let partEndPos = charCursor + part.count
                    charCursor = partEndPos

                    let sTime: Double
                    if idx == 0 {
                        sTime = segStart
                    } else if let match = tokEntries.last(where: { $0.charPos <= partStartPos }) {
                        sTime = max(segStart, min(segEnd, match.start))
                    } else {
                        sTime = segStart + totalDur * (Double(partStartPos) / Double(totalChars))
                    }

                    let eTime: Double
                    if idx == parts.count - 1 {
                        eTime = segEnd
                    } else if let match = tokEntries.first(where: { $0.charPos >= partEndPos }) {
                        eTime = max(sTime + 0.35, min(segEnd, match.start))
                    } else {
                        eTime = max(sTime + 0.35, min(segEnd, segStart + totalDur * (Double(partEndPos) / Double(totalChars))))
                    }
                    out.append((sTime, eTime))
                }
                // Verify monotonic sanity
                if out.count == parts.count, out.allSatisfy({ $0.1 > $0.0 }) {
                    return out
                }
            }
        }

        // Proportional character-weight fallback
        var cursor = segStart
        var out: [(Double, Double)] = []
        for (idx, part) in parts.enumerated() {
            let share = Double(part.count) / Double(totalChars)
            let nextEnd = (idx == parts.count - 1) ? segEnd : min(segEnd, cursor + max(0.5, totalDur * share))
            out.append((cursor, max(cursor + 0.35, nextEnd)))
            cursor = nextEnd
        }
        return out
    }

    static func displayWidth(_ s: String, isCJK: Bool) -> Int {
        if isCJK { return s.count }
        return s.reduce(0) { acc, ch in acc + (isEastAsianWide(ch) ? 2 : 1) }
    }

    private static func isEastAsianWide(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (0x1100...0x11FF).contains(v) || (0x3000...0x9FFF).contains(v)
            || (0xAC00...0xD7AF).contains(v) || (0xFF00...0xFFEF).contains(v)
    }

    private static let hardBreaks: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
    private static let softBreaks: Set<Character> = [",", "、", ";", ":", "，", "·", " "]

    static func splitTextIntoChunks(_ text: String, maxWidth: Int, isCJK: Bool) -> [String] {
        let chars = Array(text)
        var chunks: [String] = []
        var start = 0

        while start < chars.count {
            let remaining = String(chars[start...]).trimmingCharacters(in: .whitespaces)
            if displayWidth(remaining, isCJK: isCJK) <= maxWidth {
                if !remaining.isEmpty { chunks.append(remaining) }
                break
            }

            var end = start
            var width = 0
            var bestHard = -1
            var bestSoft = -1
            let minSplitWidth = max(4, maxWidth / 2)

            while end < chars.count && width < maxWidth {
                let ch = chars[end]
                width += isCJK ? 1 : (isEastAsianWide(ch) ? 2 : 1)
                if width >= minSplitWidth {
                    if hardBreaks.contains(ch) { bestHard = end + 1 }
                    else if softBreaks.contains(ch) { bestSoft = end + 1 }
                }
                end += 1
            }

            let splitAt = bestHard > start ? bestHard : (bestSoft > start ? bestSoft : max(start + 1, end))
            let piece = String(chars[start..<splitAt]).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty { chunks.append(piece) }
            start = splitAt
            while start < chars.count && chars[start].isWhitespace { start += 1 }
        }
        return chunks
    }

    /// Balances a cue into at most 2 lines using macOS NaturalLanguage word boundaries so CJK and Latin words never split mid-word.
    static func wrapLines(
        _ text: String,
        maxLineWidth: Int,
        isCJK: Bool,
        language: String = "",
        tokenizer reusedTokenizer: NLTokenizer? = nil,
        nlLanguage: NLLanguage? = nil
    ) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard displayWidth(clean, isCJK: isCJK) > maxLineWidth else { return clean }

        // Prefer macOS NLTokenizer word boundaries (prevents splitting Japanese/Korean/Chinese/Latin words in half)
        let tokenizer = reusedTokenizer ?? NLTokenizer(unit: .word)
        tokenizer.string = clean
        if let nlLanguage {
            tokenizer.setLanguage(nlLanguage)
        } else if !language.isEmpty && language != "auto" && language != "und" {
            tokenizer.setLanguage(NLLanguage(rawValue: language))
        }
        let targetLen = clean.count / 2
        var bestNLIdx: String.Index?
        var bestNLDist = Int.max
        tokenizer.enumerateTokens(in: clean.startIndex..<clean.endIndex) { range, _ in
            if range.lowerBound > clean.startIndex && range.lowerBound < clean.endIndex {
                let offset = clean.distance(from: clean.startIndex, to: range.lowerBound)
                let dist = abs(offset - targetLen)
                if dist < bestNLDist {
                    bestNLDist = dist
                    bestNLIdx = range.lowerBound
                }
            }
            return true
        }
        if let nlIdx = bestNLIdx {
            let line1 = String(clean[..<nlIdx]).trimmingCharacters(in: .whitespaces)
            let line2 = String(clean[nlIdx...]).trimmingCharacters(in: .whitespaces)
            if !line1.isEmpty && !line2.isEmpty {
                return line1 + "\n" + line2
            }
        }

        let chars = Array(clean)
        let target = chars.count / 2
        var bestIdx = -1
        var bestDist = Int.max

        for i in 1..<(chars.count - 1) {
            let prev = chars[i - 1]
            let ch = chars[i]
            let isBoundary: Bool
            if ch == " " {
                isBoundary = true
            } else if hardBreaks.contains(prev) || softBreaks.contains(prev) {
                isBoundary = true
            } else if isCJK && isEastAsianWide(prev) && isEastAsianWide(ch) {
                isBoundary = true
            } else {
                isBoundary = false
            }
            guard isBoundary else { continue }
            let d = abs(i - target)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }

        guard bestIdx > 0 else { return clean }
        let line1 = String(chars[0..<bestIdx]).trimmingCharacters(in: .whitespaces)
        let line2 = String(chars[bestIdx...]).trimmingCharacters(in: .whitespaces)
        guard !line1.isEmpty, !line2.isEmpty else { return clean }
        return line1 + "\n" + line2
    }

    // MARK: - Final Normalization & Strict Monotonic Non-Overlap

    static func finalizeCues(_ input: [Cue]) -> [Cue] {
        var out: [Cue] = []
        for var c in input.sorted(by: { $0.start < $1.start }) {
            let trimmed = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            c.text = trimmed

            // Merge identical or near-duplicate consecutive cues separated by < 1.8s (e.g. window boundary echo)
            if let last = out.last, c.start - last.end < 1.8 {
                let normA = last.text.replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .punctuationCharacters).lowercased()
                let normB = c.text.replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .punctuationCharacters).lowercased()
                if !normA.isEmpty && normA == normB {
                    out[out.count - 1].end = max(last.end, c.end)
                    continue
                }
            }

            if c.end <= c.start {
                c.end = c.start + max(1.0, Double(c.text.count) * 0.08)
            }
            let maxDur = max(5.0, Double(c.text.count) * 0.45 + 2.5)
            if c.end - c.start > maxDur {
                c.end = c.start + maxDur
            }
            out.append(c)
        }

        // Guarantee strict non-overlapping monotonic cue timeline: out[i].end <= out[i+1].start
        for i in 0..<max(0, out.count - 1) {
            if out[i].end > out[i + 1].start - 0.02 {
                let clampedEnd = out[i + 1].start - 0.02
                if clampedEnd > out[i].start + 0.15 {
                    out[i].end = clampedEnd
                } else {
                    out[i].end = max(out[i].start + 0.15, out[i + 1].start)
                    out[i + 1].start = out[i].end
                    if out[i + 1].end <= out[i + 1].start {
                        out[i + 1].end = out[i + 1].start + 0.5
                    }
                }
            }
        }
        return out
    }
}
