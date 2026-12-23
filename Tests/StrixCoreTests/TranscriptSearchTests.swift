import Foundation
import Testing
@testable import StrixCore

/// ‘대사 검색’: 3 characters or more go through the FTS5 trigram index, shorter ones through LIKE.
@Suite("TranscriptSearch")
struct TranscriptSearchTests {
    private func library() throws -> Database {
        let db = try Database(path: ":memory:")
        let lines: [(Int64, Double, String)] = [
            (1, 10, "오늘은 날씨가 정말 좋네요"),
            (1, 20, "田中さん、こんにちは"),
            (2, 5, "I'm 100% sure_thing"),
            (2, 7, "He said \"hello\" twice"),
            (3, 1, "날씨 이야기"),
        ]
        for (video, start, text) in lines {
            db.run("INSERT INTO cues_fts(text, video_id, sub_id, start) VALUES(?,?,?,?)", [text, video, video * 10, start])
        }
        return db
    }

    @Test func findsKoreanWithIndex() throws {
        let hits = TranscriptSearch.search(try library(), "날씨가")
        #expect(hits.count == 1)
        #expect(hits.first?.videoID == 1)
        #expect(hits.first?.subID == 10)
        #expect(hits.first?.start == 10)
    }

    @Test func findsShortQueriesWithLike() throws {
        let hits = TranscriptSearch.search(try library(), "날씨")
        #expect(Set(hits.map(\.videoID)) == [1, 3])
    }

    @Test func findsJapanese() throws {
        #expect(TranscriptSearch.search(try library(), "田中さん").map(\.videoID) == [1])
    }

    @Test func percentAndUnderscoreAreLiteral() throws {
        let db = try library()
        #expect(TranscriptSearch.search(db, "0%").map(\.videoID) == [2])
        #expect(TranscriptSearch.search(db, "e_").map(\.start) == [5])
    }

    @Test func quotesInQueryDontBreakSearch() throws {
        #expect(TranscriptSearch.search(try library(), "\"hello\"").map(\.start) == [7])
    }

    @Test func blankQueryFindsNothing() throws {
        #expect(TranscriptSearch.search(try library(), "   ").isEmpty)
    }

    @Test func respectsLimit() throws {
        let db = try Database(path: ":memory:")
        for i in 0..<20 {
            db.run("INSERT INTO cues_fts(text, video_id, sub_id, start) VALUES(?,?,?,?)", ["같은 대사 반복", 1, 1, Double(i)])
        }
        #expect(TranscriptSearch.search(db, "같은 대사", limit: 5).count == 5)
    }
}
