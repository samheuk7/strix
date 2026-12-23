import Foundation
import AVFoundation
import Accelerate

// MARK: - Ad Scene Detection & Non-Destructive Auto-Cut
// Uses macOS native AVFoundation (AVAssetReader + AVMutableComposition + AVAssetExportSession) first,
// with optional external AI (OpenAI-compatible) refinement and ffmpeg fallback for non-native containers (MKV/AVI/WMV).

struct AdSegment: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case sponsor = "스폰서·광고 멘트"
        case aiDetected = "AI 감지 광고"
        case commercialBreak = "광고 브레이크"
    }

    var start: Double
    var end: Double
    var kind: Kind
    var reason: String
    var confidence: Double

    var duration: Double { max(0, end - start) }
}

struct TimeRange: Hashable, Sendable {
    var start: Double
    var end: Double
    var duration: Double { max(0, end - start) }
}

struct AdCutOptions: Sendable {
    /// 외부 AI API(OpenAI 호환)로 광고 구간을 한 번 더 판별
    var useAI: Bool = false
    var aiBaseURL: String = ""
    var aiKey: String = ""
    var aiModel: String = ""
    var lowPriority: Bool = false
}

enum AdDetector {
    private static let strongPatterns: [String] = [
        // Korean
        "유료 광고", "유료광고", "광고가 포함", "광고입니다", "제작 지원", "협찬을 받아",
        "오늘의 스폰서", "스폰서입니다", "할인 코드", "프로모션 코드", "쿠폰 코드",
        "더보기란 링크", "더보기란의 링크", "고정 댓글 링크", "고정댓글 링크",
        // Japanese
        "提供でお送り", "プロモーションを含みます", "案件動画", "本日のスポンサー",
        "クーポンコード", "割引コード", "概要欄のリンク", "cmの後",
        // English
        "this video is sponsored", "today's sponsor", "brought to you by",
        "word from our sponsor", "promo code", "discount code", "use code",
        "link in the description", "paid promotion",
    ]

    private static let supportPatterns: [String] = [
        // Korean
        "협찬", "스폰서", "할인", "쿠폰", "무료 체험", "링크를 통해", "더보기란", "고정 댓글", "고정댓글", "공식 홈페이지", "프로모션",
        // Japanese
        "提供", "スポンサー", "割引", "無料トライアル", "リンクから", "概要欄", "キャンペーン", "プロモーション",
        // English
        "sponsored", "sponsor", "free trial", "check out the link", "sign up using", "percent off", "% off",
    ]

    // MARK: 1) Pure Swift Subtitle Sponsor Detection (Zero External Dependencies)

    static func detectFromCues(_ cues: [Cue], videoDuration: Double) -> [AdSegment] {
        guard !cues.isEmpty else { return [] }
        let sorted = cues.sorted { $0.start < $1.start }

        struct Hit {
            var index: Int
            var start: Double
            var end: Double
            var score: Double
            var matched: String
        }

        var hits: [Hit] = []
        for (i, c) in sorted.enumerated() {
            let text = c.text.lowercased()
            var score = 0.0
            var matched = ""
            for p in strongPatterns where text.contains(p) {
                score += 1.0
                if matched.isEmpty { matched = p }
            }
            for p in supportPatterns where text.contains(p) {
                score += 0.55
                if matched.isEmpty { matched = p }
            }
            if score > 0 {
                hits.append(Hit(index: i, start: c.start, end: c.end, score: score, matched: matched))
            }
        }
        guard !hits.isEmpty else { return [] }

        var clusters: [[Hit]] = []
        for h in hits {
            if let last = clusters.last?.last, h.start - last.end <= 14.0 {
                clusters[clusters.count - 1].append(h)
            } else {
                clusters.append([h])
            }
        }

        var out: [AdSegment] = []
        for cluster in clusters {
            let totalScore = cluster.reduce(0.0) { $0 + $1.score }
            guard totalScore >= 1.0 else { continue }
            guard let first = cluster.first, let last = cluster.last else { continue }

            var startIdx = first.index
            let endIdx = last.index
            if startIdx > 0, first.start - sorted[startIdx - 1].end <= 1.0, totalScore >= 1.5 {
                let prevText = sorted[startIdx - 1].text.lowercased()
                if prevText.contains("잠깐") || prevText.contains("먼저") || prevText.contains("before we") || prevText.contains("quick word") {
                    startIdx -= 1
                }
            }
            let rawStart = max(0, sorted[startIdx].start - 0.3)
            let rawEnd = min(videoDuration > 0 ? videoDuration : sorted[endIdx].end + 0.5, sorted[endIdx].end + 0.5)
            let dur = rawEnd - rawStart
            guard dur >= 3.0 && dur <= 240.0 else { continue }

            let conf = min(0.98, 0.55 + totalScore * 0.15)
            out.append(AdSegment(
                start: rawStart,
                end: rawEnd,
                kind: .sponsor,
                reason: first.matched,
                confidence: conf
            ))
        }
        return mergeSegments(out)
    }

    // MARK: 2) Optional External AI Sponsor/Ad Refinement

    /// Uses an OpenAI-compatible API to identify subtle sponsorships, mid-roll ads, and exact start/end cue indices.
    /// Fails gracefully (returns empty) if the API is unreachable or no model is set.
    static func detectWithAI(
        cues: [Cue],
        videoDuration: Double,
        baseURL: String,
        apiKey: String,
        model: String
    ) async -> [AdSegment] {
        guard !cues.isEmpty, !model.isEmpty else { return [] }
        let client = OpenAIClient(baseURL: baseURL, apiKey: apiKey)

        let sorted = cues.sorted { $0.start < $1.start }
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "ads": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "start_idx": ["type": "integer"],
                            "end_idx": ["type": "integer"],
                            "reason": ["type": "string"],
                        ],
                        "required": ["start_idx", "end_idx", "reason"],
                    ],
                ],
            ],
            "required": ["ads"],
        ]

        let system = """
        You identify advertisement, sponsorship, paid promotion, or commercial break intervals in video subtitle transcripts.
        Only mark clear ad/sponsor/promo segments (do NOT mark regular content, greetings, or normal reviews unless explicitly sponsored).
        Return JSON {"ads":[{"start_idx":int,"end_idx":int,"reason":string}]}. If none, return {"ads":[]}.
        """

        // Process transcript in overlapping windows of 120 cues to keep each request small.
        let batchSize = 120
        var detected: [AdSegment] = []
        var offset = 0
        while offset < sorted.count {
            if Task.isCancelled { break }
            let end = min(sorted.count, offset + batchSize)
            let lines = (offset..<end).map { idx in
                let c = sorted[idx]
                return "[\(idx)] (\(Fmt.time(c.start))) \(c.text.replacingOccurrences(of: "\n", with: " "))"
            }.joined(separator: "\n")

            if let raw = try? await client.chat(model: model, system: system, user: lines, schema: schema, temperature: 0.1),
               let parsed = parseAIAdJSON(raw, cues: sorted, videoDuration: videoDuration) {
                detected += parsed
            }
            if end >= sorted.count { break }
            offset += batchSize - 10
        }
        return mergeSegments(detected)
    }

    static func parseAIAdJSON(_ raw: String, cues: [Cue], videoDuration: Double) -> [AdSegment]? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}") { s = String(s[a...b]) }
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["ads"] as? [[String: Any]] else { return nil }

        var out: [AdSegment] = []
        for item in list {
            guard let si = (item["start_idx"] as? NSNumber)?.intValue,
                  let ei = (item["end_idx"] as? NSNumber)?.intValue,
                  si >= 0, ei >= si, si < cues.count, ei < cues.count else { continue }
            let a = max(0, cues[si].start - 0.25)
            let b = min(videoDuration > 0 ? videoDuration : cues[ei].end + 0.4, cues[ei].end + 0.4)
            guard b - a >= 3.0 && b - a <= 240.0 else { continue }
            let reason = ((item["reason"] as? String) ?? "AI 광고 판별").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(AdSegment(start: a, end: b, kind: .aiDetected, reason: reason, confidence: 0.85))
        }
        return out
    }

    // MARK: 3) macOS Native AVFoundation Silence Detection + Optional ffmpeg Black-Frame Analysis

    /// Detects silence intervals natively using macOS AVAssetReader + Accelerate vDSP (no external tools).
    static func detectSilencesNative(videoPath: String) async -> [TimeRange] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return [] }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let frameSamples = 480 // 30 ms at 16 kHz
        let silenceThreshDB: Float = -38.0
        var silences: [TimeRange] = []
        var sampleIndex: Int64 = 0
        var openStart: Double?
        var carry: [Float] = []

        while reader.status == .reading {
            if Task.isCancelled { reader.cancelReading(); return [] }
            guard let sb = output.copyNextSampleBuffer(),
                  let block = CMSampleBufferGetDataBuffer(sb) else { break }
            let len = CMBlockBufferGetDataLength(block)
            guard len >= 2 else { continue }
            var buf = [Int16](repeating: 0, count: len / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: buf.count * 2, destination: &buf)
            var floats = [Float](repeating: 0, count: buf.count)
            vDSP_vflt16(buf, 1, &floats, 1, vDSP_Length(buf.count))
            var scale: Float = 1.0 / 32768.0
            vDSP_vsmul(floats, 1, &scale, &floats, 1, vDSP_Length(floats.count))
            carry.append(contentsOf: floats)

            var pos = 0
            while pos + frameSamples <= carry.count {
                var rms: Float = 0
                carry.withUnsafeBufferPointer { ptr in
                    vDSP_rmsqv(ptr.baseAddress!.advanced(by: pos), 1, &rms, vDSP_Length(frameSamples))
                }
                let db = 20.0 * log10f(max(rms, 1e-5))
                let t = Double(sampleIndex) / 16_000.0
                if db < silenceThreshDB {
                    if openStart == nil { openStart = t }
                } else if let s = openStart {
                    if t - s >= 0.35 { silences.append(TimeRange(start: s, end: t)) }
                    openStart = nil
                }
                sampleIndex += Int64(frameSamples)
                pos += frameSamples
            }
            if pos > 0 { carry.removeFirst(pos) }
        }
        if let s = openStart {
            let t = Double(sampleIndex) / 16_000.0
            if t - s >= 0.35 { silences.append(TimeRange(start: s, end: t)) }
        }
        return silences
    }

    static func parseBlackAndSilence(stderr: String) -> (blacks: [TimeRange], silences: [TimeRange]) {
        var blacks: [TimeRange] = []
        var silences: [TimeRange] = []

        let blackRe = try? NSRegularExpression(pattern: #"black_start:([0-9.]+)\s+black_end:([0-9.]+)"#)
        let silStartRe = try? NSRegularExpression(pattern: #"silence_start:\s*([0-9.]+)"#)
        let silEndRe = try? NSRegularExpression(pattern: #"silence_end:\s*([0-9.]+)"#)

        var openSilence: Double?
        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let ns = line as NSString
            let full = NSRange(location: 0, length: ns.length)

            if let m = blackRe?.firstMatch(in: line, range: full),
               let a = Double(ns.substring(with: m.range(at: 1))),
               let b = Double(ns.substring(with: m.range(at: 2))), b > a {
                blacks.append(TimeRange(start: a, end: b))
            }
            if let m = silStartRe?.firstMatch(in: line, range: full),
               let s = Double(ns.substring(with: m.range(at: 1))) {
                openSilence = s
            }
            if let m = silEndRe?.firstMatch(in: line, range: full),
               let e = Double(ns.substring(with: m.range(at: 1))) {
                let s = openSilence ?? max(0, e - 0.4)
                if e > s { silences.append(TimeRange(start: s, end: e)) }
                openSilence = nil
            }
        }
        return (blacks, silences)
    }

    static func detectCommercialBreaks(blacks: [TimeRange], silences: [TimeRange], videoDuration: Double) -> [AdSegment] {
        let cuts: [Double] = blacks.compactMap { b in
            let mid = (b.start + b.end) * 0.5
            guard mid > 5.0 && (videoDuration <= 0 || mid < videoDuration - 5.0) else { return nil }
            let nearSilence = silences.contains { $0.start <= b.end + 1.0 && $0.end >= b.start - 1.0 }
            return nearSilence ? mid : nil
        }.sorted()

        guard cuts.count >= 2 else { return [] }
        var out: [AdSegment] = []
        var i = 0
        while i + 1 < cuts.count {
            let a = cuts[i]
            let b = cuts[i + 1]
            let dur = b - a
            if dur >= 12.0 && dur <= 180.0 {
                out.append(AdSegment(start: a, end: b, kind: .commercialBreak, reason: "검은 화면+무음 전환", confidence: 0.75))
                i += 2
            } else {
                i += 1
            }
        }
        return mergeSegments(out)
    }

    static func snapBoundaries(_ segments: [AdSegment], blacks: [TimeRange], silences: [TimeRange]) -> [AdSegment] {
        let anchors: [Double] = (blacks.map { ($0.start + $0.end) * 0.5 } + silences.map { ($0.start + $0.end) * 0.5 }).sorted()
        guard !anchors.isEmpty else { return segments }

        func nearest(to t: Double, maxDelta: Double) -> Double {
            var best = t
            var bestD = maxDelta
            for a in anchors {
                let d = abs(a - t)
                if d < bestD { bestD = d; best = a }
            }
            return best
        }

        return segments.map { s in
            var copy = s
            let ns = nearest(to: s.start, maxDelta: 2.5)
            let ne = nearest(to: s.end, maxDelta: 2.5)
            if ne - ns >= 2.5 {
                copy.start = ns
                copy.end = ne
            }
            return copy
        }
    }

    /// Full detection pipeline:
    /// 1) Pure Swift subtitle sponsor detection
    /// 2) Optional external AI refinement (only when opted in)
    /// 3) macOS native AVFoundation silence detection (+ optional ffmpeg black-frame detection when installed)
    static func detect(
        videoPath: String,
        duration: Double,
        cues: [Cue],
        options: AdCutOptions,
        onPID: (@Sendable (Int32) -> Void)?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [AdSegment] {
        onProgress(0.05, L("자막에서 광고·스폰서 구간 분석 중"))
        var sponsorHits = detectFromCues(cues, videoDuration: duration)

        if options.useAI && !cues.isEmpty {
            onProgress(0.14, L("외부 AI로 광고 구간 정밀 판별 중"))
            let aiHits = await detectWithAI(
                cues: cues,
                videoDuration: duration,
                baseURL: options.aiBaseURL,
                apiKey: options.aiKey,
                model: options.aiModel
            )
            sponsorHits = mergeSegments(sponsorHits + aiHits)
        }
        try Task.checkCancellation()

        // Try macOS native AVFoundation silence scan first (works with zero external tools on MP4/MOV/M4V).
        onProgress(0.24, L("macOS 기본 엔진으로 무음·전환 구간 분석 중"))
        var silences = await detectSilencesNative(videoPath: videoPath)
        var blacks: [TimeRange] = []

        // If ffmpeg is available, also run black-frame detection (required for broadcast CM breaks & non-native containers).
        if let ff = Tools.ffmpeg {
            let dur = max(1.0, duration)
            let args = [
                "-hide_banner", "-nostdin",
                "-i", videoPath,
                "-vf", "blackdetect=d=0.25:pix_th=0.10",
                "-af", "silencedetect=n=-38dB:d=0.35",
                "-f", "null", "-",
            ]
            if let res = try? await runProcess(ff, args, lowPriority: options.lowPriority, onStart: onPID, onLine: { line in
                if let r = line.range(of: #"time=(\d+):(\d+):(\d+\.\d+)"#, options: .regularExpression) {
                    let p = line[r].dropFirst(5).split(separator: ":").compactMap { Double($0) }
                    if p.count == 3 {
                        let frac = min(1.0, (p[0] * 3600 + p[1] * 60 + p[2]) / dur)
                        onProgress(0.28 + 0.27 * frac, L("광고 전환 장면 분석 중"))
                    }
                }
            }) {
                let parsed = parseBlackAndSilence(stderr: res.stderr)
                blacks = parsed.blacks
                if silences.isEmpty { silences = parsed.silences }
            }
        }
        try Task.checkCancellation()

        let snappedSponsors = snapBoundaries(sponsorHits, blacks: blacks, silences: silences)
        let breaks = detectCommercialBreaks(blacks: blacks, silences: silences, videoDuration: duration)

        let combined = mergeSegments(snappedSponsors + breaks)
        let totalCut = combined.reduce(0.0) { $0 + $1.duration }
        if duration > 0 && totalCut > duration * 0.50 {
            return snappedSponsors.filter { $0.confidence >= 0.70 }
        }
        return combined
    }

    static func mergeSegments(_ input: [AdSegment]) -> [AdSegment] {
        let sorted = input.sorted { $0.start < $1.start }
        var out: [AdSegment] = []
        for s in sorted {
            if let last = out.last, s.start <= last.end + 1.5 {
                out[out.count - 1].end = max(last.end, s.end)
                out[out.count - 1].confidence = max(last.confidence, s.confidence)
            } else {
                out.append(s)
            }
        }
        return out
    }
}

// MARK: - Non-Destructive Video Cutter (macOS AVFoundation Primary + ffmpeg Fallback)

enum AdCutter {
    static let nativeExtensions: Set<String> = ["mp4", "m4v", "mov"]

    static func keepIntervals(duration: Double, removing ads: [AdSegment]) -> [TimeRange] {
        guard duration > 0 else { return [] }
        let merged = AdDetector.mergeSegments(ads)
        var keep: [TimeRange] = []
        var cursor = 0.0
        for ad in merged {
            let a = max(0, min(duration, ad.start))
            let b = max(a, min(duration, ad.end))
            if a - cursor >= 0.5 {
                keep.append(TimeRange(start: cursor, end: a))
            }
            cursor = max(cursor, b)
        }
        if duration - cursor >= 0.5 {
            keep.append(TimeRange(start: cursor, end: duration))
        }
        return keep
    }

    static func remapCues(_ cues: [Cue], removing ads: [AdSegment]) -> [Cue] {
        let merged = AdDetector.mergeSegments(ads)
        guard !merged.isEmpty else { return cues }

        func mapTime(_ t: Double) -> Double {
            var shift = 0.0
            for ad in merged {
                if t >= ad.end {
                    shift += ad.duration
                } else if t > ad.start {
                    shift += (t - ad.start)
                    break
                } else {
                    break
                }
            }
            return max(0, t - shift)
        }

        var out: [Cue] = []
        for c in cues.sorted(by: { $0.start < $1.start }) {
            let mid = (c.start + c.end) * 0.5
            if merged.contains(where: { mid >= $0.start && mid <= $0.end }) { continue }
            let ns = mapTime(c.start)
            let ne = mapTime(c.end)
            guard ne - ns >= 0.15 else { continue }
            var copy = c
            copy.start = ns
            copy.end = ne
            out.append(copy)
        }
        return TranscriptPostProcessor.finalizeCues(out)
    }

    /// Cuts video non-destructively:
    /// 1) Primary: macOS built-in AVFoundation (AVMutableComposition + AVAssetExportPresetPassthrough) for MP4/M4V/MOV.
    /// 2) Fallback: ffmpeg stream-copy concat (or VideoToolbox H.264 re-encode) for MKV/AVI/WMV or unsupported codecs.
    static func cutVideo(
        videoPath: String,
        duration: Double,
        ads: [AdSegment],
        outputURL: URL,
        lowPriority: Bool,
        onPID: (@Sendable (Int32) -> Void)?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let keeps = keepIntervals(duration: duration, removing: ads)
        guard !keeps.isEmpty else { throw ProcessError.failed(L("남길 영상 구간이 없습니다")) }

        let ext = URL(fileURLWithPath: videoPath).pathExtension.lowercased()
        if nativeExtensions.contains(ext) {
            onProgress(0.60, L("macOS 기본 엔진(AVFoundation)으로 무손실 자르는 중"))
            if await cutWithAVFoundation(videoPath: videoPath, keeps: keeps, outputURL: outputURL, onProgress: onProgress) {
                onProgress(1.0, L("완료"))
                return
            }
            try Task.checkCancellation()
        }

        try await cutWithFFmpeg(
            videoPath: videoPath,
            keeps: keeps,
            outputURL: outputURL,
            lowPriority: lowPriority,
            onPID: onPID,
            onProgress: onProgress
        )
    }

    /// Pure macOS AVFoundation lossless passthrough cut (zero external binaries required).
    private static func cutWithAVFoundation(
        videoPath: String,
        keeps: [TimeRange],
        outputURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async -> Bool {
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let comp = AVMutableComposition()
        guard let vTracks = try? await asset.loadTracks(withMediaType: .video),
              let srcVideo = vTracks.first,
              let dstVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return false
        }
        if let transform = try? await srcVideo.load(.preferredTransform) {
            dstVideo.preferredTransform = transform
        }
        let srcAudio = (try? await asset.loadTracks(withMediaType: .audio))?.first
        let dstAudio = srcAudio != nil ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil

        var insertCursor = CMTime.zero
        for seg in keeps {
            let start = CMTime(seconds: seg.start, preferredTimescale: 600)
            let dur = CMTime(seconds: seg.duration, preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: dur)
            do {
                try dstVideo.insertTimeRange(range, of: srcVideo, at: insertCursor)
                if let srcAudio, let dstAudio {
                    try dstAudio.insertTimeRange(range, of: srcAudio, at: insertCursor)
                }
                insertCursor = CMTimeAdd(insertCursor, dur)
            } catch {
                return false
            }
        }

        let ext = outputURL.pathExtension.lowercased()
        let fileType: AVFileType = ext == "mov" ? .mov : (ext == "m4v" ? .m4v : .mp4)
        let tmpOut = outputURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: tmpOut)

        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(fileType) else {
            return false
        }
        session.shouldOptimizeForNetworkUse = true

        final class ExportSessionBox: @unchecked Sendable {
            let session: AVAssetExportSession
            init(_ session: AVAssetExportSession) { self.session = session }
        }
        let box = ExportSessionBox(session)

        let progressTask = Task {
            for await state in box.session.states(updateInterval: 0.15) {
                if case .exporting(let progress) = state {
                    onProgress(0.62 + 0.35 * progress.fractionCompleted, L("macOS 기본 엔진으로 광고 제거 영상 저장 중"))
                }
            }
        }
        defer { progressTask.cancel() }

        do {
            try await box.session.export(to: tmpOut, as: fileType)
        } catch {
            try? FileManager.default.removeItem(at: tmpOut)
            return false
        }
        do {
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.moveItem(at: tmpOut, to: outputURL)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmpOut)
            return false
        }
    }

    private static func cutWithFFmpeg(
        videoPath: String,
        keeps: [TimeRange],
        outputURL: URL,
        lowPriority: Bool,
        onPID: (@Sendable (Int32) -> Void)?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let ff = Tools.ffmpeg else { throw ProcessError.notFound("ffmpeg") }
        let work = AppPaths.work.appendingPathComponent("adcut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let ext = outputURL.pathExtension.isEmpty ? "mp4" : outputURL.pathExtension
        var parts: [URL] = []

        var copyOK = true
        for (i, seg) in keeps.enumerated() {
            try Task.checkCancellation()
            onProgress(0.60 + 0.25 * Double(i) / Double(keeps.count), L("광고 제외 구간 추출 중 (\(i + 1)/\(keeps.count))"))
            let part = work.appendingPathComponent(String(format: "part-%03d.%@", i, ext))
            let args = [
                "-hide_banner", "-nostdin", "-y",
                "-ss", String(format: "%.3f", seg.start),
                "-i", videoPath,
                "-t", String(format: "%.3f", seg.duration),
                "-map", "0:v:0", "-map", "0:a?",
                "-c", "copy",
                "-avoid_negative_ts", "make_zero",
                part.path,
            ]
            let r = try await runProcess(ff, args, lowPriority: lowPriority, onStart: onPID)
            if r.status != 0 || !FileManager.default.fileExists(atPath: part.path) {
                copyOK = false
                break
            }
            parts.append(part)
        }

        let tmpOut = work.appendingPathComponent("joined.\(ext)")

        if copyOK && !parts.isEmpty {
            onProgress(0.88, L("광고 제거 영상 합치는 중"))
            let listURL = work.appendingPathComponent("concat.txt")
            let listText = parts.map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: "\n") + "\n"
            try listText.write(to: listURL, atomically: true, encoding: .utf8)

            var concatArgs = ["-hide_banner", "-nostdin", "-y", "-f", "concat", "-safe", "0", "-i", listURL.path, "-c", "copy"]
            if nativeExtensions.contains(ext.lowercased()) { concatArgs += ["-movflags", "+faststart"] }
            concatArgs.append(tmpOut.path)
            let r = try await runProcess(ff, concatArgs, lowPriority: lowPriority, onStart: onPID)
            if r.status != 0 { copyOK = false }
        }

        if !copyOK {
            onProgress(0.68, L("호환 모드로 광고 구간 정밀 자르는 중"))
            var fcParts: [String] = []
            var concatInputs = ""
            for (i, seg) in keeps.enumerated() {
                fcParts.append(String(format: "[0:v]trim=start=%.3f:end=%.3f,setpts=PTS-STARTPTS[v%d]", seg.start, seg.end, i))
                fcParts.append(String(format: "[0:a]atrim=start=%.3f:end=%.3f,asetpts=PTS-STARTPTS[a%d]", seg.start, seg.end, i))
                concatInputs += "[v\(i)][a\(i)]"
            }
            let fc = fcParts.joined(separator: ";") + ";\(concatInputs)concat=n=\(keeps.count):v=1:a=1[outv][outa]"
            let args = [
                "-hide_banner", "-nostdin", "-y",
                "-i", videoPath,
                "-filter_complex", fc,
                "-map", "[outv]", "-map", "[outa]",
                "-c:v", "h264_videotoolbox", "-b:v", "6000k",
                "-c:a", "aac", "-b:a", "192k",
                "-movflags", "+faststart",
                tmpOut.path,
            ]
            let r = try await runProcess(ff, args, lowPriority: lowPriority, onStart: onPID)
            guard r.status == 0 else {
                throw ProcessError.failed(L("광고 자르기 실패: ") + String(r.stderr.suffix(300)))
            }
        }

        try? FileManager.default.removeItem(at: outputURL)
        try FileManager.default.moveItem(at: tmpOut, to: outputURL)
        onProgress(1.0, L("완료"))
    }
}
