import Foundation
import Testing
@testable import StrixCore

/// 라이브러리와 디스크를 맞추는 규칙: 파일을 옮기거나 휴지통에 넣었다 되돌려도 태그·별점·북마크가 남아야 합니다.
@Suite("Library index")
struct LibraryIndexTests {
    private func open() throws -> Database {
        let db = try Database(path: ":memory:")
        db.run("INSERT INTO roots(id, path, name, added) VALUES(1,'/a','a',1)")
        db.run("INSERT INTO roots(id, path, name, added) VALUES(2,'/b','b',1)")
        return db
    }

    private func file(_ size: Int64 = 10) -> LibraryIndex.FoundFile { .init(size: size, mtime: 1) }

    @discardableResult
    private func scan(_ db: Database, a: [String], b: [String], hash: [String: String] = [:], skipped: Set<Int64> = []) -> LibraryIndex.Outcome {
        var files: [Int64: [String: LibraryIndex.FoundFile]] = [:]
        if !skipped.contains(1) { files[1] = Dictionary(uniqueKeysWithValues: a.map { ($0, file()) }) }
        if !skipped.contains(2) { files[2] = Dictionary(uniqueKeysWithValues: b.map { ($0, file()) }) }
        let hashes = Dictionary(uniqueKeysWithValues: (a + b).map { ($0, hash[$0] ?? "h") })
        return LibraryIndex.apply(files, hashes: hashes, skippedRoots: skipped, to: db)
    }

    private func rows(_ db: Database) -> [Row] { db.query("SELECT * FROM videos ORDER BY id") }

    @Test(arguments: [true, false])
    func movingBetweenFoldersKeepsTheRecord(_ forward: Bool) throws {
        let db = try open()
        let from = forward ? "/a/x.mp4" : "/b/x.mp4", to = forward ? "/b/x.mp4" : "/a/x.mp4"
        scan(db, a: forward ? [from] : [], b: forward ? [] : [from])
        db.run("UPDATE videos SET rating=4")
        scan(db, a: forward ? [] : [to], b: forward ? [to] : [])
        let r = rows(db)
        #expect(r.count == 1)
        #expect(r[0].string("path") == to && r[0].int("rating") == 4 && r[0].int("missing") == 0)
        #expect(r[0].int("root_id") == (forward ? 2 : 1))
    }

    @Test func movedCopiesKeepTheirOwnRecords() throws {
        let db = try open()
        scan(db, a: ["/a/x.mp4", "/a/y.mp4"], b: [])
        db.run("UPDATE videos SET rating=5 WHERE path='/a/y.mp4'")
        scan(db, a: [], b: ["/b/x.mp4", "/b/y.mp4"])
        #expect(rows(db).count == 2)
        #expect(db.scalarInt("SELECT rating FROM videos WHERE path='/b/y.mp4'") == 5)
    }

    @Test func brokenRecordFromOlderVersionIsMerged() throws {
        let db = try open()
        db.run("INSERT INTO videos(id, root_id, path, title, added, qhash, missing, rating, note) VALUES(1,2,'/b/x.mp4','x',1,'h',1,3,'메모')")
        db.run("INSERT INTO videos(id, root_id, path, title, added, qhash, size, mtime) VALUES(2,1,'/a/x.mp4','x',5,'h',10,1)")
        db.run("INSERT INTO bookmarks(video_id, time, created) VALUES(1,12,1)")
        let out = scan(db, a: ["/a/x.mp4"], b: [])
        #expect(out.deleted == [1])
        let r = rows(db)
        #expect(r.count == 1)
        #expect(r[0].int("rating") == 3 && r[0].string("note") == "메모" && r[0].double("added") == 1)
        #expect(db.scalarInt("SELECT COUNT(*) FROM bookmarks WHERE video_id=2") == 1)
    }

    @Test func removedVideoComesBackWithItsData() throws {
        let db = try open()
        scan(db, a: ["/a/x.mp4"], b: [])
        db.run("UPDATE videos SET rating=4")
        LibraryIndex.remove([1], from: db)
        scan(db, a: [], b: [])
        #expect(db.scalarInt("SELECT COUNT(*) FROM videos WHERE trashed_at IS NULL") == 0)
        #expect(LibraryIndex.forgettable(db).isEmpty)
        scan(db, a: ["/a/x.mp4"], b: [])
        #expect(db.scalarInt("SELECT rating FROM videos WHERE trashed_at IS NULL AND missing=0") == 4)
    }

    @Test func registeringOneFileReusesTheMovedRecord() throws {
        let db = try open()
        let first = LibraryIndex.register("/a/x.mp4", file: file(), hash: "h", root: 1, in: db)
        #expect(first.isNew)
        db.run("UPDATE videos SET rating=4")
        let moved = LibraryIndex.register("/b/z.mp4", file: file(), hash: "h", root: 2, in: db)
        #expect(!moved.isNew && moved.id == first.id)
        #expect(db.scalarInt("SELECT rating*10+root_id FROM videos WHERE path='/b/z.mp4'") == 42)
        LibraryIndex.remove([first.id], from: db)
        #expect(LibraryIndex.register("/b/z.mp4", file: file(), hash: "h", root: 2, in: db).restored)
        #expect(db.scalarInt("SELECT COUNT(*) FROM videos WHERE missing=0 AND trashed_at IS NULL") == 1)
    }

    @Test func removedVideosArePurgedAfterTheKeepingPeriod() throws {
        let db = try open()
        scan(db, a: ["/a/x.mp4", "/a/y.mp4"], b: [], hash: ["/a/y.mp4": "i"])
        db.run("INSERT INTO bookmarks(id, video_id, time, created) VALUES(7,1,12,1)")
        let day = 86400.0
        LibraryIndex.remove([1], from: db, now: 0)
        LibraryIndex.remove([2], from: db, now: 50 * day)
        let gone = LibraryIndex.purgeRemoved(db, now: 61 * day)
        #expect(gone.videos == [1] && gone.bookmarks == [7])
        #expect(rows(db).map { $0.int("id") } == [2])
    }

    @Test func unreadableFolderKeepsItsVideosAndTheirRecords() throws {
        let db = try open()
        scan(db, a: [], b: ["/b/x.mp4"])
        db.run("UPDATE videos SET rating=4")
        // /b를 읽지 못한 동안 같은 파일이 /a에 있으면 이동이 아니라 복사로 봄
        scan(db, a: ["/a/x.mp4"], b: [], skipped: [2])
        #expect(rows(db).count == 2)
        #expect(db.scalarInt("SELECT missing*10+rating FROM videos WHERE path='/b/x.mp4'") == 4)
    }

    @Test func videosOnDisconnectedDisksAreNotForgotten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-vol-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir + "/On/movies", withIntermediateDirectories: true)
        #expect(LibraryIndex.isOnDisconnectedVolume(dir + "/Off/movies", volumes: dir))
        #expect(!LibraryIndex.isOnDisconnectedVolume(dir + "/On/gone", volumes: dir))
        #expect(!LibraryIndex.isOnDisconnectedVolume("/Users/me/Movies", volumes: dir))
        // 있지만 목록을 읽을 수 없는 곳(접근 권한 없음)은 연결된 것으로 봄
        try Data().write(to: URL(fileURLWithPath: dir + "/Locked"))
        #expect(!LibraryIndex.isOnDisconnectedVolume(dir + "/Locked/movies", volumes: dir))
        let db = try open()
        for (i, p) in ["/Off/x.mp4", "/On/movies/y.mp4"].enumerated() {
            db.run("INSERT INTO videos(id, root_id, path, title, added, missing) VALUES(?,1,?,'t',1,1)", [i + 1, dir + p])
        }
        #expect(LibraryIndex.forgettable(db, volumes: dir) == [2])
    }

    @Test func mergingKeepsWhatTheKeptVideoAlreadyHas() throws {
        let db = try open()
        db.run("INSERT INTO videos(id, root_id, path, title, added, rating, note, play_count) VALUES(1,1,'/a/1.mp4','1',1,5,'둘째',2)")
        db.run("INSERT INTO videos(id, root_id, path, title, added, rating, note, play_count) VALUES(2,1,'/a/2.mp4','2',2,3,'첫째',1)")
        db.run("INSERT INTO tags(id, name) VALUES(1,'t')")
        db.run("INSERT INTO video_tags(video_id, tag_id) VALUES(1,1)")
        LibraryIndex.mergeUserData(from: 1, to: 2, in: db)
        let r = try #require(rows(db).last)
        #expect(r.int("rating") == 3 && r.string("note") == "첫째\n\n둘째" && r.int("play_count") == 3)
        #expect(db.scalarInt("SELECT COUNT(*) FROM video_tags WHERE video_id=2") == 1)
    }

    // MARK: 자막 연결

    @Test func numberedVideosKeepTheirOwnSubtitles() {
        let index = SidecarIndex(names: ["1.mp4", "2.mp4", "10.mp4", "1.srt", "10.srt", "10.ko.srt", "2-1.srt", "영상1.mkv", "영상10.ko.srt",
                                         "Movie.mkv", "Movie.adcut.mkv", "Movie.ko.srt", "Movie.adcut.ko.srt", "movie [한글].smi", "Movie 2.srt", "Movie.2019.srt"])
        #expect(index.subtitles(of: "1.mp4") == ["1.srt"])
        #expect(index.subtitles(of: "10.mp4") == ["10.ko.srt", "10.srt"])
        #expect(index.subtitles(of: "2.mp4").isEmpty)
        #expect(index.subtitles(of: "영상1.mkv").isEmpty)
        #expect(Set(index.subtitles(of: "Movie.mkv")) == ["Movie.ko.srt", "movie [한글].smi", "Movie.2019.srt"])
        #expect(index.subtitles(of: "Movie.adcut.mkv") == ["Movie.adcut.ko.srt"])
        #expect(index.belongsToOther("10.srt", than: "1.mp4") && !index.belongsToOther("1.srt", than: "1.mp4"))
    }

    @Test func scanRepairsWrongLinksAndFindsNewSubtitles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-side-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n안녕하세요\n"
        for n in ["10.srt", "1.ko.srt", "extra.srt"] { try srt.write(toFile: dir + "/" + n, atomically: true, encoding: .utf8) }
        let db = try open()
        db.run("INSERT INTO videos(id, root_id, path, title, added, probed) VALUES(1,1,?,'1',1,1)", [dir + "/1.mp4"])
        func add(_ name: String, _ kind: String) {
            LibraryIndex.registerSubtitle(db, videoID: 1, url: URL(fileURLWithPath: dir + "/" + name), lang: "ko", kind: kind, model: "", cues: nil)
        }
        add("10.srt", "sidecar")     // 이전 버전이 잘못 등록한 자막
        add("extra.srt", "sidecar")  // 사용자가 직접 고른 자막
        LibraryIndex.syncSidecars([dir: ["1.mp4", "10.mp4", "10.srt", "1.ko.srt", "extra.srt"]], in: db)
        let paths = Set(db.query("SELECT path FROM subtitles WHERE video_id=1").map { ($0.string("path") as NSString).lastPathComponent })
        #expect(paths == ["1.ko.srt", "extra.srt"])
        #expect(db.scalarInt("SELECT COUNT(*) FROM cues_fts") == 2)
    }

    @Test func findingAFileAgainKeepsItsKind() throws {
        let db = try open()
        db.run("INSERT INTO videos(id, root_id, path, title, added) VALUES(1,1,'/a/x.mp4','x',1)")
        let url = URL(fileURLWithPath: "/a/x.ko.srt")
        func kind() -> String { db.query("SELECT kind FROM subtitles").first?.string("kind") ?? "" }
        LibraryIndex.registerSubtitle(db, videoID: 1, url: url, lang: "ko", kind: "translated", model: "m", cues: [])
        LibraryIndex.registerSubtitle(db, videoID: 1, url: url, lang: "", kind: "sidecar", model: "", cues: [])
        #expect(kind() == "translated")
        db.run("UPDATE subtitles SET kind='hidden'")
        LibraryIndex.registerSubtitle(db, videoID: 1, url: url, lang: "", kind: "sidecar", model: "", cues: [])
        #expect(kind() == "hidden")
        LibraryIndex.registerSubtitle(db, videoID: 1, url: url, lang: "ko", kind: "sidecar", model: "", cues: [], replacing: true)
        #expect(kind() == "sidecar")
    }
}
