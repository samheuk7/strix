import Foundation

/// Provisional subtitles shown in the player while a subtitle is still being made.
/// They come straight from each recognized segment, before the final cleanup and layout,
/// and are replaced by the finished file as soon as it is ready.
enum LiveSubtitle {
    /// A provisional cue for one recognized segment, or nil when it has nothing to show.
    static func cue(from seg: RawSegment, language: String, soundTags: Bool, filterHallucinations: Bool) -> Cue? {
        guard seg.end > seg.start else { return nil }
        var text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if soundTags { text = SoundTags.normalize(text, language: language) }
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        if filterHallucinations, text.count < 42 {
            let lower = text.lowercased()
            if TranscriptPostProcessor.hallucinationPhrases.contains(where: { lower.contains($0.lowercased()) }) { return nil }
        }
        return Cue(start: seg.start, end: seg.end, text: text)
    }

    /// Inserts in start order. A cue starting at (almost) the same time replaces the earlier one,
    /// since a window can report a segment again with better text.
    static func insert(_ cue: Cue, into cues: inout [Cue]) {
        var lo = 0, hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start < cue.start - 0.05 { lo = mid + 1 } else { hi = mid }
        }
        if lo < cues.count, abs(cues[lo].start - cue.start) <= 0.05 {
            cues[lo] = cue
        } else {
            cues.insert(cue, at: lo)
        }
    }
}

extension LiveSubtitle {
    /// A stretch of the video that real-time captions have recognized (or are recognizing).
    struct Span: Equatable, Codable, Sendable {
        var start: Double
        var end: Double
    }

    /// Length of a normal piece recognized ahead of the playhead.
    static let chunkLength = 10.0
    /// Length of the first piece at the playhead (on open, play or seek), so the first line shows fast.
    static let firstLength = 4.0
    static let lookahead = 40.0

    /// True when `position` lies in a recognized span.
    static func isCovered(_ position: Double, by spans: [Span]) -> Bool {
        spans.contains { $0.start - 0.05 <= position && position < $0.end }
    }

    /// The next piece to recognize: starts at the first point at or after the playhead that no span
    /// covers. A piece that starts right at the playhead is short (`firstLength`) so captions appear
    /// quickly; pieces further ahead are `chunkLength`. A piece never overlaps a span after it.
    /// nil when everything up to `lookahead` seconds ahead (or the end) is covered.
    /// `lead` is how far the playhead moves while one piece is recognized: a piece is never started
    /// closer to the playhead than that, or its lines would come back after their moment has passed.
    static func nextPiece(playhead: Double, covered: [Span], duration: Double, lead: Double = 0,
                          firstLength: Double = firstLength, chunkLength: Double = chunkLength,
                          lookahead: Double = lookahead) -> Span? {
        guard duration > 0, chunkLength > 0, firstLength > 0 else { return nil }
        let p = min(max(0, playhead), duration)
        let lead = max(0, lead)
        let sorted = covered.sorted { $0.start < $1.start }
        func firstGap(from t: Double) -> Double {
            var g = t
            for span in sorted where span.start - 0.05 <= g && span.end > g { g = span.end }
            return g
        }
        var gap = firstGap(from: p)
        if gap < p + lead { gap = firstGap(from: p + lead) }
        guard gap < duration - 0.25, gap <= p + lead + lookahead else { return nil }
        let length = gap - p < lead + 1 ? firstLength : chunkLength
        var end = min(duration, gap + length)
        if let next = sorted.first(where: { $0.start > gap + 0.05 }) { end = min(end, next.start) }
        // Don't leave a sliver under a second at the end of the file.
        if duration - end < 1 { end = duration }
        return Span(start: gap, end: end)
    }
}

extension LiveSubtitle {
    /// Encoder window for a piece of `seconds` audio: its own length plus a little margin, in whisper's
    /// 50-frames-per-second units, rounded up to 64 and kept between 256 and the full 1500 (30 s).
    static func audioContext(forSeconds seconds: Double) -> Int {
        guard seconds > 0 else { return 0 }
        let frames = Int((seconds * 50).rounded(.up)) + 64
        let rounded = (frames + 63) / 64 * 64
        return min(1500, max(256, rounded))
    }

    /// How real-time captions run on this Mac.
    struct Tuning: Equatable, Sendable {
        /// Run on the GPU (Metal). Only Apple Silicon: on Intel Macs Metal is slower than the CPU here.
        var useGPU: Bool
        var threads: Int
        /// Model families to try, fastest-acceptable first.
        var families: [String]
        /// Length of the first piece at the playhead.
        var firstLength: Double
    }

    /// Picks settings from the hardware: Apple Silicon uses the GPU and its performance cores;
    /// Intel uses physical cores (one is left for playback), and older Intel Macs start on a smaller model.
    static func tuning(appleSilicon: Bool, gpuFamilyApple7: Bool, performanceCores: Int, physicalCores: Int) -> Tuning {
        if appleSilicon {
            let p = max(2, performanceCores)
            return Tuning(useGPU: gpuFamilyApple7, threads: min(8, max(4, p)),
                          families: ["small", "base", "tiny"], firstLength: 3)
        }
        let c = max(2, physicalCores)
        let threads = min(8, max(2, c - 1))
        let families = c >= 6 ? ["small", "base", "tiny"] : ["base", "small", "tiny"]
        return Tuning(useGPU: false, threads: threads, families: families, firstLength: 4)
    }
}

extension LiveSubtitle {
    /// Loudness (RMS) per 20 ms frame of 16 kHz audio.
    static let frameSeconds = 0.02

    static func frameEnergies(_ samples: [Float], sampleRate: Int = 16_000) -> [Float] {
        let n = max(1, Int(Double(sampleRate) * frameSeconds))
        var out: [Float] = []
        out.reserveCapacity(samples.count / n + 1)
        var i = 0
        while i < samples.count {
            let j = min(samples.count, i + n)
            var sum: Float = 0
            for k in i..<j { sum += samples[k] * samples[k] }
            out.append((sum / Float(j - i)).squareRoot())
            i = j
        }
        return out
    }

    /// Level that counts as sound: well above this piece's quiet floor (its 10th-percentile frame).
    static func speechThreshold(_ energies: [Float]) -> Float {
        guard !energies.isEmpty else { return 0.01 }
        let sorted = energies.sorted()
        let floor = sorted[min(sorted.count - 1, sorted.count / 10)]
        return max(0.006, floor * 2.5)
    }

    /// Moves a line's start to where sound actually begins and its end to where it stops (whisper often
    /// starts a line at the very beginning of a piece, so it would show before anyone speaks).
    /// Times are in seconds from the piece start. Keeps the line at least 0.8 s long.
    static func tighten(start: Double, end: Double, energies: [Float], threshold: Float,
                        earliest: Double? = nil) -> (start: Double, end: Double) {
        guard end > start, !energies.isEmpty else { return (start, end) }
        let f = frameSeconds
        // How far back the start may move: whisper's times can be a whole second off, but never into the line before.
        let floorTime = max(0, earliest ?? (start - 0.6))
        let lo = max(0, Int(max(floorTime, start - 0.2) / f)), hi = min(energies.count - 1, Int(end / f))
        guard lo <= hi else { return (start, end) }
        guard var first = (lo...hi).first(where: { energies[$0] >= threshold }),
              let last = (lo...hi).last(where: { energies[$0] >= threshold }) else { return (start, end) }
        // The first loud frame is usually a stressed syllable: step back while the sound is still rising
        // out of the quiet, so the line appears with the first sound of the word, not after it.
        let soft = threshold * 0.4
        let earliestFrame = max(0, Int(floorTime / f))
        while first > earliestFrame, energies[first - 1] >= soft { first -= 1 }
        let newStart = max(floorTime, Double(first) * f - 0.15)
        var newEnd = min(end + 0.3, Double(last + 1) * f + 0.35)
        if newEnd - newStart < 0.8 { newEnd = newStart + 0.8 }
        return (max(0, newStart), newEnd)
    }

    /// The quietest moment between `from` and `to` (seconds from the piece start): where to end a piece so
    /// it doesn't cut a word or sentence in half. Prefers the later of equally quiet moments.
    static func quietestCut(energies: [Float], from: Double, to: Double) -> Double {
        let f = frameSeconds
        let a = max(0, Int(from / f)), b = min(energies.count - 1, Int(to / f))
        guard a < b else { return to }
        // Average over 200 ms so a single quiet frame inside a word doesn't count as a pause.
        let span = 10
        var best = b, bestLevel = Float.greatestFiniteMagnitude
        for i in a...b {
            let s = max(0, i - span / 2), e = min(energies.count, i + span / 2)
            var sum: Float = 0
            for k in s..<e { sum += energies[k] }
            let level = sum / Float(max(1, e - s))
            if level <= bestLevel { bestLevel = level; best = i }
        }
        return Double(best) * f
    }
}

extension LiveSubtitle {
    /// Whisper's line times are often whole seconds; its word times are finer. Use the first and last
    /// word that has letters or digits (nil when there are no word times).
    static func wordBounds(_ seg: RawSegment) -> (start: Double, end: Double)? {
        let words = seg.tokens.filter { $0.text.contains(where: { $0.isLetter || $0.isNumber }) && $0.end >= $0.start }
        guard let first = words.first, let last = words.last, last.end > first.start else { return nil }
        return (max(seg.start, first.start), min(seg.end, max(last.end, first.start + 0.3)))
    }

    /// Splits a long line (several sentences said one after another) at sentence ends or pauses between
    /// words, so each part shows while it is said. Lines without word times are kept whole.
    static func split(_ seg: RawSegment, maxLength: Double = 6) -> [RawSegment] {
        guard seg.end - seg.start > maxLength, seg.tokens.count >= 4 else { return [seg] }
        // Japanese/Chinese characters can be cut across word pieces (broken bytes): then keep the line whole.
        guard !seg.tokens.contains(where: { $0.text.contains("\u{FFFD}") }) else { return [seg] }
        let enders: Set<Character> = ["。", "！", "？", ".", "!", "?", "…"]
        var parts: [RawSegment] = []
        var current: [WordToken] = []
        func flush() {
            let text = current.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if text.contains(where: { $0.isLetter || $0.isNumber }), let a = current.first, let b = current.last {
                parts.append(RawSegment(start: a.start, end: max(b.end, a.start + 0.3), text: text, tokens: current,
                                        avgProb: seg.avgProb, noSpeechProb: seg.noSpeechProb))
            }
            current = []
        }
        for (i, token) in seg.tokens.enumerated() {
            current.append(token)
            guard let first = current.first else { continue }
            let next = i + 1 < seg.tokens.count ? seg.tokens[i + 1] : nil
            let sentenceEnd = token.text.trimmingCharacters(in: .whitespaces).last.map { enders.contains($0) } ?? false
            let pause = next.map { $0.start - token.end >= 0.4 } ?? false
            let long = token.end - first.start >= 1.2
            if next != nil, long, sentenceEnd || pause { flush() }
        }
        flush()
        return parts.isEmpty ? [seg] : parts
    }
}
