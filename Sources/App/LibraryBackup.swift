import Foundation
import SQLite3

/// 라이브러리 파일의 백업과 되돌리기. 백업은 `backups` 폴더에 날짜별(library-…)과 형식을 바꾸기 직전(before-…)으로 나뉩니다.
enum LibraryBackup {
    struct Item: Identifiable, Hashable {
        var path: String
        var date: Date
        var videos: Int
        var id: String { path }
    }

    /// 되돌릴 수 있는 백업을 최근 것부터 돌려줍니다. 읽을 수 없는 파일은 뺍니다.
    static func list(in folder: String) -> [Item] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).compactMap { name -> Item? in
            guard name.hasSuffix(".sqlite"), name.hasPrefix("library-") || name.hasPrefix("before-") else { return nil }
            let path = folder + "/" + name
            guard let count = videoCount(path), let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
            return Item(path: path, date: date, videos: count)
        }
        .sorted { $0.date > $1.date }
    }

    /// 라이브러리 파일의 영상 수. 파일이 없거나 읽을 수 없으면 nil
    static func videoCount(_ path: String) -> Int? {
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close_v2(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM videos WHERE missing=0", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// 라이브러리를 크게 바꾸기 직전의 사본. 최근 5개를 남깁니다.
    static func beforeChange(_ library: String, in folder: String, now: Date = Date()) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Database.backUp(library, to: "\(folder)/before-\(stamp(now)).sqlite")
        let old = try fm.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("before-") && $0.hasSuffix(".sqlite") }.sorted().dropLast(5)
        for name in old { try? fm.removeItem(atPath: folder + "/" + name) }
    }

    /// 라이브러리를 백업으로 바꿉니다. 라이브러리를 열기 전에만 부릅니다.
    /// 지금 파일은 백업으로 남기고, 손상되어 백업할 수 없으면 파일을 그대로 옮겨 둡니다(replaced-…).
    static func restore(_ backup: String, to library: String, in folder: String, now: Date = Date()) throws {
        guard videoCount(backup) != nil else { throw CocoaError(.fileReadCorruptFile) }
        let fm = FileManager.default
        // 먼저 새 파일을 준비해, 도중에 실패해도 지금 라이브러리가 그대로 남게 함
        let ready = library + ".restore"
        try? fm.removeItem(atPath: ready)
        try fm.copyItem(atPath: backup, toPath: ready)
        let suffixes = ["", "-wal", "-shm"]
        if fm.fileExists(atPath: library) {
            if videoCount(library) != nil, (try? beforeChange(library, in: folder, now: now)) != nil {
                for s in suffixes where fm.fileExists(atPath: library + s) { try fm.removeItem(atPath: library + s) }
            } else {
                let aside = "\(folder)/replaced-\(stamp(now)).sqlite"
                for s in suffixes where fm.fileExists(atPath: library + s) { try fm.moveItem(atPath: library + s, toPath: aside + s) }
            }
        }
        try fm.moveItem(atPath: ready, toPath: library)
    }

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f.string(from: date)
    }
}
