import SwiftUI
import AppKit
import Combine
import LocalAuthentication

struct PlayerRequest: Codable, Hashable {
    var videoID: Int64
    var start: Double?
    var nonce = UUID()   // lets the same video open again at a different time
}

@MainActor
final class AppModel: ObservableObject {
    let settings: AppSettings
    let db: Database
    let library: LibraryStore
    let jobs: JobQueue
    @Published var locked: Bool
    @Published var showSupport = false
    @Published var activeSettingsTab: SettingsSectionTab? = nil
    /// 왼쪽 사이드바 표시 여부 (툴바 버튼 없이 ⌃⌘S 로 여닫음, 다음 실행에도 유지)
    @Published var showSidebar: Bool = UserDefaults.standard.object(forKey: "showSidebar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSidebar, forKey: "showSidebar") }
    }
    @Published var fatalError: String?
    /// Main library window (set by MainView) so ⌘A/⌘C/⌘V can target the video browser instead of text fields.
    weak var libraryWindow: NSWindow?
    /// Video currently playing inside the main window (single-window playback). nil = library view.
    @Published var nowPlaying: PlayerRequest?
    /// Pending "delete existing subtitles" request, confirmed by one shared alert in RootView.
    @Published var pendingSubtitleDelete: (ids: Set<Int64>, scope: LibraryStore.SubtitleDeleteScope)?

    /// 폴더 만들기·이름 바꾸기·이동·휴지통 창 (RootView의 시트 하나로 표시)
    @Published var folderEdit: FolderEditRequest?

    func requestSubtitleDelete(_ ids: Set<Int64>, scope: LibraryStore.SubtitleDeleteScope) {
        guard !ids.isEmpty else { return }
        if library.subtitlesToDelete(ids, scope: scope).isEmpty { NSSound.beep(); return }
        pendingSubtitleDelete = (ids, scope)
    }

    func play(_ videoID: Int64, start: Double? = nil) {
        library.selection = [videoID]
        nowPlaying = PlayerRequest(videoID: videoID, start: start)
    }

    func closePlayer() {
        nowPlaying = nil
        DispatchQueue.main.async { self.libraryWindow?.makeFirstResponder(nil) }
    }
    private let folderWatcher = FolderWatcher()
    private var watchCancellables: Set<AnyCancellable> = []

    init() {
        AppSettings.migrateLegacyDefaults()
        let settings = AppSettings()
        self.settings = settings
        Tools.ffmpegOverride = settings.ffmpegPath
        Tools.whisperOverride = settings.whisperPath
        Tools.libwhisperOverride = settings.libwhisperPath
        DispatchQueue.global(qos: .utility).async { CheckpointStore.purgeStale() }
        let db: Database
        var dbOpenError: String?
        do { db = try Database(path: AppPaths.database.path) } catch {
            // Last resort: in-memory DB so the app still opens and can show the error (RootView's alert).
            db = try! Database(path: ":memory:")
            dbOpenError = L("라이브러리 파일을 열지 못했습니다. 지금은 빈 임시 라이브러리로 열려 있어서, 이번에 바꾸는 내용은 저장되지 않습니다.")
                + "\n\n" + L("원인: \(error.localizedDescription)\n파일: \(AppPaths.database.path)") + "\n\n"
                + L("디스크 공간이나 권한을 확인한 뒤 Strix를 다시 열어 보세요. 그래도 안 되면 Strix를 종료하고 이 파일을 다른 곳으로 옮겨(백업) 두면, 다음 실행 때 새 라이브러리로 시작합니다.")
        }
        self.db = db
        let library = LibraryStore(db: db)
        self.library = library
        jobs = JobQueue(library: library, settings: settings)
        locked = settings.requireUnlock
        CompletionNotifier.shared.setup()
        setupFolderWatcher()
        if let dbOpenError { self.fatalError = dbOpenError }
        PerfTest.start(app: self)   // Strix --perf-test 로 실행했을 때만 동작
        // Load the real-time caption model shortly after launch (not on low-memory Macs).
        if settings.hardwareProfile != .low {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                LiveCaptioner.prewarm(settings: settings)
            }
        }
        // Selecting a video with no subtitles prepares its first real-time lines before it is played.
        library.$selection
            .sink { [weak self] ids in
                guard let self else { return }
                LivePrefetcher.shared.selectionChanged(ids, library: self.library, settings: self.settings,
                                                       playing: self.nowPlaying != nil)
            }
            .store(in: &watchCancellables)
        library.onNewFoldersScanned = { [weak self] ids in
            guard let self, self.settings.autoTranscribeOnAddFolder else { return }
            self.jobs.enqueueTranscribe(ids)
        }
    }

    private func setupFolderWatcher() {
        refreshFolderWatcher()
        // @Published는 값이 바뀌기 직전에 알리므로, 바뀐 값을 읽도록 다음 차례에 처리
        settings.$watchedFolderPaths
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFolderWatcher() }
            .store(in: &watchCancellables)
        settings.$watchFolders
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFolderWatcher() }
            .store(in: &watchCancellables)
    }

    private func refreshFolderWatcher() {
        guard settings.watchFolders else {
            folderWatcher.stop()
            return
        }
        let paths = settings.watchedFolderPaths
        guard !paths.isEmpty else {
            folderWatcher.stop()
            return
        }
        folderWatcher.watch(paths: paths) { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                let matchedRootID = self.library.roots.first(where: { resolved.path.hasPrefix($0.path + "/") })?.id
                if matchedRootID == nil {
                    // Ensure the designated watch folder is also registered as a library root so the file appears cleanly
                    if let folder = self.settings.watchedFolderPaths.first(where: { resolved.path.hasPrefix($0 + "/") }) {
                        let fURL = URL(fileURLWithPath: folder)
                        self.db.run("INSERT OR IGNORE INTO roots(path, name, added) VALUES(?,?,?)", [folder, fURL.lastPathComponent, Date().timeIntervalSince1970])
                        self.library.reload()
                    }
                }
                let finalRootID = self.library.roots.first(where: { resolved.path.hasPrefix($0.path + "/") })?.id
                if let res = await self.library.registerSingleFile(resolved, rootID: finalRootID, selectAfter: false),
                   res.isNew,
                   self.settings.autoTranscribeNewFiles {
                    self.jobs.enqueueTranscribe([res.id])
                }
            }
        }
    }

    func unlock() {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { locked = false; return }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L("Strix 라이브러리 잠금 해제")) { ok, _ in
            DispatchQueue.main.async { if ok { self.locked = false } }
        }
    }

    func lockNow() {
        guard settings.requireUnlock else { return }
        locked = true
        folderEdit = nil
        NotificationCenter.default.post(name: .strixPauseAll, object: nil)
    }
}

extension Notification.Name {
    static let strixPauseAll = Notification.Name("strixPauseAll")
}

@main
struct StrixApp: App {
    @StateObject private var app = AppModel()

    var body: some Scene {
        // 단일 창: 창이 여러 개 열리면 재생 화면이 모든 창에 동시에 뜨고 렌더링도 두 배가 되므로 하나로 고정합니다.
        Window("Strix", id: "main") {
            RootView()
                .environmentObject(app)
                .environmentObject(app.settings)
                .environmentObject(app.library)
                .environmentObject(app.jobs)
                .frame(minWidth: 820, minHeight: 540)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    if app.settings.pauseOnDeactivate { NotificationCenter.default.post(name: .strixPauseAll, object: nil) }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    app.jobs.shutdown()
                    Task { await WhisperSession.shared.evict(); await WhisperSession.live.evict() }
                }
        }
        .defaultSize(width: 1060, height: 740)
        .commands { StrixCommands(app: app) }

        // 설정 전용 창 (⚙ 버튼 · ⌘, 로 열고 닫음). 위치·크기는 macOS가 자동으로 기억합니다.
        Window(L("Strix 설정"), id: "settings") {
            SettingsWindowView()
                .environmentObject(app)
                .environmentObject(app.settings)
                .environmentObject(app.library)
                .environmentObject(app.jobs)
        }
        .defaultSize(width: 520, height: 720)
        .windowResizability(.contentMinSize)
    }
}

/// Routes standard Edit-menu shortcuts: text fields keep normal behaviour, the library browser gets
/// video-level Select All / Copy (file URLs, Finder-compatible) / Paste (import) / Move to Trash.
@MainActor
enum EditRouter {
    static var isTextEditing: Bool {
        guard let r = NSApp.keyWindow?.firstResponder else { return false }
        return r is NSText
    }

    static func libraryActive(_ app: AppModel) -> Bool {
        guard let w = NSApp.keyWindow, let lib = app.libraryWindow, w === lib else { return false }
        // While a video plays in the main window, library shortcuts (⌘A, ⌘⌫ …) must not touch hidden selections.
        return w.attachedSheet == nil && !isTextEditing && app.nowPlaying == nil
    }

    static func forward(_ sel: Selector) { NSApp.sendAction(sel, to: nil, from: nil) }

    static func selectAll(_ app: AppModel) {
        guard libraryActive(app) else { return forward(#selector(NSResponder.selectAll(_:))) }
        app.library.selection = Set(app.library.visibleVideos().map(\.id))
    }

    static func deselectAll(_ app: AppModel) {
        guard libraryActive(app) else { return }
        app.library.selection = []
    }

    static func copy(_ app: AppModel) {
        guard libraryActive(app) else { return forward(#selector(NSText.copy(_:))) }
        let urls = app.library.selection.compactMap { app.library.video($0) }
            .map { URL(fileURLWithPath: $0.path) as NSURL }
        guard !urls.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls)
    }

    static func copyPaths(_ app: AppModel) {
        let paths = app.library.selection.compactMap { app.library.video($0)?.path }.sorted()
        guard !paths.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    static func paste(_ app: AppModel) {
        guard libraryActive(app) else { return forward(#selector(NSText.paste(_:))) }
        let urls = (NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                                     options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { NSSound.beep(); return }
        Task { await app.library.handleDroppedURLs(urls) }
    }

    static func trash(_ app: AppModel) {
        guard libraryActive(app) else { return forward(#selector(NSResponder.deleteToBeginningOfLine(_:))) }
        guard !app.library.selection.isEmpty else { NSSound.beep(); return }
        app.library.moveToTrash(app.library.selection)
    }
}

struct StrixCommands: Commands {
    let app: AppModel
    var body: some Commands {
        CommandGroup(replacing: .pasteboard) {
            Button(L("오려두기")) { EditRouter.forward(#selector(NSText.cut(_:))) }
                .keyboardShortcut("x", modifiers: .command)
            Button(L("복사")) { EditRouter.copy(app) }
                .keyboardShortcut("c", modifiers: .command)
            Button(L("영상 경로 복사")) { EditRouter.copyPaths(app) }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Button(L("붙여넣기")) { EditRouter.paste(app) }
                .keyboardShortcut("v", modifiers: .command)
            Button(L("휴지통으로 이동")) { EditRouter.trash(app) }
                .keyboardShortcut(.delete, modifiers: .command)
            Divider()
            Button(L("전체 선택")) { EditRouter.selectAll(app) }
                .keyboardShortcut("a", modifiers: .command)
            Button(L("선택 해제")) { EditRouter.deselectAll(app) }
                .keyboardShortcut("a", modifiers: [.command, .option])
        }
        CommandGroup(replacing: .appSettings) {
            Button(L("설정 열기/닫기…")) {
                let last = SettingsSectionTab(rawValue: UserDefaults.standard.string(forKey: "lastSettingsTab") ?? "") ?? .power
                app.activeSettingsTab = (app.activeSettingsTab == nil) ? last : nil
            }.keyboardShortcut(",", modifiers: [.command])
        }
        CommandGroup(after: .appInfo) {
            Divider()
            Button(L("개발자 후원하기…")) { app.showSupport = true }
        }
        CommandGroup(after: .newItem) {
            Button(L("폴더 추가…")) { app.library.promptAddRoot() }.keyboardShortcut("o", modifiers: [.command])
            Button(L("라이브러리 다시 스캔")) { app.library.scan(concurrency: app.settings.hardwareProfile.scanConcurrency) }.keyboardShortcut("r", modifiers: [.command])
        }
        CommandMenu(L("자막")) {
            Button(L("선택한 영상 자막 생성")) {
                app.jobs.enqueueTranscribe(Array(app.library.selection), translateAfter: false)
            }.keyboardShortcut("t", modifiers: [.command, .shift])
            if app.settings.enableTranslation {
                Button(L("선택한 영상 자막 생성 + 번역")) {
                    app.jobs.enqueueTranscribe(Array(app.library.selection), translateAfter: true)
                }.keyboardShortcut("t", modifiers: [.command, .option])
            }
            if app.settings.enableAdCut {
                Button(L("선택한 영상 광고 장면 자르기")) {
                    app.jobs.enqueueCutAds(Array(app.library.selection))
                }.keyboardShortcut("x", modifiers: [.command, .option, .shift])
            }
            Divider()
            Button(L("라이브러리로 돌아가기")) { app.closePlayer() }
                .keyboardShortcut("[", modifiers: .command)
            Button(L("작업 목록 보기")) { app.closePlayer(); app.library.sidebar = .jobs }.keyboardShortcut("j", modifiers: [.command])
            Button(L("대사 검색")) { app.closePlayer(); app.library.sidebar = .transcriptSearch }.keyboardShortcut("f", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            Button(L("사이드바 보기/숨기기")) {
                withAnimation(.spring(duration: 0.28, bounce: 0.06)) { app.showSidebar.toggle() }
            }.keyboardShortcut("s", modifiers: [.command, .control])
            Menu(L("사이드바 메인 항목")) { MainSidebarToggles() }
            Divider()
            Button(app.settings.blurThumbnails ? L("썸네일 흐림 끄기") : L("썸네일 흐리게 (프라이버시)")) {
                app.settings.blurThumbnails.toggle()
            }.keyboardShortcut("b", modifiers: [.command, .shift])
            Button(L("지금 잠그기")) { app.lockNow() }.keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(!app.settings.requireUnlock)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        ZStack {
            MainView()
                .blur(radius: app.locked ? 30 : 0)
                .allowsHitTesting(!app.locked)
            if app.locked {
                LockView()
            }
        }
        .sheet(isPresented: Binding(
            get: { !app.locked && !settings.hasCompletedSetup },
            set: { if !$0 { settings.hasCompletedSetup = true } }
        )) {
            SetupWizardView()
                .environmentObject(settings)
        }
        .sheet(isPresented: $app.showSupport) {
            SupportView()
                .environmentObject(settings)
        }
        .sheet(item: $app.folderEdit) { request in
            FolderEditSheet(request: request)
                .environmentObject(app)
                .environmentObject(app.library)
        }
        .alert(L("라이브러리를 열지 못했습니다"), isPresented: Binding(
            get: { app.fatalError != nil },
            set: { if !$0 { app.fatalError = nil } }
        )) {
            Button(L("Finder에서 보기")) {
                NSWorkspace.shared.activateFileViewerSelecting([AppPaths.database])
                app.fatalError = nil
            }
            Button(L("확인"), role: .cancel) { app.fatalError = nil }
        } message: {
            Text(app.fatalError ?? "")
        }
        .alert(subtitleDeleteTitle, isPresented: Binding(
            get: { app.pendingSubtitleDelete != nil },
            set: { if !$0 { app.pendingSubtitleDelete = nil } }
        )) {
            Button(L("휴지통으로 이동"), role: .destructive) {
                if let req = app.pendingSubtitleDelete { app.library.deleteSubtitles(of: req.ids, scope: req.scope) }
                app.pendingSubtitleDelete = nil
            }
            Button(L("취소"), role: .cancel) { app.pendingSubtitleDelete = nil }
        } message: {
            Text(subtitleDeleteMessage)
        }
    }
}

extension RootView {
    private var pendingDeleteList: [SubtitleFile] {
        guard let req = app.pendingSubtitleDelete else { return [] }
        return app.library.subtitlesToDelete(req.ids, scope: req.scope)
    }

    var subtitleDeleteTitle: String {
        guard let req = app.pendingSubtitleDelete else { return "" }
        let n = pendingDeleteList.count
        return req.ids.count == 1 ? L("자막 \(n)개를 삭제할까요?") : L("영상 \(req.ids.count)개의 자막 \(n)개를 삭제할까요?")
    }

    var subtitleDeleteMessage: String {
        guard let req = app.pendingSubtitleDelete else { return "" }
        let names = pendingDeleteList.prefix(6).map(\.fileName).joined(separator: "\n")
        let more = pendingDeleteList.count > 6 ? L("\n외 \(pendingDeleteList.count - 6)개") : ""
        return L("\(req.scope.title) 파일을 휴지통으로 옮깁니다. 휴지통에서 되돌릴 수 있습니다.\n\n\(names)\(more)")
    }
}

struct LockView: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.system(size: 44))
            Text(L("Strix 가 잠겨 있습니다")).font(.title2.bold())
            Button {
                app.unlock()
            } label: {
                Label(L("Touch ID 또는 암호로 잠금 해제"), systemImage: "touchid")
                    .padding(.horizontal, 8)
            }
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(40)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .onAppear { app.unlock() }
    }
}
