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
        #expect(db.scalarInt("PRAGMA user_version") == 2)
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
        #expect(again.scalarInt("PRAGMA user_version") == 2)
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

    @Test func upgradesVersion1Library() throws {
        let path = tempPath()
        do {
            let db = try Database(path: path)
            addVideo(db)
            // 1.3.0까지의 파일과 같은 상태로 되돌림
            try db.exec("ALTER TABLE videos DROP COLUMN trashed_at; ALTER TABLE subtitles DROP COLUMN edited; PRAGMA user_version = 1;")
        }
        let again = try Database(path: path)
        #expect(again.scalarInt("PRAGMA user_version") == 2)
        #expect(again.scalarInt("SELECT COUNT(*) FROM videos WHERE trashed_at IS NULL") == 1)
    }

    /// 공개 전 개발 버전의 라이브러리는 버전 번호가 더 높지만 새 열이 없음. 건너뛰면 영상 목록이 모두 비어 보임
    @Test(arguments: [2, 3, 7]) func addsMissingColumnsWhateverTheVersionNumber(version: Int) throws {
        let path = tempPath()
        do {
            let db = try Database(path: path)
            addVideo(db)
            try db.exec("ALTER TABLE videos DROP COLUMN trashed_at; ALTER TABLE subtitles DROP COLUMN edited; PRAGMA user_version = \(version);")
        }
        let again = try Database(path: path)
        #expect(again.query("SELECT * FROM videos WHERE trashed_at IS NULL").count == 1)
        #expect(again.query("SELECT edited FROM subtitles").isEmpty)
        #expect(again.scalarInt("PRAGMA user_version") == Int64(version))
        let file = LibraryIndex.FoundFile(size: 0, mtime: 0)
        #expect(LibraryIndex.apply([1: ["/v/a.mp4": file]], hashes: [:], skippedRoots: [], to: again).added.isEmpty)
    }

    @Test func dailyBackupKeepsRecentCopies() throws {
        let path = tempPath()
        let folder = (path as NSString).deletingLastPathComponent + "/backups"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let db = try Database(path: path)
        addVideo(db)
        for day in 0..<4 {
            let now = Date(timeIntervalSince1970: 1_750_000_000 + Double(day) * 86400)
            #expect(try Database.dailyBackUp(path, in: folder, keep: 2, now: now))
            #expect(try !Database.dailyBackUp(path, in: folder, keep: 2, now: now))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        #expect(files.count == 2)
        let copy = try Database(path: folder + "/" + (files.last ?? ""))
        #expect(copy.scalarInt("SELECT COUNT(*) FROM videos") == 1)
    }

    @Test func reportsWriteErrorsButNotDuplicates() throws {
        final class Box: @unchecked Sendable { var messages: [String] = [] }
        let box = Box()
        let db = try Database(path: ":memory:")
        db.onWriteError = { box.messages.append($0) }
        addVideo(db)
        db.run("INSERT INTO videos(root_id, path, title, added) VALUES(1,'/v/a.mp4','a',1)")
        #expect(box.messages.isEmpty)
        try db.exec("PRAGMA query_only = ON")
        db.run("UPDATE videos SET rating=5")
        #expect(box.messages.count == 1)
    }

    @Test func refusesUnopenablePath() {
        #expect(throws: (any Error).self) { try Database(path: "/nonexistent-dir-\(UUID().uuidString)/library.sqlite") }
    }
}
