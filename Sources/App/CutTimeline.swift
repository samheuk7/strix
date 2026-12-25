import Foundation

struct TimeRange: Hashable, Sendable {
    var start: Double
    var end: Double
    var duration: Double { max(0, end - start) }
}

/// 광고로 감지한 구간. 사용자가 확인한 것만 잘라냅니다.
struct CutCandidate: Codable, Hashable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var reason: String
    var selected: Bool
    var duration: Double { max(0, end - start) }
}

/// 잘라 이어 붙인 영상의 시간 계산.
enum CutTimeline {
    /// 재인코딩 없이 자르면 조각이 원하는 지점보다 앞선 키프레임에서 시작합니다.
    /// 실제 길이를 재어, 각 조각에 원본의 어느 부분이 들어 있는지 돌려줍니다.
    static func actualRanges(_ wanted: [TimeRange], lengths: [Double]) -> [TimeRange] {
        zip(wanted, lengths).map { w, length in
            guard length > 0 else { return w }
            return length > w.duration ? TimeRange(start: max(0, w.end - length), end: w.end) : TimeRange(start: w.start, end: w.start + length)
        }
    }

    /// 원본 자막을 잘라낸 영상의 시간에 맞춥니다. 남은 구간에 없는 대사는 뺍니다.
    static func remap(_ cues: [Cue], keeping ranges: [TimeRange]) -> [Cue] {
        var out: [Cue] = []
        var offset = 0.0
        for r in ranges {
            for c in cues {
                let mid = (c.start + c.end) / 2
                guard mid >= r.start, mid < r.end else { continue }
                var copy = c
                copy.start = offset + max(c.start, r.start) - r.start
                copy.end = offset + min(c.end, r.end) - r.start
                if copy.end - copy.start >= 0.15 { out.append(copy) }
            }
            offset += r.duration
        }
        return out.sorted { $0.start < $1.start }
    }
}
