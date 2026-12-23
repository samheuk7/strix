import SwiftUI
import AppKit

/// 폴더 편집 창에 띄울 작업. RootView의 시트 하나가 모두 처리합니다.
enum FolderEditRequest: Identifiable, Hashable {
    case create(parent: String)
    case rename(path: String)
    case move(path: String)
    case moveVideos(Set<Int64>)
    case trash(path: String)

    var id: Self { self }
}

/// 이동할 위치 목록의 한 줄.
struct FolderChoice: Identifiable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var depth: Int
}

// MARK: - 편집 실행

extension AppModel {
    /// 최상위 폴더 중 디스크 자체나 홈 폴더는 이름을 바꾸지 않습니다.
    static func canRenameRoot(_ path: String) -> Bool {
        path != "/" && path != NSHomeDirectory() && (path as NSString).deletingLastPathComponent != "/Volumes"
    }

    /// 스캔이나 자막 작업이 이전 경로로 파일을 읽고 쓰는 중이면 편집하지 않습니다.
    private func checkCanEdit(videoIDs: Set<Int64>) throws {
        if library.isScanning { throw FolderOpError.system(L("라이브러리를 스캔하는 중입니다. 스캔이 끝난 뒤 다시 시도하세요.")) }
        let busy = jobs.jobs.filter { $0.state.isActive && videoIDs.contains($0.videoID) }.count
        if busy > 0 {
            throw FolderOpError.system(L("이 영상들에 진행 중이거나 대기 중인 자막 작업이 \(busy)개 있습니다. 작업이 끝나거나 취소한 뒤 다시 시도하세요."))
        }
    }

    private func videoIDs(inside folder: String) -> Set<Int64> {
        Set(library.videos.filter { FolderOps.isInside($0.path, folder) }.map(\.id))
    }

    func createFolder(named name: String, in parent: String) throws {
        let path = try FolderOps.createFolder(named: name, in: parent)
        library.keepFolder(path)
        library.reload()
    }

    func renameFolder(_ path: String, to name: String) throws {
        try checkCanEdit(videoIDs: videoIDs(inside: path))
        finishMoves([try FolderOps.renameFolder(path, to: name)])
    }

    func moveFolder(_ path: String, into destination: String) throws {
        try checkCanEdit(videoIDs: videoIDs(inside: path))
        let move = try FolderOps.moveFolder(path, into: destination)
        library.keepFolder((path as NSString).deletingLastPathComponent)
        library.keepFolder(move.to)
        finishMoves([move])
    }

    /// 영상들을 옮기고, 옮기지 못한 영상의 설명을 돌려줍니다 (모두 옮겼으면 빈 배열).
    func moveVideos(_ ids: Set<Int64>, into destination: String) throws -> [String] {
        let list = ids.compactMap { library.video($0) }.filter { !$0.missing && $0.folder != destination }
        guard !list.isEmpty else { throw FolderOpError.sameLocation }
        try checkCanEdit(videoIDs: Set(list.map(\.id)))
        var moves: [PathMove] = []
        var failures: [String] = []
        for v in list {
            do {
                moves += try FolderOps.moveVideo(v.path, into: destination)
                library.keepFolder(v.folder)
            } catch {
                failures.append("\(v.title): \(error.localizedDescription)")
            }
        }
        finishMoves(moves)
        return failures
    }

    func trashFolder(_ path: String) throws {
        try checkCanEdit(videoIDs: videoIDs(inside: path))
        if let inner = library.roots.first(where: { FolderOps.isInside($0.path, path) }) {
            throw FolderOpError.system(L("이 폴더에는 라이브러리에 따로 추가한 폴더 ‘\(inner.name)’이(가) 있습니다. 먼저 라이브러리에서 제거하세요."))
        }
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
        catch { throw FolderOpError.system(L("휴지통으로 옮기지 못했습니다: \(error.localizedDescription)")) }
        FolderOps.markMissing(inside: path, db: db)
        library.keepFolder((path as NSString).deletingLastPathComponent)
        library.forgetFolder(path)
        let watched = settings.watchedFolderPaths.filter { !FolderOps.isInside($0, path) }
        if watched != settings.watchedFolderPaths { settings.watchedFolderPaths = watched }
        library.reload()
    }

    /// 디스크에서 옮긴 결과를 경로를 저장해 둔 모든 곳에 반영합니다.
    private func finishMoves(_ moves: [PathMove]) {
        guard !moves.isEmpty else { return }
        FolderOps.apply(moves, to: db)
        library.relocateFolders(moves)
        jobs.relocateSubtitlePaths(moves)
        let d = UserDefaults.standard
        for v in library.videos {
            for key in ["subPick.\(v.id)", "subPick2.\(v.id)"] {
                if let old = d.string(forKey: key), let new = FolderOps.relocated(old, by: moves) { d.set(new, forKey: key) }
            }
        }
        let watched = settings.watchedFolderPaths.map { FolderOps.relocated($0, by: moves) ?? $0 }
        if watched != settings.watchedFolderPaths { settings.watchedFolderPaths = watched }
        library.reload()
    }
}

// MARK: - 편집 창

struct FolderEditSheet: View {
    let request: FolderEditRequest
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var library: LibraryStore
    @State private var name = ""
    @State private var destination: String?
    @State private var errorText: String?
    @State private var trashSummary: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).lineLimit(2)
            switch request {
            case .create(let parent):
                Text(L("위치: \(parent)")).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                nameField(L("새 폴더 이름"))
            case .rename:
                nameField(L("폴더 이름"))
                Text(L("디스크에 있는 실제 폴더의 이름이 바뀝니다. 태그·별점·자막·이어보기는 그대로 유지됩니다."))
                    .font(.caption).foregroundStyle(.secondary)
            case .move, .moveVideos:
                destinationList
                if case .moveVideos = request {
                    TextField(L("새 폴더를 만들어 옮기기 (선택 사항)"), text: $name)
                    Text(L("이름을 입력하면 위에서 고른 폴더 안에 새 폴더를 만들고 그곳으로 옮깁니다. 영상과 이름이 같은 자막 파일도 함께 옮깁니다."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .trash:
                Text(trashSummary ?? L("폴더 안의 파일을 세는 중…"))
                Text(L("디스크에 있는 실제 폴더가 휴지통으로 이동합니다. 휴지통에서 되돌린 뒤 라이브러리를 다시 스캔하면 태그·별점·자막이 다시 연결됩니다."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let errorText {
                ScrollView { Text(errorText).font(.callout).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 90)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L("취소")) { app.folderEdit = nil }.keyboardShortcut(.cancelAction)
                if case .trash = request {
                    // 되돌릴 수는 있어도 많은 파일이 움직이므로 Return 키로 바로 실행되지 않게 함
                    Button(L("휴지통으로 이동"), role: .destructive, action: commit).disabled(trashSummary == nil)
                } else {
                    Button(actionTitle, action: commit).keyboardShortcut(.defaultAction).disabled(!canCommit)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if case .rename(let path) = request { name = (path as NSString).lastPathComponent }
            nameFocused = true
        }
        .task {
            guard case .trash(let path) = request else { return }
            let n = await Task.detached(priority: .userInitiated) { FolderOps.fileCount(in: path) }.value
            trashSummary = n.others > 0
                ? L("영상 \(n.videos)개와 그 밖의 파일 \(n.others)개가 들어 있습니다.") : L("영상 \(n.videos)개가 들어 있습니다.")
        }
    }

    private func nameField(_ label: String) -> some View {
        TextField(label, text: $name).focused($nameFocused)
    }

    private var destinationList: some View {
        let choices = self.choices
        return VStack(alignment: .leading, spacing: 6) {
            List(choices, selection: $destination) { c in
                Label(c.name, systemImage: c.depth == 0 ? "externaldrive" : "folder")
                    .padding(.leading, CGFloat(c.depth) * 14)
                    .help(c.path)
            }
            .frame(height: 220)
            Text(L("같은 디스크에 있는 라이브러리 폴더만 표시합니다.")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var choices: [FolderChoice] {
        switch request {
        case .move(let path):
            let parent = (path as NSString).deletingLastPathComponent
            return library.folderChoices(sameVolumeAs: [path]).filter { !FolderOps.isInside($0.path, path) && $0.path != parent }
        case .moveVideos(let ids):
            return library.folderChoices(sameVolumeAs: Set(ids.compactMap { library.video($0)?.folder }))
        default:
            return []
        }
    }

    private var title: String {
        switch request {
        case .create: return L("새 폴더")
        case .rename: return L("폴더 이름 바꾸기")
        case .move(let p): return L("‘\((p as NSString).lastPathComponent)’ 폴더를 옮길 위치")
        case .moveVideos(let ids): return L("영상 \(ids.count)개를 옮길 폴더")
        case .trash(let p): return L("‘\((p as NSString).lastPathComponent)’ 폴더를 휴지통으로 옮길까요?")
        }
    }

    private var actionTitle: String {
        switch request {
        case .create: return L("만들기")
        case .rename: return L("저장")
        default: return L("이동")
        }
    }

    private var canCommit: Bool {
        switch request {
        case .create, .rename: return !name.trimmingCharacters(in: .whitespaces).isEmpty
        case .move, .moveVideos: return destination != nil
        case .trash: return true
        }
    }

    private func commit() {
        errorText = nil
        do {
            switch request {
            case .create(let parent):
                try app.createFolder(named: name, in: parent)
            case .rename(let path):
                // 이름을 바꾸지 않고 저장을 누르면 그냥 닫음
                if name != (path as NSString).lastPathComponent { try app.renameFolder(path, to: name) }
            case .move(let path):
                guard let destination else { return }
                try app.moveFolder(path, into: destination)
            case .moveVideos(let ids):
                guard var target = destination else { return }
                if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    let created = try FolderOps.createFolder(named: name, in: target)
                    library.keepFolder(created)
                    library.reload()
                    target = created
                    // 일부 영상을 옮기지 못해 다시 누를 때 같은 폴더를 또 만들지 않도록
                    destination = created
                    name = ""
                }
                let failures = try app.moveVideos(ids, into: target)
                if !failures.isEmpty {
                    errorText = L("영상 \(failures.count)개를 옮기지 못했습니다.\n") + failures.joined(separator: "\n")
                    return
                }
            case .trash(let path):
                try app.trashFolder(path)
            }
            app.folderEdit = nil
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - 사이드바 메뉴

/// 사이드바 폴더의 오른쪽 클릭 메뉴.
struct FolderEditMenu: View {
    let path: String
    var isRoot = false
    @EnvironmentObject var app: AppModel

    var body: some View {
        Button(L("새 폴더…")) { app.folderEdit = .create(parent: path) }
        if !isRoot || AppModel.canRenameRoot(path) {
            Button(L("이름 바꾸기…")) { app.folderEdit = .rename(path: path) }
        }
        if !isRoot {
            Button(L("폴더 이동…")) { app.folderEdit = .move(path: path) }
        }
        Divider()
        Button(L("Finder에서 보기")) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        if !isRoot {
            Divider()
            Button(L("폴더를 휴지통으로 이동…"), role: .destructive) { app.folderEdit = .trash(path: path) }
        }
    }
}

// MARK: - 사이드바 "메인" 항목

/// 사이드바 "메인" 구역의 기본 항목. 항목마다 숨기거나 다시 표시할 수 있습니다.
enum MainSidebarEntry: String, CaseIterable, Identifiable {
    case all, recent, continueWatching, unwatched, noSubtitles
    var id: String { rawValue }

    /// 숨긴 항목을 쉼표로 이어 저장하는 UserDefaults 키.
    static let hiddenKey = "sidebar.hiddenMainItems"

    var item: SidebarItem {
        switch self {
        case .all: return .all
        case .recent: return .recent
        case .continueWatching: return .continueWatching
        case .unwatched: return .unwatched
        case .noSubtitles: return .noSubtitles
        }
    }

    var title: String {
        switch self {
        case .all: return L("전체 영상")
        case .recent: return L("최근 추가")
        case .continueWatching: return L("이어 보기")
        case .unwatched: return L("안 본 영상")
        case .noSubtitles: return L("자막 없음")
        }
    }

    var icon: String {
        switch self {
        case .all: return "film.stack"
        case .recent: return "clock.badge"
        case .continueWatching: return "play.circle"
        case .unwatched: return "eye.slash"
        case .noSubtitles: return "captions.bubble"
        }
    }

    static func hidden(_ stored: String) -> Set<MainSidebarEntry> {
        Set(stored.split(separator: ",").compactMap { MainSidebarEntry(rawValue: String($0)) })
    }

    static func visible(_ stored: String) -> [MainSidebarEntry] {
        let h = hidden(stored)
        return allCases.filter { !h.contains($0) }
    }

    static func setting(_ entry: MainSidebarEntry, visible: Bool, in stored: String) -> String {
        var h = hidden(stored)
        if visible { h.remove(entry) } else { h.insert(entry) }
        return allCases.filter(h.contains).map(\.rawValue).joined(separator: ",")
    }
}

/// 항목별 표시 여부를 고르는 메뉴 내용 ("메인" 제목 옆 버튼과 보기 메뉴에서 함께 사용).
struct MainSidebarToggles: View {
    @AppStorage(MainSidebarEntry.hiddenKey) private var hiddenItems = ""

    var body: some View {
        ForEach(MainSidebarEntry.allCases) { entry in
            Toggle(entry.title, isOn: Binding(
                get: { !MainSidebarEntry.hidden(hiddenItems).contains(entry) },
                set: { hiddenItems = MainSidebarEntry.setting(entry, visible: $0, in: hiddenItems) }
            ))
        }
        Divider()
        Button(L("모두 표시")) { hiddenItems = "" }.disabled(hiddenItems.isEmpty)
    }
}
