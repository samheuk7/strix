import Foundation

/// 자막 대사 하나가 검색에 걸린 자리 (대사 검색 결과)
struct TranscriptHit: Identifiable, Hashable {
    var id: String { "\(videoID)-\(start)-\(subID)" }
    var videoID: Int64
    var subID: Int64
    var start: Double
    var text: String
}

/// 모든 자막의 대사 검색 (라이브러리의 ‘대사 검색’). 3글자 이상은 FTS5 trigram 색인, 1~2글자는 LIKE.
enum TranscriptSearch {
    static func search(_ db: Database, _ query: String, limit: Int = 400) -> [TranscriptHit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        // FTS5 trigram index accelerates queries of >= 3 characters by 10–50x via MATCH;
        // short 1–2 char queries use LIKE directly.
        if q.count >= 3 {
            let ftsPhrase = "\"" + q.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            let rows = db.query("SELECT video_id, sub_id, start, text FROM cues_fts WHERE cues_fts MATCH ? LIMIT ?", [ftsPhrase, limit])
            if !rows.isEmpty {
                return rows.map {
                    TranscriptHit(videoID: $0.int("video_id"), subID: $0.int("sub_id"), start: $0.double("start"), text: $0.string("text"))
                }
            }
        }
        let escaped = q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return db.query("SELECT video_id, sub_id, start, text FROM cues_fts WHERE text LIKE ? ESCAPE '\\' LIMIT ?", ["%\(escaped)%", limit]).map {
            TranscriptHit(videoID: $0.int("video_id"), subID: $0.int("sub_id"), start: $0.double("start"), text: $0.string("text"))
        }
    }
}
