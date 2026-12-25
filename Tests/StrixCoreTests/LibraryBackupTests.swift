import Foundation
import Testing
@testable import StrixCore

@Suite struct LibraryBackupTests {
    private let folder: String
    private var library: String { folder + "/library.sqlite" }
    private var backups: String { folder + "/backups" }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("strix-backup-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    private func add(_ db: Database, _ path: String) { db.run("INSERT INTO videos(root_id, path, title, added, rating) VALUES(1,?,'t',1,5)", [path]) }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: backups)) ?? []).sorted() }

    @Test func backsUpBeforeChangingTheFormatOnly() throws {
        do {
            let db = try Database(path: library, backups: backups)
            add(db, "/a.mp4")
            #expect(names().isEmpty)
            try db.exec("ALTER TABLE videos DROP COLUMN trashed_at; ALTER TABLE subtitles DROP COLUMN edited;")
        }
        do { _ = try Database(path: library, backups: backups) }
        #expect(names().count == 1)
        #expect(LibraryBackup.list(in: backups).map(\.videos) == [1])
        do { _ = try Database(path: library, backups: backups) }
        #expect(names().count == 1)
    }

    @Test func restoresAndKeepsTheReplacedLibrary() throws {
        try FileManager.default.createDirectory(atPath: backups, withIntermediateDirectories: true)
        do {
            let db = try Database(path: library)
            add(db, "/a.mp4")
            #expect(try Database.dailyBackUp(library, in: backups))
            db.run("DELETE FROM videos")
            add(db, "/b.mp4"); add(db, "/c.mp4")
        }
        let backup = try #require(LibraryBackup.list(in: backups).first)
        #expect(backup.videos == 1)
        try LibraryBackup.restore(backup.path, to: library, in: backups)
        do {
            let db = try Database(path: library, backups: backups)
            #expect(db.query("SELECT path, rating FROM videos").map { $0.string("path") } == ["/a.mp4"])
        }
        #expect(LibraryBackup.list(in: backups).map(\.videos).sorted() == [1, 2])
    }

    @Test func damagedLibraryIsReportedAndCanBeRestored() throws {
        try FileManager.default.createDirectory(atPath: backups, withIntermediateDirectories: true)
        do {
            let db = try Database(path: library)
            add(db, "/a.mp4")
            #expect(try Database.dailyBackUp(library, in: backups))
        }
        for s in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: library + s) }
        try Data(repeating: 7, count: 8192).write(to: URL(fileURLWithPath: library))
        #expect(throws: (any Error).self) { try Database(path: library, backups: backups) }
        let backup = try #require(LibraryBackup.list(in: backups).first)
        try LibraryBackup.restore(backup.path, to: library, in: backups)
        #expect(try Database(path: library).scalarInt("SELECT COUNT(*) FROM videos") == 1)
        #expect(names().contains { $0.hasPrefix("replaced-") })
        // 읽을 수 없는 파일로는 되돌리지 않음
        #expect(throws: (any Error).self) { try LibraryBackup.restore(backups + "/none.sqlite", to: library, in: backups) }
        #expect(LibraryBackup.videoCount(library) == 1)
    }

    @Test func missingColumnsAreAnErrorNotAnEmptyList() throws {
        do {
            let db = try Database(path: library)
            try db.exec("ALTER TABLE videos DROP COLUMN rating")
        }
        #expect(throws: (any Error).self) { try Database(path: library) }
    }

    @Test func emptyLibraryDoesNotPushOutGoodBackups() throws {
        try FileManager.default.createDirectory(atPath: backups, withIntermediateDirectories: true)
        _ = try Database(path: library)
        #expect(try !Database.dailyBackUp(library, in: backups))
        #expect(names().isEmpty)
    }
}
