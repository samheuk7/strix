import Foundation
import AppKit

struct FolderNode: Identifiable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var count: Int
    var children: [FolderNode]?
}

@MainActor
final class LibraryStore: ObservableObject {
    let db: Database

    @Published private(set) var videos: [Video] = []
    @Published private(set) var tags: [Tag] = []
    @Published private(set) var roots: [Root] = []
    @Published private(set) var folderTrees: [Int64: [FolderNode]] = [:]
    @Published var sidebar: SidebarItem? = .all
    @Published var selection: Set<Int64> = []
    @Published var searchText = ""
    @Published var sortKey: SortKey = .added
    @Published var sortAscending = false
    @Published var viewMode: ViewMode = .grid
    @Published var scanStatus: String?
    @Published var scanProgress: Double = 0
    @Published private(set) var revision = 0   // bumps on any change, lets views refresh cached data

    private var index: [Int64: Int] = [:]
    private var scanTask: Task<Void, Never>?

    private struct SidebarCounts {
        var all = 0, recent = 0, continueWatching = 0, unwatched = 0, noSubtitles = 0, missing = 0
        var byRoot: [Int64: Int] = [:]
        var byTag: [Int64: Int] = [:]
    }
    private var cachedCounts = SidebarCounts()

    private struct VisibleCacheKey: Equatable {
        var revision: Int
        var sidebar: SidebarItem
        var query: String
        var sortKey: SortKey
        var sortAscending: Bool
    }
    private var visibleCacheKey: VisibleCacheKey?
    private var visibleCacheResult: [Video] = []

    init(db: Database) {
        self.db = db
        reload()
    }

    private func rebuildCounts() {
        let now = Date().timeIntervalSince1970
        var c = SidebarCounts()
        for v in videos {
            if v.missing {
                c.missing += 1
                continue
            }
            c.all += 1
            if now - v.added < 14 * 86400 { c.recent += 1 }
            if v.resumePos > 20 && v.progress < 0.95 { c.continueWatching += 1 }
            if v.playCount == 0 { c.unwatched += 1 }
            if !v.hasSubtitles { c.noSubtitles += 1 }
            c.byRoot[v.rootID, default: 0] += 1
            for tid in v.tagIDs { c.byTag[tid, default: 0] += 1 }
        }
        cachedCounts = c
    }

    // MARK: Loading

    func reload() {
        var vids = db.query("SELECT * FROM videos WHERE trashed_at IS NULL").map(Video.init(row:))
        var tagMap: [Int64: Set<Int64>] = [:]
        for r in db.query("SELECT video_id, tag_id FROM video_tags") {
            tagMap[r.int("video_id"), default: []].insert(r.int("tag_id"))
        }
        var subCounts: [Int64: Int] = [:]
        for r in db.query("SELECT video_id, COUNT(*) AS c FROM subtitles WHERE kind<>? GROUP BY video_id", [LibraryIndex.hiddenKind]) {
            subCounts[r.int("video_id")] = Int(r.int("c"))
        }
        for i in vids.indices {
            vids[i].tagIDs = tagMap[vids[i].id] ?? []
            vids[i].subtitleCount = subCounts[vids[i].id] ?? 0
        }
        videos = vids
        index = Dictionary(uniqueKeysWithValues: vids.enumerated().map { ($1.id, $0) })

        var tagCounts: [Int64: Int] = [:]
        for v in vids { for t in v.tagIDs { tagCounts[t, default: 0] += 1 } }
        tags = db.query("SELECT * FROM tags ORDER BY category, name COLLATE NOCASE").map {
            Tag(id: $0.int("id"), name: $0.string("name"), color: $0.string("color"), category: $0.string("category"),
                count: tagCounts[$0.int("id")] ?? 0)
        }
        roots = db.query("SELECT * FROM roots ORDER BY name COLLATE NOCASE").map {
            Root(id: $0.int("id"), path: $0.string("path"), name: $0.string("name"))
        }
        rebuildFolderTrees()
        rebuildCounts()
        selection = selection.filter { index[$0] != nil }
        revision += 1
    }

    private func refresh(_ id: Int64) {
        guard let i = index[id], let r = db.query("SELECT * FROM videos WHERE id=?", [id]).first else { return }
        var v = Video(row: r)
        v.tagIDs = Set(db.query("SELECT tag_id FROM video_tags WHERE video_id=?", [id]).map { $0.int("tag_id") })
        v.subtitleCount = Int(db.scalarInt("SELECT COUNT(*) FROM subtitles WHERE video_id=? AND kind<>?", [id, LibraryIndex.hiddenKind]))
        videos[i] = v
        rebuildCounts()
        revision += 1
    }

    func video(_ id: Int64) -> Video? { index[id].map { videos[$0] } }

    private func rebuildFolderTrees() {
        var trees: [Int64: [FolderNode]] = [:]
        for root in roots {
            var counts: [String: Int] = [:]
            for v in videos where v.rootID == root.id && !v.missing {
                var f = v.folder
                while f.count > root.path.count {
                    counts[f, default: 0] += 1
                    f = (f as NSString).deletingLastPathComponent
                }
            }
            for path in keptFolders where FolderOps.isInside(path, root.path) && FileManager.default.fileExists(atPath: path) {
                var f = path
                while f.count > root.path.count {
                    counts[f, default: 0] += 0
                    f = (f as NSString).deletingLastPathComponent
                }
            }
            func build(_ parent: String) -> [FolderNode]? {
                let kids = counts.keys.filter { ($0 as NSString).deletingLastPathComponent == parent }.sorted {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }
                if kids.isEmpty { return nil }
                return kids.map { FolderNode(path: $0, name: ($0 as NSString).lastPathComponent, count: counts[$0] ?? 0, children: build($0)) }
            }
            trees[root.id] = build(root.path) ?? []
        }
        folderTrees = trees
    }

    // MARK: 폴더 편집

    /// 앱에서 만들었거나 영상을 옮겨서 비게 된 폴더. 폴더 목록은 영상 경로로 만들기 때문에, 영상이 없는 폴더도 보이도록 따로 기억합니다.
    private var keptFolders: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "library.keptFolders") ?? []) {
        didSet { UserDefaults.standard.set(keptFolders.sorted(), forKey: "library.keptFolders") }
    }

    func keepFolder(_ path: String) {
        guard !roots.contains(where: { $0.path == path }) else { return }
        keptFolders.insert(path)
    }

    /// 휴지통으로 옮긴 폴더를 목록에서 빼고, 그 폴더를 보고 있었다면 상위 폴더로 이동합니다.
    func forgetFolder(_ path: String) {
        keptFolders = keptFolders.filter { !FolderOps.isInside($0, path) }
        if case .folder(let current) = sidebar, FolderOps.isInside(current, path) {
            let parent = (path as NSString).deletingLastPathComponent
            if let root = roots.first(where: { $0.path == parent }) { sidebar = .root(root.id) } else { sidebar = .folder(parent) }
        }
    }

    func relocateFolders(_ moves: [PathMove]) {
        keptFolders = Set(keptFolders.map { FolderOps.relocated($0, by: moves) ?? $0 })
        if case .folder(let current) = sidebar, let new = FolderOps.relocated(current, by: moves) { sidebar = .folder(new) }
    }

    /// 이동할 위치로 고를 수 있는 폴더 (주어진 경로들과 같은 디스크에 있는 것만).
    func folderChoices(sameVolumeAs paths: Set<String>) -> [FolderChoice] {
        let volumes = Set(paths.compactMap(FolderOps.volumeID))
        var list: [FolderChoice] = []
        func add(_ nodes: [FolderNode], depth: Int) {
            for n in nodes {
                list.append(FolderChoice(path: n.path, name: n.name, depth: depth))
                add(n.children ?? [], depth: depth + 1)
            }
        }
        for root in roots {
            guard let v = FolderOps.volumeID(root.path), volumes.contains(v) else { continue }
            list.append(FolderChoice(path: root.path, name: root.name, depth: 0))
            add(folderTrees[root.id] ?? [], depth: 1)
        }
        // 서로 포함된 폴더를 각각 추가해 두면 같은 경로가 두 번 나올 수 있음
        var seen: Set<String> = []
        return list.filter { seen.insert($0.path).inserted }
    }

    // MARK: Filtering

    func visibleVideos(for item: SidebarItem? = nil, search: String? = nil) -> [Video] {
        let sel = item ?? sidebar ?? .all
        let q = (search ?? searchText).trimmingCharacters(in: .whitespaces).lowercased()
        let key = VisibleCacheKey(revision: revision, sidebar: sel, query: q, sortKey: sortKey, sortAscending: sortAscending)
        if key == visibleCacheKey {
            return visibleCacheResult
        }

        var list: [Video]
        let now = Date().timeIntervalSince1970
        switch sel {
        case .missing: list = videos.filter { $0.missing }
        default:
            list = videos.filter { v in
                guard !v.missing else { return false }
                switch sel {
                case .all, .transcriptSearch, .jobs, .duplicates: return true
                case .recent: return now - v.added < 14 * 86400
                case .continueWatching: return v.resumePos > 20 && v.progress < 0.95
                case .unwatched: return v.playCount == 0
                case .noSubtitles: return !v.hasSubtitles
                case .root(let id): return v.rootID == id
                case .folder(let p): return v.path.hasPrefix(p + "/")
                case .tag(let id): return v.tagIDs.contains(id)
                case .missing: return true
                }
            }
        }
        if !q.isEmpty {
            let tokens = q.split(separator: " ").map { String($0.hasPrefix("#") ? $0.dropFirst() : $0) }.filter { !$0.isEmpty }
            let tagNames = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.name.lowercased()) })
            list = list.filter { v in
                let hay = (v.title + " " + v.folder).lowercased() + " " + v.tagIDs.compactMap { tagNames[$0] }.joined(separator: " ") + " " + v.note.lowercased()
                return tokens.allSatisfy { hay.contains($0) }
            }
        }
        let asc = sortAscending
        func cmp<T: Comparable>(_ a: T, _ b: T) -> Bool { asc ? a < b : a > b }
        switch sel {
        case .continueWatching: list.sort { ($0.lastPlayed ?? 0) > ($1.lastPlayed ?? 0) }
        default:
            switch sortKey {
            case .added: list.sort { cmp($0.added, $1.added) }
            case .title: list.sort { asc ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.title.localizedStandardCompare($1.title) == .orderedDescending }
            case .duration: list.sort { cmp($0.duration, $1.duration) }
            case .size: list.sort { cmp($0.size, $1.size) }
            case .lastPlayed: list.sort { cmp($0.lastPlayed ?? 0, $1.lastPlayed ?? 0) }
            case .resolution: list.sort { cmp($0.width * $0.height, $1.width * $1.height) }
            }
        }
        visibleCacheKey = key
        visibleCacheResult = list
        return list
    }

    func count(for item: SidebarItem) -> Int {
        switch item {
        case .missing: return cachedCounts.missing
        case .all, .transcriptSearch, .jobs, .duplicates: return cachedCounts.all
        case .recent: return cachedCounts.recent
        case .continueWatching: return cachedCounts.continueWatching
        case .unwatched: return cachedCounts.unwatched
        case .noSubtitles: return cachedCounts.noSubtitles
        case .root(let id): return cachedCounts.byRoot[id] ?? 0
        case .folder(let p):
            let prefix = p + "/"
            return videos.reduce(0) { $0 + ((!$1.missing && $1.path.hasPrefix(prefix)) ? 1 : 0) }
        case .tag(let id): return cachedCounts.byTag[id] ?? 0
        }
    }

    func duplicateGroups() -> [[Video]] {
        Dictionary(grouping: videos.filter { !$0.missing && !$0.qhash.isEmpty }, by: \.qhash)
            .values.filter { $0.count > 1 }
            .map { $0.sorted { $0.qualityScore > $1.qualityScore } }
            .sorted { $0[0].title.localizedStandardCompare($1[0].title) == .orderedAscending }
    }

    // MARK: Roots & scanning

    /// Called after folders added via 「폴더 추가」/drag-and-drop finish scanning, with the IDs of their videos
    /// that still have no subtitles (AppModel queues automatic subtitle generation).
    var onNewFoldersScanned: (([Int64]) -> Void)?
    private var pendingNewRootPaths: Set<String> = []
    private var rescanAfterCurrent = false

    func addRoot(_ url: URL) {
        // Resolve symlinks (/tmp → /private/tmp etc.) so root paths match what the file enumerator reports.
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let isNew = !roots.contains { $0.path == path }
        db.run("INSERT OR IGNORE INTO roots(path, name, added) VALUES(?,?,?)", [path, url.lastPathComponent, Date().timeIntervalSince1970])
        if isNew { pendingNewRootPaths.insert(path) }
        reload()
        if isScanning { rescanAfterCurrent = true } else { scan() }
    }

    private func finishNewFolderScan() {
        guard !pendingNewRootPaths.isEmpty else { return }
        let rootIDs = Set(roots.filter { pendingNewRootPaths.contains($0.path) }.map(\.id))
        pendingNewRootPaths.removeAll()
        let ids = videos.filter { rootIDs.contains($0.rootID) && !$0.missing && !$0.hasSubtitles }.map(\.id)
        if !ids.isEmpty { onNewFoldersScanned?(ids) }
    }

    /// 기록은 `LibraryIndex.keepRemovedDays`일 동안 남겨 두므로, 그 안에 폴더를 다시 추가하면 태그·별점이 돌아옵니다.
    func removeRoot(_ id: Int64) {
        LibraryIndex.remove(db.query("SELECT id FROM videos WHERE root_id=? AND trashed_at IS NULL", [id]).map { $0.int("id") }, from: db)
        db.run("DELETE FROM roots WHERE id=?", [id])
        if case .root(id) = sidebar { sidebar = .all }
        reload()
    }

    func promptAddRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("라이브러리에 추가")
        panel.message = L("동영상이 들어 있는 폴더를 선택하세요. 하위 폴더까지 모두 검색합니다.")
        if panel.runModal() == .OK { panel.urls.forEach(addRoot) }
    }

    var isScanning: Bool { scanTask != nil }

    func scan(concurrency: Int = HardwareProfile.recommended.scanConcurrency) {
        guard scanTask == nil else { return }
        let roots = self.roots
        let db = self.db
        scanStatus = L("파일 검색 중…")
        scanProgress = 0
        final class ReloadThrottle: @unchecked Sendable {
            let lock = NSLock()
            var lastReload: CFAbsoluteTime = 0
            var interval = 1.2
        }
        let throttle = ReloadThrottle()
        scanTask = Task { [weak self] in
            await Scanner(db: db, concurrency: concurrency).run(roots: roots) { status, progress in
                let now = CFAbsoluteTimeGetCurrent()
                throttle.lock.lock()
                let shouldReload = (progress >= 1.0) || (now - throttle.lastReload >= throttle.interval)
                if shouldReload { throttle.lastReload = now }
                throttle.lock.unlock()
                Task { @MainActor in
                    self?.scanStatus = status
                    self?.scanProgress = progress
                    guard shouldReload, let self else { return }
                    let begin = CFAbsoluteTimeGetCurrent()
                    self.reload()
                    // 라이브러리가 크면 다시 읽는 데 오래 걸리므로, 걸린 시간에 맞춰 덜 자주 읽음
                    let cost = CFAbsoluteTimeGetCurrent() - begin
                    throttle.lock.withLock { throttle.interval = min(15, max(1.2, cost * 10)) }
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.scanTask = nil
                self.scanStatus = nil
                self.reload()
                if self.rescanAfterCurrent {
                    // A folder was added while this scan was running: scan again so it is included.
                    self.rescanAfterCurrent = false
                    self.scan(concurrency: concurrency)
                } else {
                    self.finishNewFolderScan()
                }
            }
        }
    }

    /// Registers and probes a single video file immediately without rescanning the entire library.
    /// Returns `(videoID, isNewlyAdded)` when successful.
    @discardableResult
    func registerSingleFile(_ url: URL, rootID: Int64? = nil, selectAfter: Bool = true) async -> (id: Int64, isNew: Bool)? {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        guard FileManager.default.fileExists(atPath: path),
              videoExtensions.contains(resolved.pathExtension.lowercased()) else { return nil }
        let matchedRootID = rootID ?? roots.first(where: { path.hasPrefix($0.path + "/") })?.id ?? 0
        let rv = try? resolved.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(rv?.fileSize ?? 0)
        let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let db = self.db

        let result: (Int64, Bool)? = await Task.detached(priority: .userInitiated) {
            let entry = LibraryIndex.register(path, file: .init(size: size, mtime: mtime), hash: QuickHash.compute(path, size: size) ?? "",
                                              root: matchedRootID, in: db)
            let id = entry.id
            guard id > 0 else { return nil }
            if entry.isNew { VideoFiles.remove(id) } else if entry.changed { VideoFiles.removeThumbnails(id) }
            let info = await MediaProbe.probe(path) ?? MediaInfo()
            db.run("""
                UPDATE videos SET duration=?, width=?, height=?, vcodec=?, acodec=?, bitrate=?, audio_tracks=?, sub_tracks=?, probed=1
                WHERE id=?
                """, [info.duration, info.width, info.height, info.vcodec, info.acodec, info.bitrate, info.audioTracks, info.subTracks, id])
            if !FileManager.default.fileExists(atPath: AppPaths.thumb(id).path) {
                _ = await Thumbnailer.makeCover(for: path, duration: info.duration, to: AppPaths.thumb(id))
            }
            if entry.restored { LibraryIndex.reindexSubtitles(of: id, in: db) }
            for sub in SubtitleIO.sidecars(for: path) {
                LibraryIndex.registerSubtitle(db, videoID: id, url: sub,
                                              lang: SubtitleIO.guessLanguage(fromFileName: sub.lastPathComponent),
                                              kind: "sidecar", model: "", cues: nil)
            }
            return (id, entry.isNew)
        }.value

        reload()
        if selectAfter, let result { selection = [result.0] }
        return result
    }

    /// Exports subtitles for multiple selected videos into a user-chosen destination folder in one click.
    func exportSubtitlesBatch(_ ids: Set<Int64>) -> Int {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("여기에 자막 내보내기")
        panel.message = L("선택한 영상들의 자막 파일을 복사할 폴더를 선택하세요.")
        guard panel.runModal() == .OK, let destDir = panel.url else { return 0 }
        var exported = 0
        for id in ids {
            for sub in subtitles(for: id) {
                let src = URL(fileURLWithPath: sub.path)
                guard let data = try? Data(contentsOf: src) else { continue }
                // 폴더가 다른 두 영상의 자막 이름이 같을 수 있으므로, 내용이 다른 파일은 덮어쓰지 않고 번호를 붙임
                let name = src.deletingPathExtension().lastPathComponent
                var dst = destDir.appendingPathComponent(src.lastPathComponent)
                var number = 2
                while FileManager.default.fileExists(atPath: dst.path), (try? Data(contentsOf: dst)) != data {
                    dst = destDir.appendingPathComponent("\(name) (\(number)).\(src.pathExtension)")
                    number += 1
                }
                if (try? data.write(to: dst, options: .atomic)) != nil { exported += 1 }
            }
        }
        if exported > 0 { NSWorkspace.shared.open(destDir) }
        return exported
    }

    /// Saves one subtitle to a place the user picks, converted to `format`.
    func exportSubtitle(_ sub: SubtitleFile, format: SubtitleFormat) {
        let src = URL(fileURLWithPath: sub.path)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = src.deletingPathExtension().lastPathComponent + ".\(format.rawValue)"
        panel.directoryURL = src.deletingLastPathComponent()
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        do {
            try SubtitleIO.converted(src, to: format, title: video(sub.videoID)?.title ?? "").write(to: dst, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([dst])
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("자막 저장 실패: \(error.shownDescription)")
            alert.runModal()
        }
    }

    /// The subtitle a finished job made: the translation (main language first), otherwise the original.
    func finishedSubtitle(of job: Job, mainLanguage: String) -> SubtitleFile? {
        let all = subtitles(for: job.videoID).filter { $0.kind == "translated" || $0.kind == "generated" }
        let made = all.filter { $0.created >= (job.startedAt ?? 0) }
        let list = made.isEmpty ? all : made
        let translated = list.filter { $0.kind == "translated" }
        return translated.last { $0.lang == mainLanguage } ?? translated.last ?? list.last
    }

    /// Returns the next chronological/naturally-sorted video in the same folder for Auto-Next episode playback.
    func nextVideoInFolder(after video: Video) -> Video? {
        let siblings = videos
            .filter { !$0.missing && $0.folder == video.folder }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        guard let idx = siblings.firstIndex(where: { $0.id == video.id }), idx + 1 < siblings.count else { return nil }
        return siblings[idx + 1]
    }

    /// Handles files/folders dropped onto the Strix main window.
    func handleDroppedURLs(_ urls: [URL]) async {
        let fm = FileManager.default
        var folders: [URL] = []
        var videoFiles: [URL] = []
        var subFiles: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                folders.append(u)
            } else {
                let ext = u.pathExtension.lowercased()
                if videoExtensions.contains(ext) { videoFiles.append(u) }
                else if subtitleExtensions.contains(ext) { subFiles.append(u) }
            }
        }
        for folder in folders { addRoot(folder) }
        // 끌어다 놓은 영상만 추가합니다. 라이브러리 폴더 밖의 파일이면 그 폴더 전체를 추가하지 않고 영상 하나만 등록합니다.
        for vURL in videoFiles { await registerSingleFile(vURL) }
        if !subFiles.isEmpty, selection.count == 1, let vid = selection.first {
            for sURL in subFiles {
                registerSubtitle(videoID: vid, url: sURL, lang: SubtitleIO.guessLanguage(fromFileName: sURL.lastPathComponent), kind: "sidecar", pickedByUser: true)
            }
            NotificationCenter.default.post(name: .strixSubtitleReady, object: vid)
        }
    }

    func cancelScan() { scanTask?.cancel() }

    // MARK: Edits

    func setRating(_ ids: Set<Int64>, _ rating: Int) {
        guard !ids.isEmpty else { return }
        db.transaction {
            for id in ids { db.run("UPDATE videos SET rating=? WHERE id=?", [rating, id]) }
        }
        if ids.count == 1, let id = ids.first { refresh(id) } else { reload() }
    }

    func setNote(_ id: Int64, _ note: String) {
        db.run("UPDATE videos SET note=? WHERE id=?", [note, id]); refresh(id)
    }

    @discardableResult
    func createTag(_ name: String, category: String = "") -> Int64? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return nil }
        let palette = ["#E5484D", "#F76B15", "#FFC53D", "#46A758", "#12A594", "#0090FF", "#6E56CF", "#D6409F", "#8D8D8D"]
        db.run("INSERT OR IGNORE INTO tags(name, color, category) VALUES(?,?,?)", [n, palette[abs(n.hashValue) % palette.count], category])
        return db.query("SELECT id FROM tags WHERE name=?", [n]).first?.int("id")
    }

    func addTag(named name: String, to ids: Set<Int64>) {
        guard let tid = createTag(name), !ids.isEmpty else { return }
        db.transaction {
            for id in ids { db.run("INSERT OR IGNORE INTO video_tags(video_id, tag_id) VALUES(?,?)", [id, tid]) }
        }
        reload()
    }

    func removeTag(_ tagID: Int64, from ids: Set<Int64>) {
        guard !ids.isEmpty else { return }
        db.transaction {
            for id in ids { db.run("DELETE FROM video_tags WHERE video_id=? AND tag_id=?", [id, tagID]) }
        }
        reload()
    }

    func deleteTag(_ tagID: Int64) {
        db.run("DELETE FROM tags WHERE id=?", [tagID])
        if case .tag(tagID) = sidebar { sidebar = .all }
        reload()
    }

    func renameTag(_ tagID: Int64, to name: String) {
        db.run("UPDATE tags SET name=? WHERE id=?", [name, tagID]); reload()
    }

    func setTagCategory(_ tagID: Int64, _ category: String) {
        db.run("UPDATE tags SET category=? WHERE id=?", [category, tagID]); reload()
    }

    func recordPlayback(_ id: Int64, position: Double, duration: Double, started: Bool) {
        guard !PerfTest.active else { return }   // 성능 측정 재생은 기록하지 않음
        let finished = duration > 0 && position / duration > 0.95
        let pos = finished ? 0 : position
        if started {
            db.run("UPDATE videos SET play_count=play_count+1, last_played=? WHERE id=?", [Date().timeIntervalSince1970, id])
        }
        db.run("UPDATE videos SET resume_pos=?, last_played=? WHERE id=?", [pos, Date().timeIntervalSince1970, id])
        if duration > 0 { db.run("UPDATE videos SET duration=? WHERE id=? AND duration<=0", [duration, id]) }
        refresh(id)
    }

    func resetResume(_ ids: Set<Int64>) {
        guard !ids.isEmpty else { return }
        db.transaction {
            for id in ids { db.run("UPDATE videos SET resume_pos=0 WHERE id=?", [id]) }
        }
        if ids.count == 1, let id = ids.first { refresh(id) } else { reload() }
    }

    /// 영상 파일을 휴지통으로 옮기고, 옮기지 못한 영상의 설명을 돌려줍니다 (모두 옮겼으면 빈 배열).
    /// 태그·별점·북마크는 `LibraryIndex.keepRemovedDays`일 동안 남겨 두어, 파일을 되돌리고 스캔하면 다시 연결됩니다.
    /// - mergingInto: 중복 정리에서 남기는 영상. 지우는 영상에 남긴 기록을 이 영상으로 합칩니다.
    @discardableResult
    func moveToTrash(_ ids: Set<Int64>, mergingInto keep: Int64? = nil) -> [String] {
        var trashed: [Int64] = []
        var failures: [String] = []
        for id in ids where id != keep {
            guard let v = video(id) else { continue }
            if FileManager.default.fileExists(atPath: v.path) {
                do { try FileManager.default.trashItem(at: v.url, resultingItemURL: nil) } catch {
                    failures.append("\(v.title): \(error.shownDescription)")
                    continue
                }
            }
            trashed.append(id)
        }
        if let keep {
            db.transaction { for id in trashed { LibraryIndex.mergeUserData(from: id, to: keep, in: db) } }
        }
        LibraryIndex.remove(trashed, from: db)
        selection.subtract(trashed)
        reload()
        return failures
    }

    /// '사라진 파일'을 목록에서 뺍니다. 연결하지 않은 디스크의 영상은 그대로 둡니다.
    func forgetMissing() {
        LibraryIndex.remove(LibraryIndex.forgettable(db), from: db)
        reload()
    }

    /// 보관 기간이 지난 기록과 딸린 썸네일을 지웁니다 (앱을 시작할 때 한 번).
    func purgeRemoved() {
        let gone = LibraryIndex.purgeRemoved(db)
        gone.videos.forEach(VideoFiles.remove)
        for id in gone.bookmarks { try? FileManager.default.removeItem(at: AppPaths.bookmarkThumb(id)) }
    }

    func revealInFinder(_ ids: Set<Int64>) {
        NSWorkspace.shared.activateFileViewerSelecting(ids.compactMap { video($0)?.url })
    }

    // MARK: Thumbnails

    func setCover(_ id: Int64, at time: Double) async {
        guard let v = video(id) else { return }
        if await Thumbnailer.frame(of: v.path, at: time, to: AppPaths.thumb(id)) {
            db.run("UPDATE videos SET thumb_ver=thumb_ver+1 WHERE id=?", [id])
            ImageCache.shared.invalidate(AppPaths.thumb(id))
            refresh(id)
        }
    }

    private var previewInFlight: Set<Int64> = []
    /// Lazily builds the hover-scrub strip the first time a card is hovered.
    func ensurePreview(_ v: Video) async -> URL? {
        let url = AppPaths.preview(v.id)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard !previewInFlight.contains(v.id), v.duration > 2 else { return nil }
        previewInFlight.insert(v.id)
        defer { previewInFlight.remove(v.id) }
        return await Thumbnailer.makePreviewStrip(for: v.path, duration: v.duration, to: url) ? url : nil
    }

    // MARK: Bookmarks

    func bookmarks(for id: Int64) -> [Bookmark] {
        db.query("SELECT * FROM bookmarks WHERE video_id=? ORDER BY time", [id]).map {
            Bookmark(id: $0.int("id"), videoID: $0.int("video_id"), time: $0.double("time"), title: $0.string("title"), created: $0.double("created"))
        }
    }

    @discardableResult
    func addBookmark(_ videoID: Int64, time: Double, title: String = "") async -> Bookmark? {
        guard let v = video(videoID) else { return nil }
        let id = db.run("INSERT INTO bookmarks(video_id, time, title, created) VALUES(?,?,?,?)", [videoID, time, title, Date().timeIntervalSince1970])
        _ = await Thumbnailer.frame(of: v.path, at: time, width: 320, to: AppPaths.bookmarkThumb(id))
        revision += 1
        return Bookmark(id: id, videoID: videoID, time: time, title: title, created: Date().timeIntervalSince1970)
    }

    func renameBookmark(_ id: Int64, _ title: String) {
        db.run("UPDATE bookmarks SET title=? WHERE id=?", [title, id]); revision += 1
    }

    func deleteBookmark(_ id: Int64) {
        db.run("DELETE FROM bookmarks WHERE id=?", [id])
        try? FileManager.default.removeItem(at: AppPaths.bookmarkThumb(id))
        revision += 1
    }

    // MARK: Subtitles

    func subtitles(for id: Int64) -> [SubtitleFile] {
        db.query("SELECT * FROM subtitles WHERE video_id=? AND kind<>? ORDER BY created", [id, LibraryIndex.hiddenKind]).compactMap {
            let s = SubtitleFile(id: $0.int("id"), videoID: $0.int("video_id"), lang: $0.string("lang"), kind: $0.string("kind"),
                                 path: $0.string("path"), created: $0.double("created"), model: $0.string("model"))
            return FileManager.default.fileExists(atPath: s.path) ? s : nil
        }
    }

    @discardableResult
    func registerSubtitle(videoID: Int64, url: URL, lang: String, kind: String, model: String = "", cues: [Cue]? = nil,
                          pickedByUser: Bool = false) -> SubtitleFile? {
        LibraryIndex.registerSubtitle(db, videoID: videoID, url: url, lang: lang, kind: kind, model: model, cues: cues, replacing: pickedByUser)
        refresh(videoID)
        return subtitles(for: videoID).first { $0.path == url.path }
    }

    func reindex(_ sub: SubtitleFile, cues: [Cue]) {
        LibraryIndex.indexCues(db, subID: sub.id, videoID: sub.videoID, cues: cues)
    }

    func removeSubtitle(_ sub: SubtitleFile, deleteFile: Bool) {
        db.run("DELETE FROM cues_fts WHERE sub_id=?", [sub.id])
        if deleteFile {
            db.run("DELETE FROM subtitles WHERE id=?", [sub.id])
            try? FileManager.default.removeItem(at: originalBackup(sub))
            try? FileManager.default.trashItem(at: URL(fileURLWithPath: sub.path), resultingItemURL: nil)
        } else {
            // 파일이 영상 옆에 남아 있으므로, 다음 스캔이나 재생 때 다시 등록되지 않게 표시만 바꿈
            db.run("UPDATE subtitles SET kind=? WHERE id=?", [LibraryIndex.hiddenKind, sub.id])
        }
        refresh(sub.videoID)
    }

    // MARK: 직접 고친 자막

    private func originalBackup(_ sub: SubtitleFile) -> URL {
        AppPaths.sub("subtitle-originals").appendingPathComponent("\(sub.id).\((sub.path as NSString).pathExtension)")
    }

    private func isEdited(_ sub: SubtitleFile) -> Bool { db.scalarInt("SELECT edited FROM subtitles WHERE id=?", [sub.id]) != 0 }

    /// 처음 고칠 때 원본을 따로 보관하고 표시해 둡니다. 표시된 파일은 자막을 다시 만들어도 덮어쓰지 않습니다.
    func beginEditing(_ sub: SubtitleFile) {
        guard !isEdited(sub) else { return }
        let backup = originalBackup(sub)
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.copyItem(at: URL(fileURLWithPath: sub.path), to: backup)
        db.run("UPDATE subtitles SET edited=1 WHERE id=?", [sub.id])
    }

    func hasOriginal(_ sub: SubtitleFile) -> Bool {
        isEdited(sub) && FileManager.default.fileExists(atPath: originalBackup(sub).path)
    }

    /// 고치기 전 내용으로 되돌립니다.
    func restoreOriginal(_ sub: SubtitleFile) throws {
        let backup = originalBackup(sub)
        try Data(contentsOf: backup).write(to: URL(fileURLWithPath: sub.path), options: .atomic)
        db.run("UPDATE subtitles SET edited=0 WHERE id=?", [sub.id])
        try? FileManager.default.removeItem(at: backup)
        reindex(sub, cues: (try? SubtitleIO.load(URL(fileURLWithPath: sub.path))) ?? [])
    }

    /// Strix가 만들었고 사용자가 고치지 않아, 다시 만들 때 덮어써도 되는 자막 파일.
    func replaceableSubtitles(of videoID: Int64) -> Set<String> {
        Set(db.query("SELECT path FROM subtitles WHERE video_id=? AND edited=0 AND kind NOT IN ('sidecar', ?)", [videoID, LibraryIndex.hiddenKind])
            .map { $0.string("path") })
    }

    /// Snapshot of every video's subtitles for duplicate analysis (file reading happens off the main thread).
    func subtitleSnapshot() -> [SubtitleDedup.VideoSubs] {
        var byVideo: [Int64: [SubtitleFile]] = [:]
        for r in db.query("SELECT * FROM subtitles WHERE kind<>? ORDER BY created", [LibraryIndex.hiddenKind]) {
            let s = SubtitleFile(id: r.int("id"), videoID: r.int("video_id"), lang: r.string("lang"), kind: r.string("kind"),
                                 path: r.string("path"), created: r.double("created"), model: r.string("model"))
            byVideo[s.videoID, default: []].append(s)
        }
        return byVideo.compactMap { vid, subs in
            guard subs.count > 1, let v = video(vid) else { return nil }
            return SubtitleDedup.VideoSubs(videoID: vid, title: v.title, duration: v.duration, subs: subs)
        }
    }

    /// Which existing subtitles to delete.
    enum SubtitleDeleteScope: Sendable {
        case problematic // nearly empty / unreadable / mostly repeated lines (failed runs)
        case strixMade   // speech recognition / translation / bilingual files Strix created
        case all         // also external subtitle files next to the video
        var title: String {
            switch self {
            case .problematic: return L("문제 있는 자막")
            case .strixMade: return L("Strix가 만든 자막")
            case .all: return L("모든 자막 (외부 자막 파일 포함)")
            }
        }
    }

    func subtitlesToDelete(_ ids: Set<Int64>, scope: SubtitleDeleteScope) -> [SubtitleFile] {
        ids.flatMap { id -> [SubtitleFile] in
            let subs = subtitles(for: id)
            switch scope {
            case .all: return subs
            case .strixMade: return subs.filter { $0.kind != "sidecar" }
            case .problematic:
                let p = SubtitleDedup.problems(subs, duration: video(id)?.duration ?? 0)
                return subs.filter { p[$0.id] != nil }
            }
        }
    }

    /// Deletes existing subtitles of the given videos (files go to the Trash, so they can be restored).
    @discardableResult
    func deleteSubtitles(of ids: Set<Int64>, scope: SubtitleDeleteScope) -> Int {
        let list = subtitlesToDelete(ids, scope: scope)
        trashSubtitles(list)
        for id in Set(list.map(\.videoID)) {
            NotificationCenter.default.post(name: .strixSubtitleReady, object: id)
        }
        return list.count
    }

    /// Moves duplicate subtitle files to the Trash (recoverable) and forgets them.
    func trashSubtitles(_ subs: [SubtitleFile]) {
        for s in subs {
            removeSubtitle(s, deleteFile: true)
            for key in ["subPick", "subPick2"] where UserDefaults.standard.string(forKey: "\(key).\(s.videoID)") == s.path {
                UserDefaults.standard.removeObject(forKey: "\(key).\(s.videoID)")
            }
        }
    }

    func importSubtitle(for videoID: Int64) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.message = L("SRT / SMI / VTT / ASS 자막 파일을 선택하세요")
        guard panel.runModal() == .OK, let url = panel.url, subtitleExtensions.contains(url.pathExtension.lowercased()) else { return }
        registerSubtitle(videoID: videoID, url: url, lang: SubtitleIO.guessLanguage(fromFileName: url.lastPathComponent), kind: "sidecar", pickedByUser: true)
    }

    func searchTranscripts(_ query: String, limit: Int = 400) -> [TranscriptHit] {
        TranscriptSearch.search(db, query, limit: limit)
    }

    func touch() { revision += 1 }
}

// MARK: - Scanner (runs off the main actor)

struct Scanner {
    let db: Database
    var concurrency: Int = 4

    /// 폴더 아래의 영상 파일과, 폴더별 영상·자막 파일 이름. 동기 함수로 둠 — 파일 목록 반복(makeIterator)은
    /// 비동기 함수 안에서 쓸 수 없게 바뀌는 중이라(Swift 6), 반복은 여기서 한 번에 끝냄.
    private static func contents(of path: String, fm: FileManager) -> (videos: [String: LibraryIndex.FoundFile], names: [String: [String]]) {
        var found: [String: LibraryIndex.FoundFile] = [:]
        var names: [String: [String]] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let en = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys,
                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return (found, names) }
        for case let url as URL in en {
            if Task.isCancelled { break }
            let ext = url.pathExtension.lowercased(), isVideo = videoExtensions.contains(ext)
            guard isVideo || subtitleExtensions.contains(ext),
                  let rv = try? url.resourceValues(forKeys: Set(keys)), rv.isRegularFile == true else { continue }
            let file = url.path
            names[(file as NSString).deletingLastPathComponent, default: []].append((file as NSString).lastPathComponent)
            if isVideo {
                found[file] = .init(size: Int64(rv.fileSize ?? 0), mtime: rv.contentModificationDate?.timeIntervalSince1970 ?? 0)
            }
        }
        return (found, names)
    }

    func run(roots: [Root], report: @escaping @Sendable (String, Double) -> Void) async {
        let fm = FileManager.default
        // 1) 모든 폴더의 목록을 먼저 읽음. 폴더 사이에서 옮긴 파일을 알아보려면 전체를 알아야 함
        var files: [Int64: [String: LibraryIndex.FoundFile]] = [:]
        var names: [String: [String]] = [:]
        var skipped: Set<Int64> = []
        for root in roots {
            if Task.isCancelled { return }
            report(L("\(root.name) 검색 중…"), 0)
            if LibraryIndex.isUnavailable(root.path) { skipped.insert(root.id); continue }
            let list = Self.contents(of: root.path, fm: fm)
            files[root.id] = list.videos
            names.merge(list.names) { a, _ in a }
        }
        if Task.isCancelled { return }

        // 2) 새 파일과 바뀐 파일의 지문을 계산한 뒤 DB에 한 번에 반영
        var sizes: [String: LibraryIndex.FoundFile] = [:]
        for list in files.values { sizes.merge(list) { a, _ in a } }
        var hashes: [String: String] = [:]
        for path in LibraryIndex.needsHash(sizes, in: db) {
            if Task.isCancelled { return }
            hashes[path] = QuickHash.compute(path, size: sizes[path]?.size ?? 0) ?? ""
        }
        let outcome = LibraryIndex.apply(files, hashes: hashes, skippedRoots: skipped, to: db)
        // 지운 영상의 번호를 새 영상이 다시 쓰면 예전 썸네일이 보이므로 남은 파일을 정리
        (outcome.deleted + outcome.added).forEach(VideoFiles.remove)
        outcome.changed.forEach(VideoFiles.removeThumbnails)
        for id in outcome.restored { LibraryIndex.reindexSubtitles(of: id, in: db) }

        // 코덱 묶음이 새로 생겼으면, 그 전에 읽지 못했던 영상을 다시 분석
        let hasCodecs = Tools.ffmpeg != nil, codecKey = "scan.hadCodecs"
        if hasCodecs, !UserDefaults.standard.bool(forKey: codecKey) {
            db.run("UPDATE videos SET probed=0 WHERE missing=0 AND (duration<=0 OR vcodec='')")
        }
        UserDefaults.standard.set(hasCodecs, forKey: codecKey)

        // 영상 옆의 자막 파일을 다시 맞춤 (잘못 연결된 것은 빼고, 새로 생긴 것은 등록)
        LibraryIndex.syncSidecars(names, in: db)
        report(L("파일 검색 중…"), 0.1)

        // 3) Probe metadata + covers scaled to hardware profile concurrency
        let pending = db.query("SELECT id, path FROM videos WHERE probed=0 AND missing=0")
        let total = max(1, pending.count)
        let workers = max(2, min(8, concurrency))
        var done = 0
        await withTaskGroup(of: Void.self) { group in
            var it = pending.makeIterator()
            func addNext() -> Bool {
                guard let r = it.next() else { return false }
                let id = r.int("id"), path = r.string("path")
                group.addTask {
                    guard !Task.isCancelled else { return }
                    let info = await MediaProbe.probe(path) ?? MediaInfo()
                    db.run("""
                        UPDATE videos SET duration=?, width=?, height=?, vcodec=?, acodec=?, bitrate=?, audio_tracks=?, sub_tracks=?, probed=1
                        WHERE id=?
                        """, [info.duration, info.width, info.height, info.vcodec, info.acodec, info.bitrate, info.audioTracks, info.subTracks, id])
                    if !FileManager.default.fileExists(atPath: AppPaths.thumb(id).path) {
                        _ = await Thumbnailer.makeCover(for: path, duration: info.duration, to: AppPaths.thumb(id))
                    }
                    // Existing subtitle files next to the video become searchable immediately.
                    for sub in SubtitleIO.sidecars(for: path) {
                        LibraryIndex.registerSubtitle(db, videoID: id, url: sub,
                                                      lang: SubtitleIO.guessLanguage(fromFileName: sub.lastPathComponent),
                                                      kind: "sidecar", model: "", cues: nil)
                    }
                }
                return true
            }
            for _ in 0..<workers { _ = addNext() }
            while await group.next() != nil {
                done += 1
                report(L("메타데이터·썸네일 \(done)/\(total)"), 0.1 + 0.9 * Double(done) / Double(total))
                _ = addNext()
            }
        }
        report(L("완료"), 1)
    }
}
