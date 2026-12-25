import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 메인 창의 위치·크기를 저장했다가 다음 실행 때 그대로 복원합니다.
@MainActor
final class MainWindowFrameStore {
    static let shared = MainWindowFrameStore()
    private static let key = "StrixMainWindowFrame"
    private var observers: [NSObjectProtocol] = []
    private weak var window: NSWindow?
    private var extraWidth: () -> CGFloat = { 0 }

    /// 저장된 창 위치가 있고, 현재 연결된 화면에 충분히 보이면 반환합니다.
    static func restorableFrame() -> NSRect? {
        guard let str = UserDefaults.standard.string(forKey: key) else { return nil }
        let r = NSRectFromString(str)
        guard r.width >= 600, r.height >= 400 else { return nil }
        let visible = NSScreen.screens.contains { screen in
            let inter = screen.visibleFrame.intersection(r)
            return inter.width >= 200 && inter.height >= 150
        }
        return visible ? r : nil
    }

    func track(_ win: NSWindow, extraWidth: @escaping () -> CGFloat) {
        guard window !== win else { return }
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        window = win
        self.extraWidth = extraWidth
        let names: [Notification.Name] = [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification, NSWindow.willCloseNotification]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.save() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        })
    }

    private func save() {
        guard let win = window, !win.styleMask.contains(.fullScreen) else { return }
        var f = win.frame
        f.size.width = max(600, f.width - extraWidth())
        UserDefaults.standard.set(NSStringFromRect(f), forKey: Self.key)
    }
}

/// Bridges the hosting AppKit `NSWindow` into SwiftUI so slide-out drawers can smoothly expand/shrink the window frame.
private struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            if let win = v.window { onResolve(win) }
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let win = nsView.window { onResolve(win) }
        }
    }
}

struct MainView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @AppStorage("showVideoInfo") private var showVideoInfo = true   // 라이브러리 탭 팝업과 공유
    @State private var isDropTargeted = false
    @State private var hostWindow: NSWindow?
    @State private var didApplyInitialSize = false
    @State private var topTabLayout: TopTabLayout = .full
    /// 사이드바·목록·영상 정보가 나눠 쓰는 창 안쪽 크기
    @State private var paneArea: CGSize = .zero
    @State private var sidebarWidth = PaneSize.sidebar.load()
    @State private var videoInfoHeight = PaneSize.videoInfo.load()
    @State private var showsInspectorLayout = false
    @AppStorage("lastSettingsTab") private var lastSettingsTabRaw = SettingsSectionTab.power.rawValue
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    private let baseWidth: CGFloat = 1060
    private let baseHeight: CGFloat = 740

    private var showsBrowserList: Bool {
        switch library.sidebar ?? .all {
        case .transcriptSearch, .jobs, .duplicates: return false
        default: return true
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 0) {
                if app.showSidebar {
                    SidebarView()
                        .frame(width: PaneSize.sidebar.fitted(sidebarWidth, in: paneArea.width))
                        .transition(.move(edge: .leading))
                    PaneDivider(pane: .sidebar, placement: .trailingEdge, total: paneArea.width, length: $sidebarWidth)
                }

                VStack(spacing: 0) {
                    content
                        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    if showVideoInfo && showsBrowserList {
                        PaneDivider(pane: .videoInfo, placement: .topEdge, total: paneArea.height, length: $videoInfoHeight)
                        videoInfoPanel
                            .frame(height: PaneSize.videoInfo.fitted(videoInfoHeight, in: paneArea.height))
                            .transition(.move(edge: .bottom))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let req = app.nowPlaying {
                InlinePlayerView(request: req) { app.closePlayer() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                    .zIndex(2)
            }

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.accentColor.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 14)))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill").font(.system(size: 40)).foregroundStyle(Color.accentColor)
                            Text(L("폴더 · 동영상 · 자막 파일을 여기에 놓으세요")).font(.title3.bold())
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .padding(12)
                    .allowsHitTesting(false)
                    .zIndex(3)
            }
        }
        // 내용이 넘쳐도 아래에서 재는 크기는 창 크기로 고정합니다 (넘친 크기를 재면 끄는 동안 영역이 계속 커짐)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        // 창 폭에 맞춰 상단 탭 크기 단계를 고릅니다 (넘치면 macOS가 툴바 항목을 ≫ 메뉴로 숨김)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { paneArea = geo.size; updateTopTabLayout(geo.size.width) }
                    .onChange(of: geo.size) { _, size in paneArea = size; updateTopTabLayout(size.width) }
            }
        )
        // 상단 탭 바로 아래: 진행 중인 작업의 실시간 진행 막대 (작업이 없으면 보이지 않음)
        .overlay(alignment: .top) {
            JobsLiveProgressBar()
                .allowsHitTesting(true)
        }
        .background(
            WindowAccessor { win in
                if hostWindow !== win {
                    hostWindow = win
                    app.libraryWindow = win
                }
                if !didApplyInitialSize {
                    didApplyInitialSize = true
                    if let saved = MainWindowFrameStore.restorableFrame() {
                        // 마지막으로 닫았던 위치·크기에서 엽니다.
                        win.setFrame(saved, display: true, animate: false)
                    } else {
                        let screenFrame = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
                        let w = min(baseWidth, screenFrame.width - 40)
                        let h = min(baseHeight, screenFrame.height - 40)
                        let x = screenFrame.midX - w / 2
                        let y = screenFrame.midY - h / 2
                        win.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true, animate: false)
                    }
                    MainWindowFrameStore.shared.track(win) { 0 }
                }
            }
        )
        .animation(.spring(duration: 0.28, bounce: 0.06), value: app.showSidebar)
        .animation(.spring(duration: 0.24, bounce: 0.05), value: showVideoInfo)
        // 설정은 별도 창으로 엽니다: 탭이 지정되면 설정 창을 열거나 앞으로 가져오고, nil이면 닫습니다.
        .onChange(of: app.activeSettingsTab) { _, newValue in
            if let t = newValue {
                lastSettingsTabRaw = t.rawValue
                openWindow(id: "settings")
            } else {
                dismissWindow(id: "settings")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onReceive(NotificationCenter.default.publisher(for: .strixOpenPlayer)) { note in
            if let vid = note.object as? Int64 { app.play(vid) }
        }
        .toolbar {
            // 실행 · 성능 · 자막 · 번역 · 라이브러리 탭 + 설정 버튼: 어느 화면에서나 맨 위 툴바 가운데에 표시합니다.
            // (사이드바 버튼은 없애고 ⌃⌘S 로 여닫습니다. 예전 오른쪽 위 버튼들 — 설정 · 폴더 추가 · 다시 스캔 · 영상 정보 — 과 스캔 진행 표시를 이 탭 줄로 옮겼습니다)
            ToolbarItem(placement: .principal) {
                JobsToolbarTabs(layout: topTabLayout)
                    .environmentObject(app)
                    .environmentObject(jobs)
                    .environmentObject(settings)
                    .environmentObject(library)
            }
        }
    }

    private var videoInfoPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label(L("영상 정보"), systemImage: "info.circle")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button { showsInspectorLayout.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("표시할 항목"))
                .help(L("표시할 항목"))
                .popover(isPresented: $showsInspectorLayout, arrowEdge: .top) { InspectorLayoutEditor() }
                Button {
                    withAnimation(.spring(duration: 0.25, bounce: 0.05)) {
                        showVideoInfo = false
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("영상 정보 패널 닫기"))
                .help(L("영상 정보 패널 닫기"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.bar)
            Divider()
            InspectorView()
        }
    }

    private func updateTopTabLayout(_ width: CGFloat) {
        let next = TopTabLayout.fitting(windowWidth: width)
        if next != topTabLayout { topTabLayout = next }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let valid = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !valid.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for p in valid {
                let u: URL? = await withCheckedContinuation { cont in
                    _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
                }
                if let u { urls.append(u) }
            }
            if !urls.isEmpty {
                await library.handleDroppedURLs(urls)
            }
        }
        return true
    }

    @ViewBuilder private var content: some View {
        switch library.sidebar ?? .all {
        case .transcriptSearch: TranscriptSearchView()
        case .jobs: JobsView()
        case .duplicates: DuplicatesView()
        default: BrowserView()
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @State private var renamingTag: Tag?
    @State private var newTagName = ""
    // 섹션 접기/펼치기 상태 (앱을 다시 켜도 유지)
    @AppStorage("sidebar.expanded.tools") private var toolsExpanded = true
    @AppStorage("sidebar.expanded.main") private var mainExpanded = true
    @AppStorage(MainSidebarEntry.hiddenKey) private var hiddenMainItems = ""
    @AppStorage("sidebar.expanded.folders") private var foldersExpanded = true
    @AppStorage("sidebar.expanded.tags") private var tagsExpanded = true

    var body: some View {
        List(selection: $library.sidebar) {
            // 기본 항목은 "메인"에, 디스크의 실제 폴더는 "폴더"에 둡니다
            mainSection
            Section(L("폴더"), isExpanded: $foldersExpanded) {
                ForEach(library.roots) { root in
                    DisclosureGroup {
                        OutlineGroup(library.folderTrees[root.id] ?? [], children: \.children) { node in
                            HStack {
                                Label(node.name, systemImage: "folder")
                                Spacer()
                                Text("\(node.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                            .tag(SidebarItem.folder(node.path))
                            .contextMenu { FolderEditMenu(path: node.path) }
                        }
                    } label: {
                        let isWatched = settings.watchFolders && settings.watchedFolderPaths.contains(root.path)
                        HStack(spacing: 4) {
                            Label(root.name, systemImage: "externaldrive")
                            if isWatched {
                                Image(systemName: "eye.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                                    .help(L("실시간 자동 감시 중"))
                            }
                        }
                        .tag(SidebarItem.root(root.id))
                        .contextMenu {
                            Button(settings.watchedFolderPaths.contains(root.path) ? L("✓ 실시간 자동 감시 해제") : L("실시간 자동 감시 폴더로 지정")) {
                                settings.toggleWatchedFolder(root.path)
                                if settings.watchedFolderPaths.contains(root.path) { settings.watchFolders = true }
                            }
                            Divider()
                            FolderEditMenu(path: root.path, isRoot: true)
                            Button(L("라이브러리에서 제거 (파일은 그대로)"), role: .destructive) { app.requestRemoveRoot(root) }
                        }
                    }
                }
                if library.roots.isEmpty {
                    Button { library.promptAddRoot() } label: { Label(L("폴더 추가…"), systemImage: "plus") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            Section(L("도구"), isExpanded: $toolsExpanded) {
                Label(L("대사 검색"), systemImage: "text.magnifyingglass").tag(SidebarItem.transcriptSearch)
                HStack {
                    Label(L("자막 작업"), systemImage: "waveform")
                    Spacer()
                    if jobs.activeCount > 0 { badge(jobs.activeCount) }
                }.tag(SidebarItem.jobs)
                Label(L("중복 정리"), systemImage: "square.on.square").tag(SidebarItem.duplicates)
                let missing = library.count(for: .missing)
                if missing > 0 {
                    HStack { Label(L("사라진 파일"), systemImage: "exclamationmark.triangle"); Spacer(); badge(missing) }
                        .tag(SidebarItem.missing)
                }
            }
            Section(L("태그"), isExpanded: $tagsExpanded) {
                ForEach(Tag.categories, id: \.self) { cat in
                    let list = library.tags.filter { $0.category == cat }
                    if !list.isEmpty {
                        if !cat.isEmpty { Text(L(key: cat)).font(.caption).foregroundStyle(.secondary) }
                        ForEach(list) { tag in
                            HStack {
                                Circle().fill(Color(hex: tag.color)).frame(width: 8, height: 8)
                                Text(tag.name)
                                Spacer()
                                Text("\(tag.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(SidebarItem.tag(tag.id))
                            .contextMenu {
                                Button(L("이름 바꾸기…")) { renamingTag = tag; newTagName = tag.name }
                                Menu(L("분류")) {
                                    ForEach(Tag.categories, id: \.self) { c in
                                        Button(c.isEmpty ? L("일반") : L(key: c)) { library.setTagCategory(tag.id, c) }
                                    }
                                }
                                Divider()
                                Button(L("태그 삭제"), role: .destructive) { library.deleteTag(tag.id) }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .sheet(item: $renamingTag) { tag in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("태그 이름 바꾸기")).font(.headline)
                TextField(L("이름"), text: $newTagName).frame(width: 260)
                HStack {
                    Spacer()
                    Button(L("취소")) { renamingTag = nil }
                    Button(L("저장")) { library.renameTag(tag.id, to: newTagName); renamingTag = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding(20)
        }
    }

    private var mainSection: some View {
        Section(isExpanded: $mainExpanded) {
            ForEach(MainSidebarEntry.visible(hiddenMainItems)) { entry in
                row(entry.item, entry.title, entry.icon)
                    .contextMenu {
                        Button(L("‘\(entry.title)’ 숨기기")) { hideMainItem(entry) }
                        Menu(L("표시할 항목")) { MainSidebarToggles() }
                    }
            }
        } header: {
            HStack {
                Text(L("메인"))
                Spacer()
                Menu { MainSidebarToggles() } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(L("메인에 표시할 항목"))
                    .help(L("메인에 표시할 항목 고르기"))
            }
        }
    }

    private func hideMainItem(_ entry: MainSidebarEntry) {
        hiddenMainItems = MainSidebarEntry.setting(entry, visible: false, in: hiddenMainItems)
        // 보고 있던 항목을 숨기면 남아 있는 첫 항목으로 이동
        if library.sidebar == entry.item, let first = MainSidebarEntry.visible(hiddenMainItems).first { library.sidebar = first.item }
    }

    private func row(_ item: SidebarItem, _ title: String, _ icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text("\(library.count(for: item))").font(.caption).foregroundStyle(.secondary)
        }.tag(item)
    }

    private func badge(_ n: Int) -> some View {
        Text("\(n)").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor.opacity(0.25)))
    }
}

// MARK: - Browser

struct BrowserView: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.layoutDirection) private var layoutDirection
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject private var playerHost: AppModel

    var body: some View {
        let videos = library.visibleVideos()
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    browserHeaderTitle(count: videos.count)
                    Spacer()
                    browserHeaderControls
                }
                VStack(alignment: .leading, spacing: 6) {
                    browserHeaderTitle(count: videos.count)
                    browserHeaderControls
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
            Divider()

            if case .noSubtitles = library.sidebar ?? .all, !videos.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        noSubtitlesHeader(count: videos.count)
                        Spacer()
                        noSubtitlesActions(videos: videos)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        noSubtitlesHeader(count: videos.count)
                        noSubtitlesActions(videos: videos)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            }
            if library.roots.isEmpty && library.videos.isEmpty {
                EmptyLibraryView()
            } else if videos.isEmpty {
                ContentUnavailableView(library.searchText.isEmpty ? L("영상이 없습니다") : L("검색 결과가 없습니다"),
                                       systemImage: "film", description: Text(library.searchText.isEmpty ? "" : L("대사로 찾으려면 ‘대사 검색’을 사용해 보세요.")))
            } else if library.viewMode == .grid {
                GridBrowser(videos: videos, open: open)
            } else {
                ListBrowser(videos: videos, open: open)
            }
            if case .missing = library.sidebar ?? .all, !videos.isEmpty {
                HStack {
                    Text(L("파일이 이동되었다면 새 위치의 폴더를 추가하고 다시 스캔하면 태그·자막이 자동으로 연결됩니다."))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("목록에서 모두 지우기"), role: .destructive) { app.requestForgetMissing() }
                }.padding(8)
            }
        }
        .onKeyPress(phases: .down) { press in handleBrowserKey(press, videos: videos) }
    }

    @ViewBuilder
    private func browserHeaderTitle(count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.headline)
            Text(L("\(count)개")).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var browserHeaderControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField(L("제목, 폴더, 태그, 메모 검색"), text: $library.searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .frame(minWidth: 120, maxWidth: 220)
                if !library.searchText.isEmpty {
                    Button { library.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("검색어 지우기"))
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.10)))

            Picker(L("보기"), selection: $library.viewMode) {
                Image(systemName: "square.grid.2x2").tag(ViewMode.grid)
                Image(systemName: "list.bullet").tag(ViewMode.list)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 64)

            Menu {
                Picker(L("정렬"), selection: $library.sortKey) {
                    ForEach(SortKey.allCases) { Text($0.label).tag($0) }
                }
                Toggle(L("오름차순"), isOn: $library.sortAscending)
            } label: {
                Label(L("정렬"), systemImage: "arrow.up.arrow.down").font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if library.viewMode == .grid {
                Slider(value: $settings.gridSize, in: 80...380).frame(width: 80).help(L("썸네일 크기"))
            }
        }
    }

    private var title: String {
        switch library.sidebar ?? .all {
        case .all: return L("전체 영상")
        case .recent: return L("최근 추가")
        case .continueWatching: return L("이어 보기")
        case .unwatched: return L("안 본 영상")
        case .noSubtitles: return L("자막 없음")
        case .missing: return L("사라진 파일")
        case .root(let id): return library.roots.first { $0.id == id }?.name ?? L("폴더")
        case .folder(let p): return (p as NSString).lastPathComponent
        case .tag(let id): return "#" + (library.tags.first { $0.id == id }?.name ?? "")
        default: return "Strix"
        }
    }

    private func open(_ v: Video) {
        playerHost.play(v.id)
    }

    @ViewBuilder
    private func noSubtitlesHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "captions.bubble").foregroundStyle(.blue)
            Text(L("자막이 없는 영상 \(count)개")).font(.callout.bold())
        }
    }

    @ViewBuilder
    private func noSubtitlesActions(videos: [Video]) -> some View {
        HStack(spacing: 8) {
            Button {
                jobs.enqueueTranscribe(videos.map(\.id), translateAfter: false)
                library.sidebar = .jobs
            } label: {
                Label(L("모두 자막 생성"), systemImage: "waveform")
            }
            .controlSize(.small)
            if settings.enableTranslation {
                Button {
                    jobs.enqueueTranscribe(videos.map(\.id), translateAfter: true)
                    library.sidebar = .jobs
                } label: {
                    Label(L("모두 생성 + \(settings.targetLanguagesLabel) 번역"), systemImage: settings.translationProvider.isOnDevice ? "laptopcomputer" : "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private func handleBrowserKey(_ press: KeyPress, videos: [Video]) -> KeyPress.Result {
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView { return .ignored }
        // ⌘A / ⌘C / ⌘V / ⌘⌫ are handled by the Edit menu (EditRouter) so they work without keyboard focus.
        if press.modifiers.contains(.command) { return .ignored }
        if press.key == .escape && !library.selection.isEmpty {
            library.selection = []
            return .handled
        }
        if library.viewMode == .grid, press.key == .leftArrow || press.key == .rightArrow, !videos.isEmpty {
            // 아랍어·히브리어 화면은 격자가 오른쪽부터 채워지므로 왼쪽 화살표가 다음 영상
            let step = (press.key == .rightArrow) == (layoutDirection == .leftToRight) ? 1 : -1
            let cur = library.selection.first.flatMap { id in videos.firstIndex { $0.id == id } }
            let next = cur.map { max(0, min(videos.count - 1, $0 + step)) } ?? (step > 0 ? 0 : videos.count - 1)
            if press.modifiers.contains(.shift) { library.selection.insert(videos[next].id) }
            else { library.selection = [videos[next].id] }
            return .handled
        }
        guard press.modifiers.isEmpty else { return .ignored }
        if press.key == .space || press.key == .return {
            if let firstID = library.selection.first, let v = library.video(firstID) {
                open(v)
                return .handled
            }
        }
        return .ignored
    }
}

struct EmptyLibraryView: View {
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack").font(.system(size: 52)).foregroundStyle(.secondary)
            Text(L("Strix 에 오신 것을 환영합니다")).font(.title2.bold())
            Text(L("동영상 폴더를 추가하면 썸네일·길이·해상도를 분석하고,\n기존 자막 파일까지 대사 검색에 넣어 줍니다."))
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button { library.promptAddRoot() } label: { Label(L("폴더 추가…"), systemImage: "folder.badge.plus") }
                .controlSize(.large).keyboardShortcut(.defaultAction)
            DependencyStatusView().frame(maxWidth: 460).padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct GridBrowser: View {
    let videos: [Video]
    let open: (Video) -> Void
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var settings: AppSettings
    @FocusState private var gridFocused: Bool
    @State private var anchorID: Int64?

    // MARK: 끌어서 선택 (Finder처럼: 끌면 사각형에 닿은 영상 선택, ⇧ 추가, ⌘ 반전, 가장자리에서 자동 스크롤)
    private enum MarqueeMode { case replace, add, toggle }
    private struct ScrollInfo: Equatable { var visible: CGRect; var contentHeight: CGFloat }
    @State private var cardFrames: [Int64: CGRect] = [:]
    @State private var marquee: CGRect?
    @State private var marqueeStart: CGPoint?
    @State private var marqueeBase: Set<Int64> = []
    @State private var marqueeMode: MarqueeMode = .replace
    @State private var dragPoint: CGPoint = .zero
    @State private var pointerInViewport: CGFloat = 0
    @State private var scroll = ScrollInfo(visible: .zero, contentHeight: 0)
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var autoScroll: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            let availW = max(160, geo.size.width)
            let compact = availW < 560
            let pad: CGFloat = compact ? 10 : 16
            let smallCards = settings.gridSize < VideoCard.smallWidth
            let colSpacing: CGFloat = compact || smallCards ? 10 : 14
            let effectiveMin = min(settings.gridSize, max(135, availW - pad * 2))
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: effectiveMin, maximum: max(effectiveMin * 1.5, effectiveMin + 60)), spacing: colSpacing)],
                    spacing: compact || smallCards ? 12 : 18
                ) {
                    ForEach(videos) { v in
                        VideoCard(video: v, selected: library.selection.contains(v.id))
                            // 카드 위치를 직접 기록 (끌어서 선택할 때 사각형과 겹치는지 판단)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("grid")) } action: { cardFrames[v.id] = $0 }
                            .onTapGesture(count: 2) { open(v) }
                            .onTapGesture { select(v) }
                            // VoiceOver: 카드 하나를 제목·크기·해상도·길이를 묶은 한 항목으로 읽고, 선택·재생을 할 수 있게
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(library.selection.contains(v.id) ? [.isButton, .isSelected] : [.isButton])
                            .accessibilityAction { select(v) }
                            .accessibilityAction(named: L("재생")) { open(v) }
                            // 카드 위에서 시작한 끌기도 선택 사각형으로 (카드의 클릭 동작보다 먼저 가로채이지 않도록 카드에 직접 붙임)
                            .simultaneousGesture(marqueeGesture)
                            .contextMenu { VideoContextMenu(ids: library.selection.contains(v.id) ? library.selection : [v.id], open: open) }
                    }
                }
                .padding(pad)
                // 영상이 적어도 아래쪽 빈 곳에서 끌기를 시작할 수 있게 화면 높이만큼 채움
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                // 빈 곳도 끌기를 받도록 영역을 채우고, 카드 위에서 시작한 끌기도 선택 사각형으로 (클릭·더블클릭은 그대로)
                .background(Color.clear.contentShape(Rectangle()).gesture(marqueeGesture))
                .overlay(alignment: .topLeading) {
                    if let r = marquee {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.15))
                            .overlay(Rectangle().stroke(Color.accentColor.opacity(0.8), lineWidth: 1))
                            .frame(width: r.width, height: r.height)
                            .offset(x: r.minX, y: r.minY)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .environment(\.layoutDirection, .leftToRight)   // 마우스 좌표는 언어와 관계없이 왼쪽 위 기준
                            .allowsHitTesting(false)
                    }
                }
                .coordinateSpace(name: "grid")
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: ScrollInfo.self) { g in
                ScrollInfo(visible: g.visibleRect, contentHeight: g.contentSize.height)
            } action: { _, info in
                scroll = info
            }
            .onChange(of: videos.map(\.id)) { _, _ in cardFrames = [:] }
            .onDisappear { autoScroll?.cancel(); autoScroll = nil }
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.4))
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .onTapGesture { library.selection = []; gridFocused = true }
        }
    }

    private var marqueeGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("grid"))
            .onChanged { g in
                if marqueeStart == nil {
                    marqueeStart = g.startLocation
                    let mods = NSEvent.modifierFlags
                    marqueeMode = mods.contains(.command) ? .toggle : (mods.contains(.shift) ? .add : .replace)
                    marqueeBase = library.selection
                    gridFocused = true
                }
                dragPoint = g.location
                pointerInViewport = g.location.y - scroll.visible.minY
                updateMarquee()
                updateAutoScroll()
            }
            .onEnded { _ in
                autoScroll?.cancel(); autoScroll = nil
                marquee = nil
                marqueeStart = nil
            }
    }

    private func updateMarquee() {
        guard let s = marqueeStart else { return }
        let r = CGRect(x: min(s.x, dragPoint.x), y: min(s.y, dragPoint.y),
                       width: abs(dragPoint.x - s.x), height: abs(dragPoint.y - s.y))
        marquee = r
        let hit = Set(cardFrames.compactMap { $0.value.intersects(r) ? $0.key : nil })
        let inRect = hit.intersection(videos.map(\.id))
        let next: Set<Int64>
        switch marqueeMode {
        case .replace: next = inRect
        case .add: next = marqueeBase.union(inRect)
        case .toggle: next = marqueeBase.symmetricDifference(inRect)
        }
        if next != library.selection { library.selection = next }
        if let first = videos.first(where: { inRect.contains($0.id) }) { anchorID = first.id }
    }

    /// 마우스를 위·아래 가장자리 근처에 두면 Finder처럼 계속 스크롤하면서 선택을 넓힘
    private func scrollDirection() -> CGFloat {
        let edge: CGFloat = 36
        let v = scroll.visible
        if dragPoint.y > v.maxY - edge, v.maxY < scroll.contentHeight - 1 { return 1 }
        if dragPoint.y < v.minY + edge, v.minY > 1 { return -1 }
        return 0
    }

    private func updateAutoScroll() {
        guard scrollDirection() != 0 else { autoScroll?.cancel(); autoScroll = nil; return }
        guard autoScroll == nil else { return }
        autoScroll = Task { @MainActor in
            while !Task.isCancelled, marqueeStart != nil {
                let dir = scrollDirection()
                if dir == 0 { break }
                let maxY = max(0, scroll.contentHeight - scroll.visible.height)
                scrollPosition.scrollTo(y: min(maxY, max(0, scroll.visible.minY + 20 * dir)))
                try? await Task.sleep(nanoseconds: 16_000_000)
                // 마우스는 화면에서 그대로 있으므로, 내용 기준 위치는 스크롤한 만큼 움직임
                dragPoint.y = scroll.visible.minY + pointerInViewport
                updateMarquee()
            }
            autoScroll = nil
        }
    }

    private func select(_ v: Video) {
        gridFocused = true   // so Space/Return/arrow keys reach the browser after a click
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            if library.selection.contains(v.id) { library.selection.remove(v.id) } else { library.selection.insert(v.id) }
            anchorID = v.id
        } else if mods.contains(.shift), let anchor = anchorID ?? library.selection.first,
                  let a = videos.firstIndex(where: { $0.id == anchor }), let b = videos.firstIndex(where: { $0.id == v.id }) {
            library.selection = Set(videos[min(a, b)...max(a, b)].map(\.id))
        } else {
            library.selection = [v.id]
            anchorID = v.id
        }
    }
}

struct VideoCard: View {
    /// 썸네일 크기가 이보다 작으면 글자를 줄이고 해상도 배지를 숨깁니다.
    static let smallWidth: Double = 120
    let video: Video
    let selected: Bool
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var settings: AppSettings
    @State private var hover = false
    @State private var hoverFrac: CGFloat?
    @State private var strip: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .bottomLeading) {
                    thumbnail(size: geo.size)
                    // Badges (adapt cleanly on compact card widths)
                    let isCompactCard = geo.size.width < 175
                    VStack {
                        HStack(spacing: isCompactCard ? 3 : 4) {
                            if !video.resolutionLabel.isEmpty && geo.size.width >= Self.smallWidth { pill(video.resolutionLabel) }
                            if video.hasSubtitles { pill(L("자막"), color: .blue) }
                            if !isCompactCard && video.audioTracks > 1 { pill(L("음성 \(video.audioTracks)")) }
                            Spacer()
                        }
                        Spacer()
                        HStack {
                            Spacer()
                            if video.duration > 0 { pill(Fmt.time(video.duration)) }
                        }
                    }
                    .padding(isCompactCard ? 4 : 6)
                    if video.progress > 0.01 {
                        GeometryReader { g in
                            Rectangle().fill(Color.red).frame(width: g.size.width * video.progress, height: 3)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 3))
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        hover = true
                        hoverFrac = max(0, min(0.999, p.x / max(1, geo.size.width)))
                    case .ended:
                        hover = false; hoverFrac = nil
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            Text(video.title).font(.system(size: settings.gridSize < Self.smallWidth ? 10 : 12, weight: .medium)).lineLimit(2).truncationMode(.middle)
            HStack(spacing: 6) {
                Text(Fmt.bytes(video.size))
                if video.playCount > 0 { Text(L("· \(video.playCount)회 재생")) }
            }
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .task(id: hover) {
            guard hover, settings.hoverPreview, strip == nil else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)  // don't build strips for cards we just fly over
            guard hover, let url = await library.ensurePreview(video) else { return }
            strip = await ImageCache.shared.image(at: url)
        }
    }

    @ViewBuilder private func thumbnail(size: CGSize) -> some View {
        let blur = settings.blurThumbnails && !hover
        ZStack {
            Color.black
            if hover, let strip, let f = hoverFrac {
                StripFrame(image: strip, index: Int(f * CGFloat(Thumbnailer.stripFrames)), count: Thumbnailer.stripFrames)
            } else {
                AsyncThumb(url: AppPaths.thumb(video.id), version: video.thumbVer)
            }
        }
        .blur(radius: blur ? 14 : 0)
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func pill(_ s: String, color: Color = .black) -> some View {
        Text(s).font(.system(size: 9, weight: .bold)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.72)))
    }
}

struct StripFrame: View {
    let image: NSImage
    let index: Int
    let count: Int
    var body: some View {
        GeometryReader { g in
            Image(nsImage: image)
                .resizable()
                .frame(width: g.size.width * CGFloat(count), height: g.size.height)
                .offset(x: -g.size.width * CGFloat(min(index, count - 1)))
        }
        .clipped()
        .environment(\.layoutDirection, .leftToRight)   // 장면 띠는 왼쪽부터 시간순
    }
}

struct AsyncThumb: View {
    let url: URL
    var version: Int = 0
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "film").font(.title).foregroundStyle(.gray)
            }
        }
        .task(id: "\(url.path)#\(version)") {
            image = await ImageCache.shared.image(at: url, version: version)
        }
    }
}

struct ListBrowser: View {
    let videos: [Video]
    let open: (Video) -> Void
    @EnvironmentObject var library: LibraryStore

    var body: some View {
        Table(videos, selection: $library.selection) {
            TableColumn(L("제목")) { v in
                HStack {
                    AsyncThumb(url: AppPaths.thumb(v.id), version: v.thumbVer).frame(width: 64, height: 36).clipped().cornerRadius(3)
                    Text(v.title).lineLimit(1)
                }
            }.width(min: 220, ideal: 380)
            TableColumn(L("길이")) { v in Text(Fmt.time(v.duration)).monospacedDigit() }.width(60)
            TableColumn(L("해상도")) { v in Text(v.resolutionLabel) }.width(60)
            TableColumn(L("코덱")) { v in Text(v.vcodec) }.width(60)
            TableColumn(L("크기")) { v in Text(Fmt.bytes(v.size)) }.width(70)
            TableColumn(L("자막")) { v in Image(systemName: v.hasSubtitles ? "captions.bubble.fill" : "minus").foregroundStyle(v.hasSubtitles ? .blue : .secondary) }.width(40)
            TableColumn(L("추가일")) { v in Text(Fmt.date(v.added)).font(.caption) }.width(min: 110, ideal: 130)
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            VideoContextMenu(ids: ids, open: open)
        } primaryAction: { ids in
            if let id = ids.first, let v = library.video(id) { open(v) }
        }
    }
}

struct VideoContextMenu: View {
    let ids: Set<Int64>
    let open: (Video) -> Void
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        if ids.count == 1, let id = ids.first, let v = library.video(id) {
            Button(v.resumePos > 5 ? L("이어서 재생 (\(Fmt.time(v.resumePos)))") : L("재생")) { open(v) }
            Menu(L("영상 언어 (자막 만들 때)")) {
                let current = LiveCaptioner.forcedLanguage(videoID: v.id) ?? "auto"
                Button((current == "auto" ? "✓ " : "") + L("자동 감지")) { LiveCaptioner.setForcedLanguage(nil, videoID: v.id) }
                Divider()
                ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { opt in
                    Button((current == (opt.code.hasPrefix("zh") ? "zh" : opt.code) ? "✓ " : "") + opt.name) {
                        LiveCaptioner.setForcedLanguage(opt.code, videoID: v.id)
                        LiveCueCache.remove(videoID: v.id)
                    }
                }
            }
            if v.resumePos > 5 {
                Button(L("처음부터 다시 보기")) { app.play(v.id, start: 0) }
                Button(L("처음부터 보기 기록 지우기")) { library.resetResume(ids) }
            }
            Divider()
        }
        Button(L("자막 생성 (\(ids.count))")) { jobs.enqueueTranscribe(Array(ids), translateAfter: false) }
        Button(L("자막 생성 + \(settings.targetLanguagesLabel) \(settings.translationProvider.shortBadge) (\(ids.count))")) { jobs.enqueueTranscribe(Array(ids), translateAfter: true) }
        if settings.enableTranslation {
            Button(L("선택한 영상의 자막만 번역")) { app.translateExistingSubtitles(ids) }
                .disabled(!ids.contains { (library.video($0)?.subtitleCount ?? 0) > 0 })
        }
        Divider()
        Menu(L("태그 추가")) {
            ForEach(library.tags) { t in Button(t.name) { library.addTag(named: t.name, to: ids) } }
        }
        Button(L("폴더로 이동… (\(ids.count))")) { app.folderEdit = .moveVideos(ids) }
        Button(L("Finder에서 보기")) { library.revealInFinder(ids) }
        Divider()
        Menu(L("자막 삭제")) {
            Button(L("문제 있는 자막만 삭제…")) { app.requestSubtitleDelete(ids, scope: .problematic) }
            Button(L("Strix가 만든 자막만 삭제…")) { app.requestSubtitleDelete(ids, scope: .strixMade) }
            Button(L("모든 자막 삭제 (외부 자막 파일 포함)…")) { app.requestSubtitleDelete(ids, scope: .all) }
        }
        Button(L("영상 휴지통으로 이동"), role: .destructive) { app.requestTrash(ids) }
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        let v = UInt64(s, radix: 16) ?? 0x888888
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
