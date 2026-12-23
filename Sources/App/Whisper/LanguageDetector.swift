import Foundation

/// Pre-pass multi-point language identification on verified speech windows.
/// Runs BEFORE final model selection so `auto` + Japanese automatically routes to Kotoba-Whisper,
/// and prevents an English/musical intro from hijacking language detection for the entire video.
enum LanguageDetector {
    struct Result: Codable, Sendable {
        var language: String    // ISO code, or "auto" if ambiguous / multilingual
        var confidence: Double
    }

    static func detect(
        audio: MappedAudio,
        windows: [SpeechWindow],
        backend: WhisperBackend,
        probeModel: WhisperModel,
        threads: Int,
        priority: WhisperExecutionPriority,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?
    ) async -> Result {
        let sampleSpans = pickSampleSpans(from: windows, totalDuration: audio.duration)
        guard !sampleSpans.isEmpty else { return Result(language: "auto", confidence: 0) }

        var votes: [String: Double] = [:]
        var weightSum = 0.0

        var topHistory: [String] = []
        for span in sampleSpans {
            if Task.isCancelled { break }
            guard let probs = try? await backend.detectLanguage(
                audio: audio,
                start: span.start,
                end: span.end,
                model: probeModel,
                threads: threads,
                priority: priority,
                workDir: workDir,
                onPID: onPID
            ), !probs.isEmpty else { continue }

            let w = max(1.0, span.end - span.start)
            weightSum += w
            for (lang, p) in probs {
                votes[lang, default: 0] += Double(p) * w
            }

            if let spanBest = probs.max(by: { $0.value < $1.value }) {
                topHistory.append(spanBest.key)
                // Early exit when confidence is overwhelmingly clear (saves 1-2 full encoder passes)
                if topHistory.count == 1 && spanBest.value >= 0.96 {
                    return Result(language: spanBest.key, confidence: Double(spanBest.value))
                }
                if topHistory.count >= 2 && topHistory[0] == topHistory[1],
                   let leader = votes.max(by: { $0.value < $1.value }),
                   (leader.value / weightSum) >= 0.85 {
                    return Result(language: leader.key, confidence: leader.value / weightSum)
                }
            }
        }

        guard weightSum > 0, let best = votes.max(by: { $0.value < $1.value }) else {
            return Result(language: "auto", confidence: 0)
        }
        let confidence = best.value / weightSum
        // Require reasonable consensus; very low confidence keeps per-window auto detection for multilingual videos.
        if confidence < 0.45 {
            return Result(language: "auto", confidence: confidence)
        }
        return Result(language: best.key, confidence: confidence)
    }

    /// Picks up to 3 speech windows near 15%, 50%, 80% of speech timeline, clamped to 12 seconds each.
    static func pickSampleSpans(from windows: [SpeechWindow], totalDuration: Double) -> [(start: Double, end: Double)] {
        let usable = windows.filter { $0.duration >= 1.5 }
        guard !usable.isEmpty else {
            guard totalDuration > 1 else { return [] }
            let mid = max(0, totalDuration * 0.4)
            return [(mid, min(totalDuration, mid + 12.0))]
        }
        let fractions: [Double] = usable.count == 1 ? [0.5] : usable.count == 2 ? [0.25, 0.75] : [0.15, 0.50, 0.80]
        var seenIndices = Set<Int>()
        var spans: [(Double, Double)] = []

        for f in fractions {
            let idx = min(usable.count - 1, max(0, Int(Double(usable.count - 1) * f)))
            guard seenIndices.insert(idx).inserted else { continue }
            let w = usable[idx]
            let len = min(12.0, w.duration)
            let offset = max(0, (w.duration - len) * 0.35)
            spans.append((w.start + offset, w.start + offset + len))
        }
        return spans
    }
}
