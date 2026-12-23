import Foundation
import CryptoKit

// MARK: - Subtitle duplicate detection
//
// For each video, subtitles in the same language compete with each other (bilingual ASS files compete
// only with other bilingual files of the same language). Each file gets a quality score built from
// things that can actually be measured in the file, so the reason shown to the user is concrete:
//   - coverage: how much of the video's running time has a subtitle on screen
//   - clean lines: few empty / immediately-repeated lines (typical speech-recognition hallucinations)
//   - line count relative to the best file in the group
//   - source: an external subtitle file (usually human-made) gets a small bonus over machine output
//   - newer files win ties
// Byte-identical copies are always duplicates; the copy with the plainest file name is kept.

struct SubtitleCandidate: Identifiable, Hashable, Sendable {
    var id: Int64 { sub.id }
    let sub: SubtitleFile
    let lang: String
    let cueCount: Int
    let coverage: Double      // 0…1 of video duration
    let cleanRatio: Double    // 0…1
    let contentHash: String
    var score: Double = 0
    var reasons: [String] = []
}

struct SubtitleDupGroup: Identifiable, Hashable, Sendable {
    var id: String { "\(videoID)|\(key)" }
    let videoID: Int64
    let videoTitle: String
    let key: String           // language (+ "bilingual")
    var items: [SubtitleCandidate]   // sorted best first
    var keepID: Int64
    var removable: [SubtitleCandidate] { items.filter { $0.id != keepID } }
}

enum SubtitleDedup {
    struct VideoSubs: Sendable {
        let videoID: Int64
        let title: String
        let duration: Double
        let subs: [SubtitleFile]
    }

    /// Heavy part (reads every subtitle file) — call off the main thread.
    static func analyze(_ input: [VideoSubs]) -> [SubtitleDupGroup] {
        var groups: [SubtitleDupGroup] = []
        for v in input where v.subs.count > 1 {
            var byKey: [String: [SubtitleCandidate]] = [:]
            for s in v.subs {
                guard let c = candidate(s, duration: v.duration) else { continue }
                let key = s.kind == "bilingual" ? "\(c.lang)+bilingual" : c.lang
                byKey[key, default: []].append(c)
            }
            for (key, list) in byKey where list.count > 1 {
                let ranked = rank(list)
                groups.append(SubtitleDupGroup(videoID: v.videoID, videoTitle: v.title, key: key,
                                               items: ranked, keepID: ranked[0].id))
            }
        }
        return groups.sorted { ($0.videoTitle, $0.key) < ($1.videoTitle, $1.key) }
    }

    /// Quality-ranked subtitles (best first) — used by the player to auto-pick the best file.
    static func ranked(_ subs: [SubtitleFile], duration: Double) -> [SubtitleCandidate] {
        let cands = subs.compactMap { candidate($0, duration: duration) }
        return cands.isEmpty ? [] : rank(cands)
    }

    /// A file that covers almost nothing (e.g. a failed recognition run with a handful of stray words).
    static func isUsable(_ c: SubtitleCandidate) -> Bool {
        c.coverage >= 0.08 || c.cueCount >= 60
    }

    /// Human-readable problem for a subtitle that should not be used, nil when it looks fine.
    static func problem(_ c: SubtitleCandidate) -> String? {
        if c.cueCount == 0 { return L("비어 있거나 읽을 수 없는 자막") }
        if !isUsable(c) { return L("거의 비어 있음 (표시 구간 \(Int(c.coverage * 100))% · \(c.cueCount)줄)") }
        if c.cleanRatio < 0.7 { return L("빈 줄·반복 줄이 많음 (\(Int((1 - c.cleanRatio) * 100))%)") }
        return nil
    }

    /// Problems for each subtitle file (missing/unreadable files included). Reads the files.
    static func problems(_ subs: [SubtitleFile], duration: Double) -> [Int64: String] {
        var out: [Int64: String] = [:]
        for s in subs {
            if let c = candidate(s, duration: duration) {
                if let p = problem(c) { out[s.id] = p }
            } else {
                out[s.id] = L("파일을 읽을 수 없음")
            }
        }
        return out
    }

    static func normLang(_ code: String) -> String {
        let l = code.trimmingCharacters(in: .whitespaces).lowercased()
        if l.isEmpty || l == "und" || l == "auto" { return "" }
        if l == "zh-hant" || l.hasPrefix("zh-tw") || l.hasPrefix("zh-hk") { return "zh-hant" }
        return l.split(separator: "-").first.map(String.init) ?? l
    }

    private static func candidate(_ s: SubtitleFile, duration: Double) -> SubtitleCandidate? {
        let url = URL(fileURLWithPath: s.path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let cues = (try? SubtitleIO.load(url)) ?? []
        var lang = normLang(s.lang)
        if lang.isEmpty, !cues.isEmpty {
            lang = normLang(OnDeviceTranslationHelper.detectSourceCode(from: cues, fallback: ""))
        }
        if lang.isEmpty { lang = "?" }

        // Coverage: union of cue intervals over video duration (falls back to last cue end).
        let sorted = cues.sorted { $0.start < $1.start }
        var covered = 0.0, curS = -1.0, curE = -1.0
        for c in sorted where c.end > c.start {
            if c.start > curE { covered += max(0, curE - curS); curS = c.start; curE = c.end }
            else { curE = max(curE, c.end) }
        }
        covered += max(0, curE - curS)
        let total = duration > 1 ? duration : max(1, sorted.last?.end ?? 1)
        let coverage = min(1, covered / total)

        var bad = 0
        var prev = ""
        for c in cues {
            let t = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t == prev { bad += 1 }
            prev = t
        }
        let clean = cues.isEmpty ? 0 : 1 - Double(bad) / Double(cues.count)
        let hash = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        return SubtitleCandidate(sub: s, lang: lang, cueCount: cues.count, coverage: coverage,
                                 cleanRatio: clean, contentHash: hash)
    }

    private static func rank(_ list: [SubtitleCandidate]) -> [SubtitleCandidate] {
        let maxCues = Double(max(1, list.map(\.cueCount).max() ?? 1))
        let newest = list.map(\.sub.created).max() ?? 0
        var hashCount: [String: Int] = [:]
        for c in list { hashCount[c.contentHash, default: 0] += 1 }

        var scored = list.map { c -> SubtitleCandidate in
            var c = c
            var r: [String] = []
            var score = c.coverage * 45 + c.cleanRatio * 25 + Double(c.cueCount) / maxCues * 15
            r.append(L("표시 구간 \(Int(c.coverage * 100))%"))
            r.append(L("대사 \(c.cueCount)줄"))
            if c.cleanRatio < 0.97 { r.append(L("빈·반복 줄 \(Int((1 - c.cleanRatio) * 100))%")) }
            switch c.sub.kind {
            case "sidecar": score += 4; r.append(L("외부 자막 파일"))
            case "translated": score += c.sub.model == "apple-ondevice" ? 3 : 5
            default: break
            }
            if c.sub.created >= newest { score += 2 }
            // Plain file name ("Movie.ko.srt") beats "Movie.ko.strix.srt" when content is identical.
            if hashCount[c.contentHash, default: 0] > 1 {
                r.append(L("내용이 같은 파일 있음"))
                if !c.sub.fileName.contains(".strix.") { score += 1 }
            }
            c.score = score
            c.reasons = r
            return c
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.sub.created > $1.sub.created }
        return scored
    }
}
