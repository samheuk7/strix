import Foundation
import Accelerate

/// 2-Tier Speech Segmentation:
/// - Tier 1: Neural Silero VAD via libwhisper when a Silero model (.bin) and libwhisper are available.
/// - Tier 2: Accelerate (vDSP) local-adaptive energy VAD with sliding-window noise floor and quiet-pause splitting.
///
/// Key invariant: Every output `SpeechWindow` is a single contiguous `[start, end)` slice of the original timeline,
/// eliminating cross-silence stitching and timestamp `remap()` corruption.
enum SpeechSegmenter {
    static let frameDuration: Double = 0.030  // 30 ms
    static let maxWindowDuration: Double = 150.0  // ~2.5 min max window for resumability & memory bounds
    static let softSplitTarget: Double = 90.0     // prefer natural pause split around 90s for long monologues
    static let mergeGapLimit: Double = 2.0        // only keep real silences <= 2.0s inside one contiguous window

    struct Plan: Codable, Sendable {
        var usedSileroVAD: Bool
        var windows: [SpeechWindow]
        var totalSpeech: Double { windows.reduce(0) { $0 + $1.duration } }
    }

    static func segment(
        audio: MappedAudio,
        smartVAD: Bool,
        vadModel: VADModel?,
        threads: Int,
        maxWindow: Double = maxWindowDuration,
        softSplit: Double = softSplitTarget
    ) -> Plan {
        let total = audio.duration
        guard total > 0.1 else { return Plan(usedSileroVAD: false, windows: []) }

        if !smartVAD {
            return Plan(usedSileroVAD: false, windows: uniformWindows(duration: total, step: maxWindow))
        }

        // Tier 1: Neural Silero VAD via libwhisper CShim
        if let vadModel, Tools.libwhisper != nil,
           let sileroRegions = detectWithSilero(audio: audio, vadModel: vadModel, threads: threads, softSplit: softSplit) {
            let windows = packContiguousWindows(regions: sileroRegions, totalDuration: total, energies: nil, maxWindow: maxWindow, softSplit: softSplit)
            return Plan(usedSileroVAD: true, windows: windows)
        }

        // Tier 2: vDSP local-adaptive energy VAD
        let energies = computeFrameEnergiesDB(audio: audio)
        let regions = detectLocalAdaptiveRegions(energies: energies, totalDuration: total)
        let windows = packContiguousWindows(regions: regions, totalDuration: total, energies: energies, maxWindow: maxWindow, softSplit: softSplit)
        return Plan(usedSileroVAD: false, windows: windows)
    }

    // MARK: - Tier 1: Neural Silero VAD (in-process via libwhisper)

    private static func detectWithSilero(audio: MappedAudio, vadModel: VADModel, threads: Int, softSplit: Double) -> [(Double, Double)]? {
        // Load Silero VAD model once and reuse across all 10-minute blocks (~38 MB peak buffer even for 3-hour movies).
        guard let vctx = strix_whisper_vad_open(vadModel.url.path, Int32(max(1, threads))) else { return nil }
        defer { strix_whisper_vad_close(vctx) }

        let blockSec: Double = 600.0
        var all: [(Double, Double)] = []
        var offset = 0.0
        let maxSegsPerBlock = 2048
        var starts = [Float](repeating: 0, count: maxSegsPerBlock)
        var ends = [Float](repeating: 0, count: maxSegsPerBlock)

        while offset < audio.duration {
            let end = min(audio.duration, offset + blockSec)
            let samples = audio.readFloatSamples(start: offset, end: end)
            if samples.isEmpty { break }
            let count: Int32 = samples.withUnsafeBufferPointer { sBuf in
                starts.withUnsafeMutableBufferPointer { stBuf in
                    ends.withUnsafeMutableBufferPointer { enBuf in
                        strix_whisper_vad_detect_with_ctx(
                            vctx,
                            sBuf.baseAddress,
                            Int32(sBuf.count),
                            0.50,
                            250,
                            350,
                            Float(softSplit),
                            250,
                            stBuf.baseAddress,
                            enBuf.baseAddress,
                            Int32(maxSegsPerBlock)
                        )
                    }
                }
            }
            if count < 0 { return nil }
            for i in 0..<Int(count) {
                let a = max(0, offset + Double(starts[i]))
                let b = min(audio.duration, offset + Double(ends[i]))
                if b - a >= 0.2 { all.append((a, b)) }
            }
            offset = end
        }
        return all
    }

    // MARK: - Tier 2: vDSP Local-Adaptive Energy VAD

    /// Computes RMS energy in dBFS per 30 ms frame using Accelerate vDSP_rmsqv.
    static func computeFrameEnergiesDB(audio: MappedAudio) -> [Float] {
        let frameSamples = Int(Double(MappedAudio.sampleRate) * frameDuration) // 480
        guard frameSamples > 0 else { return [] }
        let totalFrames = audio.totalSamples / frameSamples
        guard totalFrames > 0 else { return [] }

        var energies = [Float](repeating: -100, count: totalFrames)
        let blockFrames = 4096 // ~122 seconds per block
        var frameIdx = 0

        while frameIdx < totalFrames {
            let count = min(blockFrames, totalFrames - frameIdx)
            let startSec = Double(frameIdx) * frameDuration
            let endSec = Double(frameIdx + count) * frameDuration
            let samples = audio.readFloatSamples(start: startSec, end: endSec)
            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let availFrames = min(count, buf.count / frameSamples)
                for k in 0..<availFrames {
                    var rms: Float = 0
                    vDSP_rmsqv(base.advanced(by: k * frameSamples), 1, &rms, vDSP_Length(frameSamples))
                    energies[frameIdx + k] = 20.0 * log10f(max(rms, 1e-5))
                }
            }
            frameIdx += count
        }
        return energies
    }

    /// Detects speech regions using a 60-second sliding-window 15th-percentile noise floor
    /// (immune to loud intros, scene BGM shifts, and quiet dialogues).
    static func detectLocalAdaptiveRegions(energies: [Float], totalDuration: Double) -> [(Double, Double)] {
        guard !energies.isEmpty else { return [] }
        let n = energies.count
        let halfWin = Int(30.0 / frameDuration) // 60s total window (±30s)
        let stride = Int(2.0 / frameDuration)   // re-estimate floor every 2s for speed

        // Compute coarse local floor estimates
        var thresholds = [Float](repeating: -45, count: n)
        var center = 0
        while center < n {
            let lo = max(0, center - halfWin)
            let hi = min(n, center + halfWin)
            var slice = Array(energies[lo..<hi])
            slice.sort()
            let p15 = slice[Int(Double(slice.count - 1) * 0.15)]
            let p90 = slice[Int(Double(slice.count - 1) * 0.90)]
            // Adaptive threshold: above local noise floor, bounded below by -52 dB and never higher than p90 - 4 dB
            let rawThresh = max(p15 + 8.0, -52.0)
            let thresh = min(rawThresh, max(-52.0, p90 - 4.0))
            let fillEnd = min(n, center + stride)
            for i in center..<fillEnd { thresholds[i] = thresh }
            center = fillEnd
        }

        // Hysteresis thresholding (onset: thresh, hold: thresh - 3 dB) to prevent choppy word endings
        var rawRegions: [(Double, Double)] = []
        var activeStart: Int?
        for i in 0..<n {
            let e = energies[i]
            let t = thresholds[i]
            if activeStart == nil {
                if e > t { activeStart = i }
            } else {
                if e < t - 3.0 {
                    rawRegions.append((Double(activeStart!) * frameDuration, Double(i) * frameDuration))
                    activeStart = nil
                }
            }
        }
        if let s = activeStart {
            rawRegions.append((Double(s) * frameDuration, min(totalDuration, Double(n) * frameDuration)))
        }

        // Merge short gaps (< 0.7s), filter blips (< 0.25s), pad edges (±0.25s)
        var merged: [(Double, Double)] = []
        for r in rawRegions {
            if let last = merged.last, r.0 - last.1 < 0.70 {
                merged[merged.count - 1].1 = r.1
            } else {
                merged.append(r)
            }
        }
        let padded = merged
            .filter { $0.1 - $0.0 >= 0.25 }
            .map { (max(0, $0.0 - 0.25), min(totalDuration, $0.1 + 0.25)) }

        // Resolve any overlaps introduced by padding
        var clean: [(Double, Double)] = []
        for r in padded {
            if let last = clean.last, r.0 <= last.1 {
                clean[clean.count - 1].1 = max(last.1, r.1)
            } else {
                clean.append(r)
            }
        }
        return clean
    }

    // MARK: - Contiguous Window Packing (Zero Stitching, Quiet-Pause Splitting)

    /// Packs speech regions into contiguous timeline windows.
    /// Adjacent regions separated by <= `mergeGapLimit` (2.0s) are coalesced into one contiguous window
    /// up to `maxWindowDuration`; longer gaps start a fresh window with `resetContext = true`.
    /// Long continuous regions (> `softSplitTarget`) are split at the quietest pause rather than hard-cutting mid-word.
    static func packContiguousWindows(
        regions: [(Double, Double)],
        totalDuration: Double,
        energies: [Float]?,
        maxWindow: Double = maxWindowDuration,
        softSplit: Double = softSplitTarget
    ) -> [SpeechWindow] {
        guard !regions.isEmpty else { return [] }

        // Step 1: Coalesce close regions (gap <= mergeGapLimit) while keeping total span <= maxWindow
        var grouped: [(start: Double, end: Double, reset: Bool)] = []
        for r in regions {
            if let last = grouped.last {
                let gap = r.0 - last.end
                if gap <= mergeGapLimit && (r.1 - last.start) <= maxWindow {
                    grouped[grouped.count - 1].end = r.1
                    continue
                }
                grouped.append((r.0, r.1, gap > mergeGapLimit))
            } else {
                grouped.append((r.0, r.1, true))
            }
        }

        // Step 2: Split any overly long contiguous span at the quietest local pause
        var out: [SpeechWindow] = []
        for g in grouped {
            var cur = g.start
            var isFirst = true
            while g.end - cur > maxWindow {
                let cut = findQuietSplit(from: cur, target: cur + softSplit, maxEnd: cur + maxWindow, energies: energies)
                out.append(SpeechWindow(index: out.count, start: cur, end: cut, resetContext: isFirst ? g.reset : false))
                cur = cut
                isFirst = false
            }
            if g.end - cur >= 0.2 {
                out.append(SpeechWindow(index: out.count, start: cur, end: min(totalDuration, g.end), resetContext: isFirst ? g.reset : false))
            }
        }
        return out
    }

    /// Searches `[target - 10s, min(maxEnd, target + 10s)]` for the quietest 150 ms dip to split between sentences.
    private static func findQuietSplit(from start: Double, target: Double, maxEnd: Double, energies: [Float]?) -> Double {
        guard let energies, !energies.isEmpty else { return min(target, maxEnd) }
        let searchStart = max(start + 15.0, target - 10.0)
        let searchEnd = min(maxEnd - 2.0, target + 10.0)
        guard searchEnd > searchStart else { return min(target, maxEnd) }

        let i0 = max(0, Int(searchStart / frameDuration))
        let i1 = min(energies.count - 5, Int(searchEnd / frameDuration))
        guard i1 > i0 else { return min(target, maxEnd) }

        var bestIdx = (i0 + i1) / 2
        var bestVal: Float = .greatestFiniteMagnitude
        // 5-frame (~150 ms) moving average to avoid picking a single-frame zero-crossing glitch
        for i in i0..<i1 {
            let avg = (energies[i] + energies[i + 1] + energies[i + 2] + energies[i + 3] + energies[i + 4]) * 0.2
            if avg < bestVal {
                bestVal = avg
                bestIdx = i + 2
            }
        }
        return Double(bestIdx) * frameDuration
    }

    private static func uniformWindows(duration: Double, step: Double) -> [SpeechWindow] {
        var out: [SpeechWindow] = []
        var t = 0.0
        while t < duration {
            let e = min(duration, t + step)
            out.append(SpeechWindow(index: out.count, start: t, end: e, resetContext: out.isEmpty))
            t = e
        }
        return out
    }
}
