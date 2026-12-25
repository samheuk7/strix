import Foundation

// 라이브러리 DB를 디스크의 실제 파일과 맞추는 부분. 화면이나 재생 기능과 떨어져 있어 `swift test`로 확인합니다.

enum LibraryIndex {
    struct FoundFile {
        var size: Int64
        var mtime: Double
    }

    /// 라이브러리에서 뺀 기록(휴지통, 폴더 제거, 사라진 파일 지우기)을 보관하는 기간
    static let keepRemovedDays = 60

    // MARK: 연결되지 않은 디스크

    /// 외장·네트워크 디스크가 연결되어 있지 않으면 true. 폴더가 삭제된 것과는 다릅니다.
    static func isOnDisconnectedVolume(_ path: String, volumes: String = "/Volumes") -> Bool {
        guard path.hasPrefix(volumes + "/"),
              let name = path.dropFirst(volumes.count + 1).split(separator: "/").first else { return false }
        let mount = volumes + "/" + name
        // 분리된 뒤 빈 폴더만 남아 있는 경우도 연결되지 않은 것으로 봄
        // 목록을 읽지 못하는 것은 접근 권한이 없는 것일 수 있으므로, 폴더 자체가 없을 때만 연결되지 않은 것으로 봄
        guard FileManager.default.fileExists(atPath: mount) else { return true }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: mount) else { return false }
        return items.isEmpty
    }

    /// 지금 파일 목록을 읽을 수 없는 최상위 폴더인지 (디스크가 연결되지 않았거나 접근 권한이 없음).
    static func isUnavailable(_ root: String) -> Bool {
        if isOnDisconnectedVolume(root) { return true }
        return FileManager.default.fileExists(atPath: root) && (try? FileManager.default.contentsOfDirectory(atPath: root)) == nil
    }

    // MARK: 라이브러리에서 빼기와 정리

    /// 목록에서 빼되 기록은 남겨 둡니다. 같은 파일이 다시 나타나면 태그·별점·북마크가 함께 돌아옵니다.
    static func remove(_ ids: [Int64], from db: Database, now: Double = Date().timeIntervalSince1970) {
        db.transaction {
            for id in ids {
                db.run("DELETE FROM cues_fts WHERE video_id=?", [id])
                db.run("UPDATE videos SET missing=1, trashed_at=? WHERE id=?", [now, id])
            }
        }
    }

    /// '사라진 파일' 중 지워도 되는 것. 디스크가 연결되지 않아 안 보이는 영상은 뺍니다.
    static func forgettable(_ db: Database, volumes: String = "/Volumes") -> [Int64] {
        var offline: [String: Bool] = [:]
        return db.query("SELECT id, path FROM videos WHERE missing=1 AND trashed_at IS NULL").compactMap { r in
            let folder = (r.string("path") as NSString).deletingLastPathComponent
            let off = offline[folder] ?? isOnDisconnectedVolume(folder, volumes: volumes)
            offline[folder] = off
            return off ? nil : r.int("id")
        }
    }

    /// 보관 기간이 지난 기록을 완전히 지우고, 딸린 파일(썸네일 등)을 지울 수 있게 id를 돌려줍니다.
    static func purgeRemoved(_ db: Database, now: Double = Date().timeIntervalSince1970) -> (videos: [Int64], bookmarks: [Int64]) {
        let limit = now - Double(keepRemovedDays) * 86400
        let ids = db.query("SELECT id FROM videos WHERE trashed_at IS NOT NULL AND trashed_at<?", [limit]).map { $0.int("id") }
        var marks: [Int64] = []
        db.transaction {
            for id in ids {
                marks += db.query("SELECT id FROM bookmarks WHERE video_id=?", [id]).map { $0.int("id") }
                delete(id, from: db)
            }
        }
        return (ids, marks)
    }

    private static func delete(_ id: Int64, from db: Database) {
        db.run("DELETE FROM cues_fts WHERE video_id=?", [id])
        db.run("DELETE FROM videos WHERE id=?", [id])
    }

    // MARK: 기록 합치기

    /// 사용자가 남긴 기록(별점, 메모, 태그, 북마크, 재생 기록)이 있는지.
    static func hasUserData(_ db: Database, _ id: Int64) -> Bool {
        db.scalarInt("""
            SELECT (SELECT COUNT(*) FROM videos WHERE id=? AND (rating>0 OR note<>'' OR play_count>0))
                 + (SELECT COUNT(*) FROM video_tags WHERE video_id=?) + (SELECT COUNT(*) FROM bookmarks WHERE video_id=?) AS n
            """, [id, id, id]) > 0
    }

    /// `from`의 별점·메모·태그·북마크·재생 기록을 `to`로 옮깁니다. `to`에 이미 있는 별점과 이어보기 위치는 그대로 둡니다.
    static func mergeUserData(from: Int64, to: Int64, in db: Database) {
        guard from != to,
              let a = db.query("SELECT * FROM videos WHERE id=?", [from]).first,
              let b = db.query("SELECT * FROM videos WHERE id=?", [to]).first else { return }
        db.run("INSERT OR IGNORE INTO video_tags(video_id, tag_id) SELECT ?, tag_id FROM video_tags WHERE video_id=?", [to, from])
        db.run("UPDATE bookmarks SET video_id=? WHERE video_id=?", [to, from])
        let notes = [b.string("note"), a.string("note")].filter { !$0.isEmpty }
        let note = notes.count == 2 && notes[0] == notes[1] ? notes[0] : notes.joined(separator: "\n\n")
        let played = [a.optDouble("last_played"), b.optDouble("last_played")].compactMap { $0 }.max()
        db.run("UPDATE videos SET rating=?, note=?, play_count=?, last_played=?, resume_pos=?, added=? WHERE id=?", [
            b.int("rating") > 0 ? b.int("rating") : a.int("rating"), note, a.int("play_count") + b.int("play_count"), played,
            b.double("resume_pos") > 0 ? b.double("resume_pos") : a.double("resume_pos"), min(a.double("added"), b.double("added")), to,
        ])
    }

    // MARK: 스캔 결과 반영

    struct Outcome {
        var added: [Int64] = []
        /// 라이브러리에서 뺐다가 돌아온 영상. 대사 검색에 자막을 다시 넣어야 합니다.
        var restored: [Int64] = []
        /// 같은 자리에서 내용이 바뀐 파일. 썸네일을 새로 만들어야 합니다.
        var changed: [Int64] = []
        /// 완전히 지운 기록. 딸린 파일도 지워야 합니다.
        var deleted: [Int64] = []
    }

    /// 새 파일이거나 내용이 바뀌어 지문을 다시 계산해야 하는 경로.
    static func needsHash(_ files: [String: FoundFile], in db: Database) -> [String] {
        var known: [String: Row] = [:]
        for r in db.query("SELECT path, size, mtime FROM videos") { known[r.string("path")] = r }
        return files.filter { path, f in
            guard let r = known[path] else { return true }
            return r.int("size") != f.size || abs(r.double("mtime") - f.mtime) > 1
        }.map(\.key)
    }

    /// 디스크에서 찾은 영상을 DB에 반영합니다. 모든 폴더를 읽은 뒤 한 번에 처리해야, 어느 폴더에서 어느 폴더로 옮겼든
    /// 사라진 기록과 새 파일을 이어 붙일 수 있습니다.
    /// - files: 폴더 id → 그 폴더에서 찾은 영상
    /// - skippedRoots: 이번에 읽지 못한 폴더(권한 없음, 디스크 연결 안 됨). 이 폴더의 기록은 이동한 것으로 보지 않습니다.
    static func apply(_ files: [Int64: [String: FoundFile]], hashes: [String: String], skippedRoots: Set<Int64>,
                      to db: Database, now: Double = Date().timeIntervalSince1970) -> Outcome {
        var out = Outcome()
        db.transaction {
            var all: [String: (root: Int64, file: FoundFile)] = [:]
            for (root, list) in files.sorted(by: { $0.key < $1.key }) {
                for (path, f) in list where all[path] == nil { all[path] = (root, f) }
            }
            var known: [String: Row] = [:]
            for r in db.query("SELECT id, root_id, path, size, mtime, qhash, missing, trashed_at FROM videos") {
                let path = r.string("path"), id = r.int("id")
                known[path] = r
                guard all[path] == nil else { continue }
                let root = r.int("root_id")
                if r.int("missing") != 0 {
                    // 폴더 없이 하나씩 추가한 영상은 파일이 돌아왔는지 직접 확인
                    if root == 0, r.optDouble("trashed_at") == nil, FileManager.default.fileExists(atPath: path) {
                        db.run("UPDATE videos SET missing=0 WHERE id=?", [id])
                    }
                    continue
                }
                if skippedRoots.contains(root) {
                    // 디스크가 빠진 것만 '사라진 파일'로 표시하고, 권한 문제로 못 읽은 폴더는 그대로 둠
                    if isOnDisconnectedVolume(path) { db.run("UPDATE videos SET missing=1 WHERE id=?", [id]) }
                } else if files[root] != nil || !FileManager.default.fileExists(atPath: path) {
                    db.run("UPDATE videos SET missing=1 WHERE id=?", [id])
                }
            }

            // 이동한 파일과 이어 붙일 수 있는 기록
            func candidates(_ hash: String) -> [Row] {
                db.query("SELECT id, root_id, path, title, trashed_at FROM videos WHERE qhash=? AND missing=1 ORDER BY trashed_at IS NOT NULL, id", [hash])
                    .filter { !skippedRoots.contains($0.int("root_id")) && !isOnDisconnectedVolume($0.string("path")) }
            }

            for (path, found) in all.sorted(by: { $0.key < $1.key }) {
                let f = found.file, title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                if let r = known[path] {
                    let id = r.int("id")
                    if r.optDouble("trashed_at") != nil {
                        db.run("UPDATE videos SET missing=0, trashed_at=NULL, root_id=?, probed=0 WHERE id=?", [found.root, id])
                        out.restored.append(id)
                    } else if r.int("missing") != 0 {
                        db.run("UPDATE videos SET missing=0 WHERE id=?", [id])
                    }
                    if r.int("root_id") != found.root, files[r.int("root_id")] == nil, !skippedRoots.contains(r.int("root_id")) {
                        db.run("UPDATE videos SET root_id=? WHERE id=?", [found.root, id])
                    }
                    if let h = hashes[path] {
                        db.run("UPDATE videos SET size=?, mtime=?, qhash=?, probed=0 WHERE id=?", [f.size, f.mtime, h, id])
                        if h != r.string("qhash") { out.changed.append(id) }
                    }
                    continue
                }
                let hash = hashes[path] ?? ""
                if !hash.isEmpty {
                    let list = candidates(hash)
                    if let old = list.first(where: { $0.string("title") == title }) ?? list.first {
                        relink(old.int("id"), to: path, title: title, root: found.root, mtime: f.mtime, in: db)
                        if old.optDouble("trashed_at") != nil { out.restored.append(old.int("id")) }
                        continue
                    }
                }
                out.added.append(db.run("INSERT INTO videos(root_id, path, title, size, mtime, added, qhash) VALUES(?,?,?,?,?,?,?)",
                                        [found.root, path, title, f.size, f.mtime, now, hash]))
            }

            // 이전 버전에서 끊어진 기록: 같은 내용의 파일이 지금 하나 있고 그쪽에 남긴 기록이 없으면 옮겨 붙임
            for old in db.query("SELECT id, root_id, path, qhash FROM videos WHERE missing=1 AND trashed_at IS NULL AND qhash<>''") {
                guard !skippedRoots.contains(old.int("root_id")), !isOnDisconnectedVolume(old.string("path")),
                      hasUserData(db, old.int("id")) else { continue }
                let present = db.query("SELECT id FROM videos WHERE qhash=? AND missing=0", [old.string("qhash")])
                guard present.count == 1, let new = present.first?.int("id"), !hasUserData(db, new) else { continue }
                mergeUserData(from: old.int("id"), to: new, in: db)
                delete(old.int("id"), from: db)
                out.deleted.append(old.int("id"))
            }
        }
        return out
    }

    private static func relink(_ id: Int64, to path: String, title: String, root: Int64, mtime: Double, in db: Database) {
        db.run("UPDATE videos SET path=?, root_id=?, title=?, missing=0, trashed_at=NULL, mtime=?, probed=0 WHERE id=?", [path, root, title, mtime, id])
        followSubtitles(of: id, to: path, in: db)
    }

    /// 파일 하나를 바로 등록합니다 (끌어다 놓기, 폴더 감시). 옮긴 파일이면 새로 만들지 않고 원래 기록을 이어 씁니다.
    static func register(_ path: String, file: FoundFile, hash: String, root: Int64, in db: Database,
                         now: Double = Date().timeIntervalSince1970) -> (id: Int64, isNew: Bool, restored: Bool, changed: Bool) {
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        if let r = db.query("SELECT id, root_id, qhash, trashed_at FROM videos WHERE path=?", [path]).first {
            let id = r.int("id"), removed = r.optDouble("trashed_at") != nil
            db.run("UPDATE videos SET size=?, mtime=?, qhash=?, missing=0, trashed_at=NULL, root_id=? WHERE id=?",
                   [file.size, file.mtime, hash, root != 0 || removed ? root : r.int("root_id"), id])
            return (id, false, removed, r.string("qhash") != hash)
        }
        if !hash.isEmpty {
            // 아직 스캔하지 않아 '사라진 파일'로 표시되지 않은 기록도 있으므로 파일이 있는지 직접 확인
            let gone = db.query("SELECT id, path, title, trashed_at FROM videos WHERE qhash=? ORDER BY trashed_at IS NOT NULL, id", [hash]).filter {
                !FileManager.default.fileExists(atPath: $0.string("path")) && !isOnDisconnectedVolume($0.string("path"))
            }
            if let old = gone.first(where: { $0.string("title") == title }) ?? gone.first {
                relink(old.int("id"), to: path, title: title, root: root, mtime: file.mtime, in: db)
                return (old.int("id"), false, old.optDouble("trashed_at") != nil, false)
            }
        }
        let id = db.run("INSERT INTO videos(root_id, path, title, size, mtime, added, qhash) VALUES(?,?,?,?,?,?,?)",
                        [root, path, title, file.size, file.mtime, now, hash])
        return (id, true, false, false)
    }

    /// 돌아온 영상의 자막을 대사 검색에 다시 넣습니다.
    static func reindexSubtitles(of id: Int64, in db: Database) {
        for s in db.query("SELECT id, path FROM subtitles WHERE video_id=? AND kind<>?", [id, hiddenKind]) {
            guard let cues = try? SubtitleIO.load(URL(fileURLWithPath: s.string("path"))) else { continue }
            indexCues(db, subID: s.int("id"), videoID: id, cues: cues)
        }
    }

    /// 영상과 함께 옮긴 자막 파일을 새 위치로 연결합니다.
    private static func followSubtitles(of id: Int64, to path: String, in db: Database) {
        let dir = (path as NSString).deletingLastPathComponent
        for s in db.query("SELECT id, path FROM subtitles WHERE video_id=?", [id]) {
            let old = s.string("path")
            let new = dir + "/" + (old as NSString).lastPathComponent
            guard new != old, !FileManager.default.fileExists(atPath: old), FileManager.default.fileExists(atPath: new),
                  db.query("SELECT id FROM subtitles WHERE video_id=? AND path=?", [id, new]).isEmpty else { continue }
            db.run("UPDATE subtitles SET path=? WHERE id=?", [new, s.int("id")])
        }
    }

    // MARK: 자막 기록

    /// 사용자가 '목록에서만 빼기'로 숨긴 자막. 파일이 옆에 남아 있어도 스캔이나 재생 때 다시 나타나지 않습니다.
    static let hiddenKind = "hidden"

    /// 자막 파일을 등록하고 대사 검색에 넣습니다. 파일 이름만 보고 찾은 자막(sidecar)이 Strix가 만든 자막이나
    /// 숨긴 자막과 같은 파일이면 원래 종류를 유지합니다. `replacing`은 사용자가 직접 고른 경우입니다.
    static func registerSubtitle(_ db: Database, videoID: Int64, url: URL, lang: String, kind: String, model: String,
                                 cues: [Cue]?, replacing: Bool = false) {
        if kind == "sidecar", !replacing,
           let old = db.query("SELECT kind FROM subtitles WHERE video_id=? AND path=?", [videoID, url.path]).first?.string("kind"),
           old != "sidecar" {
            if old == hiddenKind { return }
        } else {
            db.run("""
                INSERT INTO subtitles(video_id, lang, kind, path, created, model) VALUES(?,?,?,?,?,?)
                ON CONFLICT(video_id, path) DO UPDATE SET lang=excluded.lang, kind=excluded.kind, model=excluded.model, created=excluded.created
                """, [videoID, lang, kind, url.path, Date().timeIntervalSince1970, model])
        }
        guard let sid = db.query("SELECT id FROM subtitles WHERE video_id=? AND path=?", [videoID, url.path]).first?.int("id") else { return }
        indexCues(db, subID: sid, videoID: videoID, cues: cues ?? ((try? SubtitleIO.load(url)) ?? []))
    }

    static func indexCues(_ db: Database, subID: Int64, videoID: Int64, cues: [Cue]) {
        db.transaction {
            db.run("DELETE FROM cues_fts WHERE sub_id=?", [subID])
            for c in cues {
                let text = c.translation.map { c.text + " " + $0 } ?? c.text
                db.run("INSERT INTO cues_fts(text, video_id, sub_id, start) VALUES(?,?,?,?)", [text, videoID, subID, c.start])
            }
        }
    }

    /// 스캔한 폴더의 자막 파일을 영상과 맞춥니다. 다른 영상의 자막으로 잘못 등록된 것은 빼고, 새로 생긴 자막은 등록합니다.
    /// - names: 폴더 경로 → 그 폴더의 파일 이름
    static func syncSidecars(_ names: [String: [String]], in db: Database) {
        var registered: [Int64: [Row]] = [:]
        for r in db.query("SELECT id, video_id, path, kind FROM subtitles") { registered[r.int("video_id"), default: []].append(r) }
        var byFolder: [String: [Row]] = [:]
        for v in db.query("SELECT id, path FROM videos WHERE missing=0 AND probed=1") {
            byFolder[(v.string("path") as NSString).deletingLastPathComponent, default: []].append(v)
        }
        for (dir, videos) in byFolder {
            guard let list = names[dir], list.contains(where: { subtitleExtensions.contains(($0 as NSString).pathExtension.lowercased()) }) else { continue }
            let index = SidecarIndex(names: list)
            for v in videos {
                let id = v.int("id"), name = (v.string("path") as NSString).lastPathComponent
                let subs = registered[id] ?? []
                for s in subs where s.string("kind") == "sidecar" {
                    let p = s.string("path")
                    guard (p as NSString).deletingLastPathComponent == dir,
                          index.belongsToOther((p as NSString).lastPathComponent, than: name) else { continue }
                    db.run("DELETE FROM cues_fts WHERE sub_id=?", [s.int("id")])
                    db.run("DELETE FROM subtitles WHERE id=?", [s.int("id")])
                }
                let known = Set(subs.map { $0.string("path") })
                for sub in index.subtitles(of: name) where !known.contains(dir + "/" + sub) {
                    registerSubtitle(db, videoID: id, url: URL(fileURLWithPath: dir + "/" + sub),
                                     lang: SubtitleIO.guessLanguage(fromFileName: sub), kind: "sidecar", model: "", cues: nil)
                }
            }
        }
    }
}

// MARK: - 자막 파일의 주인 찾기

/// 한 폴더 안에서 자막 파일이 어느 영상의 것인지 이름으로 정합니다.
/// "1.mp4"가 "10.srt"를 가져가지 않도록 이름이 끊기는 자리까지 비교하고, 후보가 여럿이면 가장 길게 일치하는 영상의 자막으로 봅니다.
struct SidecarIndex {
    private var owners: [String: String] = [:]       // 자막 파일 이름 → 영상 이름(확장자 뺀 비교용)
    private var byStem: [String: [String]] = [:]

    init(names: [String]) {
        let visible = names.filter { !$0.hasPrefix(".") }
        let stems = Set(visible.filter { videoExtensions.contains(($0 as NSString).pathExtension.lowercased()) }.map(Self.stem))
        guard !stems.isEmpty else { return }
        for name in visible.sorted() where subtitleExtensions.contains((name as NSString).pathExtension.lowercased()) {
            let s = Self.stem(name)
            var end = s.endIndex
            while end > s.startIndex {
                let head = String(s[..<end])
                if stems.contains(head), Self.isSuffix(s[end...]) {
                    owners[name] = head
                    byStem[head, default: []].append(name)
                    break
                }
                end = s.index(before: end)
            }
        }
    }

    static func stem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 영상 이름 뒤에 붙은 부분이 언어나 설명인지. "1"과 "10", "1화"와 "1-2화"처럼 번호가 이어지면 다른 영상으로 봅니다.
    private static func isSuffix(_ rest: Substring) -> Bool {
        guard let first = rest.first else { return true }
        guard "._- [(".contains(first) else { return false }
        let word = rest.drop { "._- [(".contains($0) }.prefix { $0.isLetter || $0.isNumber }
        // 연도("Movie.2019.srt")는 설명으로 봄
        return !(word.first?.isNumber ?? false) || (word.count == 4 && word.allSatisfy(\.isNumber)) || word.contains(where: \.isLetter) && word.count > 3
    }

    func subtitles(of videoName: String) -> [String] { byStem[Self.stem(videoName)] ?? [] }

    func belongsToOther(_ subtitleName: String, than videoName: String) -> Bool {
        guard let owner = owners[subtitleName] else { return false }
        return owner != Self.stem(videoName)
    }
}
