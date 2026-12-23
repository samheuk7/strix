import Foundation
import Testing
@testable import StrixCore

/// The library database: schema, reopening an existing file, safe parameter binding and deletes that cascade.
/// A broken migration would leave people with an empty library after an update, so these run on every change.
@Suite("Database")
struct DatabaseTests {
    private func tempPath() -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-dbtest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library.sqlite").path
    }

    private func tables(_ db: Database) -> Set<String> {
        Set(db.query("SELECT name FROM sqlite_master WHERE type IN ('table','index')").map { $0.string("name") })
    }

    @discardableResult
    private func addVideo(_ db: Database, path: String = "/v/a.mp4", title: String = "a") -> Int64 {
        let root = db.run("INSERT OR IGNORE INTO roots(path, name, added) VALUES(?,?,?)", ["/v", "v", 1.0])
        return db.run("INSERT INTO videos(root_id, path, title, added) VALUES(?,?,?,?)", [max(root, 1), path, title, 1.0])
    }

    @Test func freshDatabaseHasCurrentSchema() throws {
        let db = try Database(path: tempPath())
        #expect(db.scalarInt("PRAGMA user_version") == 1)
        let t = tables(db)
        for name in ["roots", "videos", "tags", "video_tags", "bookmarks", "subtitles", "cues_fts", "jobs",
                     "idx_videos_qhash", "idx_videos_root"] {
            #expect(t.contains(name), "missing \(name)")
        }
    }

    @Test func reopeningKeepsDataAndSchema() throws {
        let path = tempPath()
        do {
            let db = try Database(path: path)
            addVideo(db)
        }
        let again = try Database(path: path)
        #expect(again.scalarInt("PRAGMA user_version") == 1)
        #expect(again.scalarInt("SELECT COUNT(*) FROM videos") == 1)
    }

    @Test func bindsTextAsDataNotSQL() throws {
        let db = try Database(path: ":memory:")
        let tricky = "O'Brien \"x\"; DROP TABLE videos; -- 한글 ✓ 日本語"
        let id = addVideo(db, title: tricky)
        let rows = db.query("SELECT title FROM videos WHERE id=?", [id])
        #expect(rows.first?.string("title") == tricky)
        #expect(tables(db).contains("videos"))
    }

    @Test func deletingVideoRemovesItsSubtitlesAndBookmarks() throws {
        let db = try Database(path: ":memory:")
        let id = addVideo(db)
        db.run("INSERT INTO subtitles(video_id, lang, kind, path, created) VALUES(?,?,?,?,?)", [id, "ko", "ai", "/v/a.ko.srt", 1.0])
        db.run("INSERT INTO bookmarks(video_id, time, created) VALUES(?,?,?)", [id, 12.5, 1.0])
        db.run("DELETE FROM videos WHERE id=?", [id])
        #expect(db.scalarInt("SELECT COUNT(*) FROM subtitles") == 0)
        #expect(db.scalarInt("SELECT COUNT(*) FROM bookmarks") == 0)
    }

    struct Boom: Error {}

    @Test func transactionRollsBackWhenBodyThrows() throws {
        let db = try Database(path: tempPath())
        #expect(throws: Boom.self) {
            try db.transaction {
                addVideo(db)
                throw Boom()
            }
        }
        #expect(db.scalarInt("SELECT COUNT(*) FROM videos") == 0)
        try db.transaction { addVideo(db) }
        #expect(db.scalarInt("SELECT COUNT(*) FROM videos") == 1)
    }

    @Test func refusesUnopenablePath() {
        #expect(throws: (any Error).self) { try Database(path: "/nonexistent-dir-\(UUID().uuidString)/library.sqlite") }
    }
}
