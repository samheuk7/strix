import Foundation

/// Finds recognition output that is broken rather than merely wrong.
///
/// On Intel Macs with discrete AMD graphics, Metal can return corrupted results without reporting an error.
/// The lines then look like "、 � ガ 。": undecodable bytes and stray punctuation instead of sentences.
enum TranscriptQuality {
    /// Share of broken lines from which a whole window counts as broken.
    static let brokenWindowShare = 0.3
    /// Share of the speech left broken after every retry from which the subtitle isn't worth saving.
    static let maxBrokenSpeechShare = 0.3
    /// Subtitles on screen for less than this share of the video are reported as nearly empty.
    static let sparseShare = 0.05

    private static let strayMarks: Set<Character> = [",", ".", "、", "。", "，", "．"]
    private static let badStarts: Set<Character> = [",", "、", "。", "，", "．"]

    static func isBrokenLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = t.first else { return false }
        if t.contains("\u{FFFD}") || badStarts.contains(first) { return true }
        // A comma or period standing alone between spaces. "...", "?" and "!" are left out: they are normal
        // in some languages ("Quoi ?") and in trailing-off speech.
        return t.split(whereSeparator: \.isWhitespace).contains { $0.count == 1 && strayMarks.contains($0.first!) }
    }

    /// Share of broken lines (0 when there are no lines).
    static func brokenShare(_ lines: [String]) -> Double {
        guard !lines.isEmpty else { return 0 }
        return Double(lines.filter(isBrokenLine).count) / Double(lines.count)
    }

    static func isBroken(_ lines: [String]) -> Bool { brokenShare(lines) >= brokenWindowShare }

    /// What to tell the user about a saved subtitle that is probably incomplete, nil when it looks fine.
    static func warning(cues: [Cue], duration: Double, brokenSpeechShare: Double) -> String? {
        var parts: [String] = []
        if brokenSpeechShare > 0 {
            parts.append(L("음성의 약 \(max(1, Int((brokenSpeechShare * 100).rounded())))%를 제대로 인식하지 못했습니다."))
        }
        let shown = cues.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        if duration >= 60, shown / duration < sparseShare {
            parts.append(L("자막이 거의 비어 있습니다 (\(cues.count)줄). 대사가 많은 영상이라면 다시 생성해 보세요."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
