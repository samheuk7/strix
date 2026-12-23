import Foundation

// 디스크의 실제 폴더를 만들고, 이름을 바꾸고, 옮기는 작업과 그에 맞춘 라이브러리 DB 경로 갱신.
// 화면 코드와 분리해 두어 `swift test`로 검사합니다.

enum FolderOpError: Error, LocalizedError, Equatable {
    case emptyName
    case badName(String)
    case nameTooLong
    case exists(String)
    case notFound(String)
    case notAFolder(String)
    case intoItself
    case sameLocation
    case otherVolume
    case system(String)

    var errorDescription: String? {
        switch self {
        case .emptyName: return L("이름을 입력하세요.")
        case .badName(let why): return why
        case .nameTooLong: return L("이름이 너무 깁니다.")
        case .exists(let name): return L("같은 위치에 ‘\(name)’이(가) 이미 있습니다. 다른 이름을 사용하세요.")
        case .notFound(let name): return L("‘\(name)’을(를) 찾을 수 없습니다. 디스크가 연결되어 있는지 확인하거나 라이브러리를 다시 스캔하세요.")
        case .notAFolder(let name): return L("‘\(name)’은(는) 폴더가 아닙니다.")
        case .intoItself: return L("폴더를 자기 자신이나 그 하위 폴더로 옮길 수 없습니다.")
        case .sameLocation: return L("이미 그 폴더에 있습니다.")
        case .otherVolume: return L("다른 디스크로는 옮길 수 없습니다. Finder에서 옮긴 뒤 라이브러리를 다시 스캔하세요.")
        case .system(let message): return message
        }
    }
}

/// 디스크에서 실제로 일어난 이동 하나 (폴더이면 그 아래 항목도 모두 함께 옮겨진 것).
struct PathMove: Equatable, Sendable {
    var from: String
    var to: String
}

enum FolderOps {
    // MARK: 경로 계산

    /// `path`가 `folder` 자신이거나 그 아래이면 true. 구성 요소 단위로 비교하므로 "/v/ab"는 "/v/a"의 하위가 아니며,
    /// 한글 자모가 합쳐진 이름과 풀어진 이름도 같은 이름으로 봅니다.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        suffix(of: path, under: folder) != nil
    }

    /// 이동한 뒤의 경로. 그 이동과 관계없는 경로이면 nil.
    static func relocated(_ path: String, by move: PathMove) -> String? {
        guard let rest = suffix(of: path, under: move.from) else { return nil }
        return rest.isEmpty ? move.to : join(move.to, rest.joined(separator: "/"))
    }

    static func relocated(_ path: String, by moves: [PathMove]) -> String? {
        for m in moves { if let p = relocated(path, by: m) { return p } }
        return nil
    }

    private static func suffix(of path: String, under folder: String) -> [Substring]? {
        let p = path.split(separator: "/"), f = folder.split(separator: "/")
        guard p.count >= f.count else { return nil }
        for i in f.indices where p[i] != f[i] { return nil }
        return Array(p[f.count...])
    }

    private static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    private static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    private static func last(_ path: String) -> String { (path as NSString).lastPathComponent }

    // MARK: 이름 검사

    static func validatedName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw FolderOpError.emptyName }
        if name.contains("/") || name.contains(":") { throw FolderOpError.badName(L("이름에 / 와 : 는 사용할 수 없습니다.")) }
        if name.hasPrefix(".") { throw FolderOpError.badName(L("점(.)으로 시작하는 폴더는 숨김 폴더가 되어 라이브러리에 나타나지 않습니다.")) }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\u{200D}" && $0 != "\u{200C}" }) {
            throw FolderOpError.badName(L("이름에 줄바꿈 같은 제어 문자는 사용할 수 없습니다."))
        }
        // 파일 시스템은 자모를 푼 형태로 길이를 재는 경우가 있어 그 형태로 확인
        if name.decomposedStringWithCanonicalMapping.utf16.count > 255 { throw FolderOpError.nameTooLong }
        return name
    }

    // MARK: 디스크 작업

    /// 새 폴더를 만들고 디스크에 기록된 경로를 돌려줍니다.
    static func createFolder(named raw: String, in parentPath: String) throws -> String {
        let name = try validatedName(raw)
        try requireFolder(parentPath)
        let target = join(parentPath, name)
        guard !itemExists(target) else { throw FolderOpError.exists(name) }
        do { try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false) }
        catch { throw FolderOpError.system(error.localizedDescription) }
        return onDiskPath(target)
    }

    static func renameFolder(_ path: String, to raw: String) throws -> PathMove {
        let name = try validatedName(raw)
        try requireFolder(path)
        if Array(name.unicodeScalars) == Array(last(path).unicodeScalars) { throw FolderOpError.sameLocation }
        return try moveItem(path, to: join(parent(path), name))
    }

    static func moveFolder(_ path: String, into destination: String) throws -> PathMove {
        try requireFolder(path)
        try requireFolder(destination)
        if isInside(destination, path) { throw FolderOpError.intoItself }
        if parent(path) == destination { throw FolderOpError.sameLocation }
        return try moveItem(path, to: join(destination, last(path)))
    }

    /// 영상 하나와 딸린 자막 파일을 옮깁니다. 영상 이동이 실패하면 아무것도 옮기지 않습니다.
    /// 옮길 수 없는 자막(같은 이름이 이미 있음 등)은 제자리에 두며, 라이브러리의 자막 연결은 그대로 유지됩니다.
    static func moveVideo(_ path: String, into destination: String) throws -> [PathMove] {
        guard itemExists(path) else { throw FolderOpError.notFound(last(path)) }
        try requireFolder(destination)
        if parent(path) == destination { throw FolderOpError.sameLocation }
        let companions = companionSubtitles(of: path)
        var moves = [try moveItem(path, to: join(destination, last(path)))]
        for sub in companions {
            if let m = try? moveItem(sub, to: join(destination, last(sub))) { moves.append(m) }
        }
        return moves
    }

    /// 영상과 함께 옮길 자막 파일. "영상1"과 "영상10"처럼 이름 앞부분이 같으면 더 길게 일치하는 영상의 자막으로 보고,
    /// 이름이 같은 다른 영상(확장자만 다름)과 함께 쓰는 자막은 옮기지 않습니다.
    static func companionSubtitles(of videoPath: String) -> [String] {
        let dir = parent(videoPath)
        func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.lowercased() }
        func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }
        let own = stem(last(videoPath))
        let others = names.filter { videoExtensions.contains(ext($0)) && $0 != last(videoPath) }.map(stem)
        if others.contains(own) { return [] }
        return names.filter { name in
            guard subtitleExtensions.contains(ext(name)) else { return false }
            let s = stem(name)
            guard s.hasPrefix(own) else { return false }
            return !others.contains { $0.count > own.count && s.hasPrefix($0) }
        }.sorted().map { join(dir, $0) }
    }

    /// 덮어쓰지 않고, 같은 디스크 안에서만 옮깁니다. 그래서 복사 없이 한 번에 끝나고 중간에 끊긴 상태가 생기지 않습니다.
    private static func moveItem(_ from: String, to: String) throws -> PathMove {
        guard itemExists(from) else { throw FolderOpError.notFound(last(from)) }
        // 대소문자나 자모 표기만 바꾸는 경우에는 대상 이름이 자기 자신을 가리킴
        if itemExists(to), !isSameItem(from, to) { throw FolderOpError.exists(last(to)) }
        guard volumeID(from) == volumeID(parent(to)) else { throw FolderOpError.otherVolume }
        guard rename(from, to) == 0 else {
            let code = errno
            if code == EXDEV { throw FolderOpError.otherVolume }
            if code == EACCES || code == EPERM {
                throw FolderOpError.system(L("macOS가 ‘\(last(from))’의 변경을 허용하지 않았습니다. 폴더 권한을 확인하세요."))
            }
            throw FolderOpError.system(L("‘\(last(from))’을(를) 옮기지 못했습니다: \(String(cString: strerror(code)))"))
        }
        return PathMove(from: from, to: onDiskPath(to))
    }

    private static func requireFolder(_ path: String) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { throw FolderOpError.notFound(last(path)) }
        guard isDir.boolValue else { throw FolderOpError.notAFolder(last(path)) }
    }

    /// 깨진 심볼릭 링크도 '있음'으로 봅니다 (덮어쓰지 않기 위해).
    private static func itemExists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    private static func isSameItem(_ a: String, _ b: String) -> Bool {
        guard let x = try? FileManager.default.attributesOfItem(atPath: a),
              let y = try? FileManager.default.attributesOfItem(atPath: b),
              let i = x[.systemFileNumber] as? NSNumber, let j = y[.systemFileNumber] as? NSNumber else { return false }
        // 하드 링크는 서로 다른 항목이므로 이름까지 확인
        return i == j && volumeID(a) == volumeID(b) && parent(a) == parent(b)
            && last(a).lowercased() == last(b).lowercased()
    }

    static func volumeID(_ path: String) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemNumber] as? NSNumber)?.intValue
    }

    /// 디스크에 적힌 그대로의 경로. 입력한 이름과 저장된 이름은 한글 자모 표기(NFC·NFD)가 다를 수 있는데,
    /// SQLite는 바이트로 비교하므로 스캐너가 읽는 것과 같은 표기를 저장해야 같은 영상이 두 번 등록되지 않습니다.
    private static func onDiskPath(_ path: String) -> String {
        let name = last(path)
        let listed = (try? FileManager.default.contentsOfDirectory(atPath: parent(path))) ?? []
        return join(parent(path), listed.first { $0 == name } ?? name)
    }

    // MARK: 라이브러리 DB

    /// 디스크에서 옮긴 결과를 DB에 반영합니다. 영상 id가 유지되므로 태그·별점·이어보기·북마크·대사 검색이 그대로 남습니다.
    static func apply(_ moves: [PathMove], to db: Database) {
        guard !moves.isEmpty else { return }
        db.transaction {
            for r in db.query("SELECT id, path, name FROM roots") {
                guard let new = relocated(r.string("path"), by: moves) else { continue }
                db.run("UPDATE roots SET path=?, name=? WHERE id=?", [new, last(new), r.int("id")])
            }
            let roots = db.query("SELECT id, path FROM roots").map { (id: $0.int("id"), path: $0.string("path")) }

            let videos = db.query("SELECT id, root_id, path FROM videos")
            let moved = videos.compactMap { r in
                relocated(r.string("path"), by: moves).map { (id: r.int("id"), root: r.int("root_id"), path: $0) }
            }
            let movedIDs = Set(moved.map(\.id))
            let targets = Set(moved.map(\.path))
            // 새 위치를 이미 차지한 기록: 사라진 파일의 기록이면 태그를 잃지 않게 경로만 비켜 두고, 아니면 방금 옮긴 파일이 중복 등록된 것
            for r in videos where !movedIDs.contains(r.int("id")) && targets.contains(r.string("path")) {
                let id = r.int("id")
                if db.scalarInt("SELECT missing FROM videos WHERE id=?", [id]) != 0 {
                    db.run("UPDATE videos SET path=? WHERE id=?", [r.string("path") + ".missing-\(id)", id])
                } else {
                    db.run("DELETE FROM cues_fts WHERE video_id=?", [id])
                    db.run("DELETE FROM videos WHERE id=?", [id])
                }
            }
            for v in moved {
                let holders = roots.filter { isInside(v.path, $0.path) }
                let root = holders.contains { $0.id == v.root }
                    ? v.root : (holders.max { $0.path.count < $1.path.count }?.id ?? v.root)
                let title = ((v.path as NSString).lastPathComponent as NSString).deletingPathExtension
                db.run("UPDATE videos SET path=?, root_id=?, title=? WHERE id=?", [v.path, root, title, v.id])
            }

            for r in db.query("SELECT id, video_id, path FROM subtitles") {
                guard let new = relocated(r.string("path"), by: moves) else { continue }
                for stale in db.query("SELECT id FROM subtitles WHERE video_id=? AND path=? AND id<>?", [r.int("video_id"), new, r.int("id")]) {
                    db.run("DELETE FROM cues_fts WHERE sub_id=?", [stale.int("id")])
                    db.run("DELETE FROM subtitles WHERE id=?", [stale.int("id")])
                }
                db.run("UPDATE subtitles SET path=? WHERE id=?", [new, r.int("id")])
            }
        }
    }

    /// 휴지통으로 옮긴 폴더의 영상을 '사라진 파일'로 표시합니다. 기록을 지우지 않으므로,
    /// 폴더를 되돌려 놓고 다시 스캔하면 태그·별점·자막이 다시 연결됩니다.
    static func markMissing(inside folder: String, db: Database) {
        db.transaction {
            for r in db.query("SELECT id, path FROM videos WHERE missing=0") where isInside(r.string("path"), folder) {
                db.run("UPDATE videos SET missing=1 WHERE id=?", [r.int("id")])
            }
        }
    }

    /// 폴더 안의 (숨김 파일을 뺀) 파일 수. 휴지통으로 옮기기 전에 영상이 아닌 파일도 있는지 알려 주기 위한 것.
    static func fileCount(in folder: String) -> (videos: Int, others: Int) {
        guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.isRegularFileKey],
                                                      options: [.skipsHiddenFiles]) else { return (0, 0) }
        var videos = 0, others = 0
        for case let u as URL in en where (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            if videoExtensions.contains(u.pathExtension.lowercased()) { videos += 1 } else { others += 1 }
        }
        return (videos, others)
    }
}
