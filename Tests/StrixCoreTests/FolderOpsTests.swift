import Foundation
import Testing
@testable import StrixCore

/// Folder editing moves real files, so these run against real temporary folders:
/// nothing may be overwritten, and the library must keep every video's id (tags, ratings, subtitles hang on it).
@Suite("Folder editing")
struct FolderOpsTests {
    private func tempDir() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-foldertest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath().path
    }

    private func write(_ path: String, _ text: String = "x") throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private func addVideo(_ db: Database, root: Int64, _ path: String, missing: Bool = false) -> Int64 {
        db.run("INSERT INTO videos(root_id, path, title, added, missing) VALUES(?,?,?,?,?)", [root, path, "t", 1.0, missing])
    }

    private func path(_ db: Database, _ id: Int64) -> String {
        db.query("SELECT path FROM videos WHERE id=?", [id]).first?.string("path") ?? ""
    }

    @Test func insideComparesWholeNames() {
        #expect(FolderOps.isInside("/v/a/b.mp4", "/v/a"))
        #expect(FolderOps.isInside("/v/a", "/v/a"))
        #expect(!FolderOps.isInside("/v/ab/c.mp4", "/v/a"))
        #expect(!FolderOps.isInside("/v", "/v/a"))
    }

    @Test func relocatesAcrossHangulForms() {
        let nfd = "/v/영화".decomposedStringWithCanonicalMapping
        #expect(FolderOps.relocated(nfd + "/a.mp4", by: PathMove(from: "/v/영화", to: "/v/드라마")) == "/v/드라마/a.mp4")
        #expect(FolderOps.relocated("/v/other/a.mp4", by: PathMove(from: "/v/영화", to: "/v/드라마")) == nil)
    }

    @Test(arguments: ["", "   ", "a/b", "a:b", ".hidden", "..", "a\nb"])
    func rejectsBadNames(_ name: String) {
        #expect(throws: FolderOpError.self) { try FolderOps.validatedName(name) }
    }

    @Test func createTrimsNameAndRefusesDuplicates() throws {
        let dir = try tempDir()
        #expect(try FolderOps.createFolder(named: " 새 폴더 ", in: dir) == dir + "/새 폴더")
        #expect(exists(dir + "/새 폴더"))
        #expect(throws: FolderOpError.exists("새 폴더")) { try FolderOps.createFolder(named: "새 폴더", in: dir) }
    }

    @Test func renameNeverOverwrites() throws {
        let dir = try tempDir()
        try write(dir + "/a/1.mp4", "one")
        try write(dir + "/b/2.mp4", "two")
        #expect(throws: FolderOpError.exists("b")) { try FolderOps.renameFolder(dir + "/a", to: "b") }
        #expect(exists(dir + "/a/1.mp4") && exists(dir + "/b/2.mp4"))
        // An empty folder of that name must not be replaced either (plain rename(2) would).
        _ = try FolderOps.createFolder(named: "empty", in: dir)
        #expect(throws: FolderOpError.exists("empty")) { try FolderOps.renameFolder(dir + "/a", to: "empty") }
        let move = try FolderOps.renameFolder(dir + "/a", to: "c")
        #expect(move == PathMove(from: dir + "/a", to: dir + "/c"))
        #expect(exists(dir + "/c/1.mp4") && !exists(dir + "/a"))
    }

    @Test func renameCanChangeOnlyLetterCase() throws {
        let dir = try tempDir()
        try write(dir + "/movies/1.mp4")
        _ = try FolderOps.renameFolder(dir + "/movies", to: "Movies")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir) == ["Movies"])
        #expect(exists(dir + "/Movies/1.mp4"))
    }

    @Test func folderCannotMoveIntoItself() throws {
        let dir = try tempDir()
        try write(dir + "/a/sub/1.mp4")
        #expect(throws: FolderOpError.intoItself) { try FolderOps.moveFolder(dir + "/a", into: dir + "/a/sub") }
        #expect(throws: FolderOpError.intoItself) { try FolderOps.moveFolder(dir + "/a", into: dir + "/a") }
        #expect(throws: FolderOpError.sameLocation) { try FolderOps.moveFolder(dir + "/a", into: dir) }
        #expect(exists(dir + "/a/sub/1.mp4"))
    }

    @Test func videoTakesOnlyItsOwnSubtitles() throws {
        let dir = try tempDir()
        for f in ["ep1.mp4", "ep1.ko.srt", "ep1.srt", "ep10.mp4", "ep10.ko.srt", "note.txt"] { try write(dir + "/" + f) }
        let dest = try FolderOps.createFolder(named: "d", in: dir)
        _ = try FolderOps.moveVideo(dir + "/ep1.mp4", into: dest)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dest).sorted() == ["ep1.ko.srt", "ep1.mp4", "ep1.srt"])
        #expect(exists(dir + "/ep10.mp4") && exists(dir + "/ep10.ko.srt") && exists(dir + "/note.txt"))
    }

    @Test func sharedOrConflictingSubtitleStays() throws {
        let dir = try tempDir()
        let dest = try FolderOps.createFolder(named: "d", in: dir)
        for f in ["a.mp4", "a.mkv", "a.srt", "b.mp4", "b.srt"] { try write(dir + "/" + f) }
        try write(dest + "/b.srt", "keep")
        #expect(try FolderOps.moveVideo(dir + "/a.mp4", into: dest).count == 1)
        #expect(exists(dir + "/a.srt"))
        #expect(try FolderOps.moveVideo(dir + "/b.mp4", into: dest).count == 1)
        #expect(exists(dir + "/b.srt"))
        #expect(try String(contentsOfFile: dest + "/b.srt", encoding: .utf8) == "keep")
    }

    @Test func videoMoveNeverOverwrites() throws {
        let dir = try tempDir()
        try write(dir + "/a.mp4", "new"); try write(dir + "/a.srt"); try write(dir + "/d/a.mp4", "old")
        #expect(throws: FolderOpError.exists("a.mp4")) { try FolderOps.moveVideo(dir + "/a.mp4", into: dir + "/d") }
        #expect(exists(dir + "/a.mp4") && exists(dir + "/a.srt"))
        #expect(try String(contentsOfFile: dir + "/d/a.mp4", encoding: .utf8) == "old")
    }

    @Test func databaseFollowsRenameAndKeepsIDs() throws {
        let db = try Database(path: ":memory:")
        let root = db.run("INSERT INTO roots(path, name, added) VALUES('/v','v',1)")
        let inside = addVideo(db, root: root, "/v/a/x/1.mp4")
        let sibling = addVideo(db, root: root, "/v/ab/2.mp4")
        db.run("INSERT INTO subtitles(video_id, path, created) VALUES(?,?,?)", [inside, "/v/a/x/1.ko.srt", 1.0])
        FolderOps.apply([PathMove(from: "/v/a", to: "/v/b")], to: db)
        #expect(path(db, inside) == "/v/b/x/1.mp4")
        #expect(path(db, sibling) == "/v/ab/2.mp4")
        #expect(db.query("SELECT path FROM subtitles").first?.string("path") == "/v/b/x/1.ko.srt")
    }

    @Test func databaseFollowsRootRenameAndMoveBetweenRoots() throws {
        let db = try Database(path: ":memory:")
        let r1 = db.run("INSERT INTO roots(path, name, added) VALUES('/v','v',1)")
        let r2 = db.run("INSERT INTO roots(path, name, added) VALUES('/w','w',1)")
        let id = addVideo(db, root: r1, "/v/1.mp4")
        FolderOps.apply([PathMove(from: "/v", to: "/new")], to: db)
        #expect(db.query("SELECT path, name FROM roots WHERE id=?", [r1]).first?.string("name") == "new")
        #expect(path(db, id) == "/new/1.mp4")
        FolderOps.apply([PathMove(from: "/new/1.mp4", to: "/w/1.mp4")], to: db)
        #expect(db.scalarInt("SELECT root_id FROM videos WHERE id=?", [id]) == r2)
    }

    @Test func recordAlreadyAtNewPathDoesNotBlockTheMove() throws {
        let db = try Database(path: ":memory:")
        let root = db.run("INSERT INTO roots(path, name, added) VALUES('/v','v',1)")
        let moved = addVideo(db, root: root, "/v/a/1.mp4")
        let gone = addVideo(db, root: root, "/v/b/1.mp4", missing: true)
        FolderOps.apply([PathMove(from: "/v/a/1.mp4", to: "/v/b/1.mp4")], to: db)
        #expect(path(db, moved) == "/v/b/1.mp4")
        // The missing file's record (tags, rating) is kept so it can still be relinked by content.
        #expect(path(db, gone) != "/v/b/1.mp4" && !path(db, gone).isEmpty)
    }

    @Test func trashedFolderKeepsRecordsAsMissing() throws {
        let db = try Database(path: ":memory:")
        let root = db.run("INSERT INTO roots(path, name, added) VALUES('/v','v',1)")
        let a = addVideo(db, root: root, "/v/a/1.mp4"), b = addVideo(db, root: root, "/v/ab/2.mp4")
        FolderOps.markMissing(inside: "/v/a", db: db)
        #expect(db.scalarInt("SELECT missing FROM videos WHERE id=?", [a]) == 1)
        #expect(db.scalarInt("SELECT missing FROM videos WHERE id=?", [b]) == 0)
    }
}
