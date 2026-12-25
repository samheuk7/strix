import Foundation
import SQLite3

enum SQLValue: Hashable {
    case int(Int64)
    case double(Double)
    case text(String)
    case null
}

protocol SQLConvertible { var sqlValue: SQLValue { get } }
extension Int: SQLConvertible { var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLConvertible { var sqlValue: SQLValue { .int(self) } }
extension Double: SQLConvertible { var sqlValue: SQLValue { .double(self) } }
extension String: SQLConvertible { var sqlValue: SQLValue { .text(self) } }
extension Bool: SQLConvertible { var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension Optional: SQLConvertible where Wrapped: SQLConvertible {
    var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

struct Row {
    var values: [String: SQLValue]
    func int(_ k: String) -> Int64 {
        switch values[k] { case .int(let v): return v; case .double(let d): return Int64(d); case .text(let s): return Int64(s) ?? 0; default: return 0 }
    }
    func double(_ k: String) -> Double {
        switch values[k] { case .int(let v): return Double(v); case .double(let d): return d; case .text(let s): return Double(s) ?? 0; default: return 0 }
    }
    func optDouble(_ k: String) -> Double? {
        if case .null = values[k] ?? .null { return nil }
        return double(k)
    }
    func string(_ k: String) -> String {
        switch values[k] { case .text(let s): return s; case .int(let v): return String(v); case .double(let d): return String(d); default: return "" }
    }
}

enum DBError: Error, LocalizedError {
    case sqlite(String)
    var errorDescription: String? { if case .sqlite(let m) = self { return L("DB 오류: \(m)") }; return nil }
}

/// Small thread-safe SQLite wrapper (serialized connection).
final class Database: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    /// 읽거나 기록하지 못한 오류(디스크가 가득 참, 파일 손상 등)를 알립니다. 어느 스레드에서든 불릴 수 있습니다.
    var onError: (@Sendable (String) -> Void)?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// - backups: 라이브러리 형식을 바꿔야 하면, 바꾸기 전에 이 폴더에 사본을 만듭니다.
    init(path: String, backups: String? = nil) throws {
        if sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            throw DBError.sqlite(String(cString: sqlite3_errmsg(handle)))
        }
        sqlite3_busy_timeout(handle, 5000)
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try migrate(path: path, backups: backups)
        try checkReadable()
    }

    deinit { sqlite3_close_v2(handle) }

    func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DBError.sqlite(msg)
        }
    }

    @discardableResult
    func run(_ sql: String, _ args: [SQLConvertible] = []) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard let stmt = prepare(sql, args) else { return 0 }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            let message = String(cString: sqlite3_errmsg(handle))
            NSLog("Strix SQL error: %@ — %@", message, sql)
            // 중복 값처럼 정상적으로 걸러지는 경우는 알리지 않음
            if rc != SQLITE_CONSTRAINT { onError?(message) }
        }
        return sqlite3_last_insert_rowid(handle)
    }

    func query(_ sql: String, _ args: [SQLConvertible] = []) -> [Row] {
        lock.lock(); defer { lock.unlock() }
        guard let stmt = prepare(sql, args) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        let n = sqlite3_column_count(stmt)
        var names: [String] = []
        for i in 0..<n { names.append(String(cString: sqlite3_column_name(stmt, i))) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            var dict: [String: SQLValue] = [:]
            dict.reserveCapacity(Int(n))
            for i in 0..<n {
                let v: SQLValue
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: v = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: v = .double(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: v = .text(String(cString: sqlite3_column_text(stmt, i)))
                default: v = .null
                }
                dict[names[Int(i)]] = v
            }
            rows.append(Row(values: dict))
            rc = sqlite3_step(stmt)
        }
        if rc != SQLITE_DONE {
            let message = String(cString: sqlite3_errmsg(handle))
            NSLog("Strix SQL read error: %@ — %@", message, sql)
            onError?(message)
        }
        return rows
    }

    func scalarInt(_ sql: String, _ args: [SQLConvertible] = []) -> Int64 {
        query(sql, args).first.map { $0.values.values.first.map { v -> Int64 in
            if case .int(let i) = v { return i }; return 0 } ?? 0 } ?? 0
    }

    func transaction(_ body: () throws -> Void) rethrows {
        lock.lock(); defer { lock.unlock() }
        try? exec("BEGIN IMMEDIATE")
        do { try body(); try? exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }

    private func prepare(_ sql: String, _ args: [SQLConvertible]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(handle))
            NSLog("Strix SQL prepare error: %@ — %@", message, sql)
            onError?(message)
            return nil
        }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a.sqlValue {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, Database.transient)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return stmt
    }

    // MARK: - Backup

    /// 열려 있는 라이브러리를 멈추지 않고 사본을 만듭니다 (별도 연결로 읽음). 다 쓴 뒤에 이름을 바꾸므로 만들다 만 사본이 남지 않습니다.
    static func backUp(_ source: String, to target: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(source, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw DBError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_busy_timeout(db, 5000)
        let part = target + ".part"
        try? FileManager.default.removeItem(atPath: part)
        let quoted = part.replacingOccurrences(of: "'", with: "''")
        guard sqlite3_exec(db, "VACUUM INTO '\(quoted)'", nil, nil, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            try? FileManager.default.removeItem(atPath: part)
            throw DBError.sqlite(message)
        }
        try? FileManager.default.removeItem(atPath: target)
        try FileManager.default.moveItem(atPath: part, toPath: target)
    }

    /// 하루에 한 번 `folder`에 사본을 만들고 최근 것만 남깁니다. 오늘 만든 사본이 있거나 라이브러리가 비어 있으면 아무것도 하지 않습니다.
    @discardableResult
    static func dailyBackUp(_ source: String, in folder: String, keep: Int = 5, now: Date = Date()) throws -> Bool {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let fm = FileManager.default
        let target = folder + "/library-\(day.string(from: now)).sqlite"
        guard !fm.fileExists(atPath: target), (LibraryBackup.videoCount(source) ?? 0) > 0 else { return false }
        try backUp(source, to: target)
        let old = try fm.contentsOfDirectory(atPath: folder)
            .filter { $0.hasPrefix("library-") && $0.hasSuffix(".sqlite") }.sorted().dropLast(keep)
        for name in old { try? fm.removeItem(atPath: folder + "/" + name) }
        return true
    }

    // MARK: - Schema

    /// 앱이 쓰는 열이 모두 있는지 확인합니다. 읽지 못하는 라이브러리를 빈 목록으로 보여 주지 않고 오류로 알리기 위함입니다.
    private func checkReadable() throws {
        for sql in ["SELECT id, path, name, added FROM roots",
                    "SELECT id, root_id, path, title, size, mtime, added, duration, width, height, vcodec, acodec, bitrate, audio_tracks, sub_tracks, qhash, rating, play_count, last_played, resume_pos, note, missing, probed, trashed_at FROM videos",
                    "SELECT id, name, color, category FROM tags", "SELECT video_id, tag_id FROM video_tags",
                    "SELECT id, video_id, time, title, created FROM bookmarks",
                    "SELECT id, video_id, lang, kind, path, created, model, edited FROM subtitles",
                    "SELECT text, video_id, sub_id, start FROM cues_fts"] {
            try exec(sql + " LIMIT 1")
        }
    }

    private func migrate(path: String, backups: String?) throws {
        let version = scalarInt("PRAGMA user_version")
        if version < 1 {
            try exec("""
            CREATE TABLE IF NOT EXISTS roots(
                id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, name TEXT NOT NULL, added REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS videos(
                id INTEGER PRIMARY KEY,
                root_id INTEGER, path TEXT UNIQUE NOT NULL, title TEXT NOT NULL,
                size INTEGER DEFAULT 0, mtime REAL DEFAULT 0, added REAL NOT NULL,
                duration REAL DEFAULT 0, width INTEGER DEFAULT 0, height INTEGER DEFAULT 0,
                vcodec TEXT DEFAULT '', acodec TEXT DEFAULT '', bitrate INTEGER DEFAULT 0,
                audio_tracks INTEGER DEFAULT 0, sub_tracks INTEGER DEFAULT 0,
                qhash TEXT DEFAULT '', rating INTEGER DEFAULT 0, play_count INTEGER DEFAULT 0,
                last_played REAL, resume_pos REAL DEFAULT 0, note TEXT DEFAULT '',
                missing INTEGER DEFAULT 0, probed INTEGER DEFAULT 0, thumb_ver INTEGER DEFAULT 0);
            CREATE INDEX IF NOT EXISTS idx_videos_qhash ON videos(qhash);
            CREATE INDEX IF NOT EXISTS idx_videos_root ON videos(root_id);
            CREATE TABLE IF NOT EXISTS tags(
                id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, color TEXT DEFAULT '', category TEXT DEFAULT '');
            CREATE TABLE IF NOT EXISTS video_tags(
                video_id INTEGER NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                tag_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                PRIMARY KEY(video_id, tag_id));
            CREATE TABLE IF NOT EXISTS bookmarks(
                id INTEGER PRIMARY KEY, video_id INTEGER NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                time REAL NOT NULL, title TEXT DEFAULT '', created REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS subtitles(
                id INTEGER PRIMARY KEY, video_id INTEGER NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
                lang TEXT DEFAULT '', kind TEXT DEFAULT '', path TEXT NOT NULL, created REAL NOT NULL,
                model TEXT DEFAULT '', UNIQUE(video_id, path));
            CREATE VIRTUAL TABLE IF NOT EXISTS cues_fts USING fts5(
                text, video_id UNINDEXED, sub_id UNINDEXED, start UNINDEXED, tokenize='trigram');
            CREATE TABLE IF NOT EXISTS jobs(
                id INTEGER PRIMARY KEY, video_id INTEGER, kind TEXT NOT NULL, params TEXT DEFAULT '{}',
                state TEXT NOT NULL, progress REAL DEFAULT 0, message TEXT DEFAULT '', created REAL NOT NULL);
            PRAGMA user_version = 1;
            """)
        }
        // trashed_at: 라이브러리에서 뺀 시각. 기록을 바로 지우지 않고 보관해 두었다가 파일이 돌아오면 다시 연결함
        // edited: 사용자가 직접 고친 자막. 자막을 다시 만들 때 덮어쓰지 않음
        // 공개 전 개발 버전에서 만든 라이브러리는 버전 번호가 이미 더 높을 수 있으므로, 번호가 아니라 실제 열이 있는지를 봄
        var changes: [String] = []
        if !hasColumn("trashed_at", in: "videos") { changes.append("ALTER TABLE videos ADD COLUMN trashed_at REAL;") }
        if !hasColumn("edited", in: "subtitles") { changes.append("ALTER TABLE subtitles ADD COLUMN edited INTEGER DEFAULT 0;") }
        if version < 2 { changes.append("PRAGMA user_version = 2;") }
        guard !changes.isEmpty else { return }
        if let backups, scalarInt("SELECT COUNT(*) FROM videos") > 0 { try LibraryBackup.beforeChange(path, in: backups) }
        do { try exec("BEGIN IMMEDIATE; " + changes.joined(separator: " ") + " COMMIT;") } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func hasColumn(_ column: String, in table: String) -> Bool {
        query("PRAGMA table_info(\(table))").contains { $0.string("name") == column }
    }
}
