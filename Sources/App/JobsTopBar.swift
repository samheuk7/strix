import SwiftUI
import AppKit

// MARK: - 자막 작업 상단바
//
// 창 맨 위 툴바 가운데에 「실행 · 성능 · 자막 · 번역」 네 개의 탭을 둡니다 (모든 화면에서 표시).
// 각 탭에는 현재 상태가 요약되어 보이고, 누르면 탭 바로 아래로 목록(드롭다운 메뉴)이 내려와
// 해당 기능을 바로 선택할 수 있습니다. 세부 항목은 목록 맨 아래
// 「상세 설정 열기…」로 설정 창을 열어 조정합니다.
// 진행 상태 요약(진행·대기·실패·남은 시간)은 창 제목 아래 부제로 표시됩니다.

extension JobQueue {
    /// "진행 1 · 대기 3 · 실패 1 · 병렬 처리" 형태의 한 줄 요약 (창 부제용).
    /// 진행률·남은 시간처럼 매초 바뀌는 값은 넣지 않습니다 (창 제목 줄이 계속 다시 배치되어 느려지는 것 방지).
    var statusSummary: String {
        guard !jobs.isEmpty else { return L("대기 중인 작업 없음") }
        let running = jobs.filter { $0.state == .running || $0.state == .paused }.count
        var parts: [String] = []
        if userPaused {
            parts.append(L("일시정지됨"))
        } else if isPaused {
            parts.append(L("재생 중 일시정지"))
        } else if running > 0 {
            parts.append(L("진행 \(running)"))
        }
        if queuedCount > 0 { parts.append(L("대기 \(queuedCount)")) }
        if failedCount > 0 { parts.append(L("실패 \(failedCount)")) }
        if parts.isEmpty { parts.append(L("모든 작업 완료")) }
        if isDualLaneActive { parts.append(L("병렬 처리")) }
        if sleepAfterBatch { parts.append(L("완료 후 잠자기")) }
        return parts.joined(separator: " · ")
    }
}

/// 창 폭에 따라 상단 탭 크기를 바꿉니다 (툴바에 다 안 들어가면 macOS가 항목을 ≫ 메뉴로 숨기기 때문).
enum TopTabLayout: Equatable {
    case full      // 아이콘 + 제목 + 값
    case medium    // 아이콘 + 제목 + 값 (좁게)
    case compact   // 아이콘 + 값
    case iconOnly  // 아이콘만 (마우스를 올리면 제목·값 표시)

    var tabWidth: CGFloat {
        switch self {
        case .full: return 136
        case .medium: return 112
        case .compact: return 90
        case .iconOnly: return 42
        }
    }

    /// 탭 5개 + 설정 버튼 + 여백
    var stripWidth: CGFloat { tabWidth * 5 + 34 + 2 * 5 + 6 }

    /// 창 폭에서 왼쪽(창 버튼 · 사이드바 버튼 · 제목)과 오른쪽 여백을 빼고 들어가는 가장 큰 크기
    static func fitting(windowWidth: CGFloat) -> TopTabLayout {
        let available = windowWidth - 380
        for layout in [TopTabLayout.full, .medium, .compact] where layout.stripWidth <= available {
            return layout
        }
        return .iconOnly
    }
}

enum JobsPanelKind: String, CaseIterable, Identifiable {
    case run, power, transcribe, translate, library
    var id: String { rawValue }
}

struct JobsToolbarTabs: View {
    var layout: TopTabLayout = .full
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var library: LibraryStore
    /// 지금 목록이 펼쳐진 탭 (탭 강조 표시용)
    @State private var openMenu: JobsPanelKind?

    private var runningCount: Int { jobs.jobs.filter { $0.state == .running || $0.state == .paused }.count }

    var body: some View {
        // 작업 진행률이 바뀔 때마다 툴바(NSToolbar) 전체가 다시 배치되지 않도록,
        // 탭에 보이는 값만 담은 스냅샷이 실제로 바뀔 때만 다시 그립니다.
        ToolbarTabsStrip(snapshot: snapshot, layout: layout, isOpen: openMenu.map { [$0] } ?? [], onTap: { kind in
            openMenu = kind
            // 탭 강조가 그려진 뒤에 목록을 펼칩니다 (목록이 열려 있는 동안은 화면 갱신이 멈춤)
            DispatchQueue.main.async {
                TopTabMenus.present(kind, app: app, jobs: jobs, settings: settings, library: library) {
                    openMenu = nil
                }
            }
        }, onSettings: {
            withAnimation(.spring(duration: 0.28, bounce: 0.06)) {
                if app.activeSettingsTab != nil {
                    app.activeSettingsTab = nil
                } else {
                    let last = SettingsSectionTab(rawValue: UserDefaults.standard.string(forKey: "lastSettingsTab") ?? "") ?? .power
                    app.activeSettingsTab = last
                }
            }
        })
        .equatable()
    }

    private var snapshot: ToolbarTabsStrip.Snapshot {
        ToolbarTabsStrip.Snapshot(
            runValue: jobs.userPaused ? L("일시정지") : (runningCount > 0 ? L("진행 중") : L("대기")),
            runPaused: jobs.userPaused,
            failed: jobs.failedCount,
            powerValue: settings.activePowerMode.label + (settings.useGPU ? " + GPU" : ""),
            powerMode: settings.activePowerMode,
            presetValue: settings.preset.label,
            translateValue: translateSummary,
            translateOnDevice: settings.translationProvider.isOnDevice,
            translateEnabled: settings.enableTranslation,
            libraryValue: library.scanStatus != nil
                ? L("스캔 중 \(Int(library.scanProgress * 100))%")
                : L("영상 \(library.count(for: .all))개"),
            libraryScanning: library.scanStatus != nil,
            settingsOpen: app.activeSettingsTab != nil
        )
    }

    private var translateSummary: String {
        guard settings.enableTranslation else { return L("꺼짐") }
        let engine: String
        switch settings.translationProvider {
        case .onDevice: engine = L("온디바이스")
        case .openai: engine = L("외부 AI")
        }
        return "\(engine) · \(settings.targetLanguagesLabel)"
    }
}

/// 툴바 탭 묶음. 입력 값(스냅샷)이 같으면 SwiftUI가 다시 그리지 않습니다.
struct ToolbarTabsStrip: View, Equatable {
    struct Snapshot: Equatable {
        var runValue: String
        var runPaused: Bool
        var failed: Int
        var powerValue: String
        var powerMode: PowerMode
        var presetValue: String
        var translateValue: String
        var translateOnDevice: Bool
        var translateEnabled: Bool
        var libraryValue: String
        var libraryScanning: Bool
        var settingsOpen: Bool
    }

    let snapshot: Snapshot
    let layout: TopTabLayout
    let isOpen: Set<JobsPanelKind>
    let onTap: (JobsPanelKind) -> Void
    let onSettings: () -> Void

    static func == (l: ToolbarTabsStrip, r: ToolbarTabsStrip) -> Bool {
        l.snapshot == r.snapshot && l.layout == r.layout && l.isOpen == r.isOpen
    }

    var body: some View {
        let s = snapshot
        HStack(spacing: 2) {
            tab(.run, L("실행"), s.runValue, s.runPaused ? "pause.fill" : "play.fill", s.runPaused ? .orange : .green, badge: s.failed)
            tab(.power, L("성능"), s.powerValue, s.powerMode.symbolName, TopTabMenus.powerTint(s.powerMode))
            tab(.transcribe, L("자막"), s.presetValue, "waveform", .blue)
            tab(.translate, L("번역"), s.translateValue,
                s.translateOnDevice ? "laptopcomputer" : "sparkles",
                s.translateEnabled ? (s.translateOnDevice ? .green : .purple) : .secondary)
            tab(.library, L("라이브러리"), s.libraryValue,
                s.libraryScanning ? "arrow.triangle.2.circlepath" : "folder", .teal)
            // 설정: 팝업 없이 설정 창을 바로 열고 닫습니다
            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(s.settingsOpen ? Color.accentColor : .secondary)
                    .frame(width: 34, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(s.settingsOpen ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("설정 열기/닫기 (⌘,)"))
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.secondary.opacity(0.08)))
    }

    private func tab(_ kind: JobsPanelKind, _ title: String, _ value: String, _ icon: String, _ tint: Color, badge: Int = 0) -> some View {
        Button { onTap(kind) } label: {
            TopBarTabLabel(title: title, value: value, icon: icon, tint: tint, badge: badge,
                           isOpen: isOpen.contains(kind), layout: layout)
                .background(TabScreenFrameReporter(kind: kind))
        }
        .buttonStyle(.plain)
    }
}

/// 탭 버튼의 실제 화면 위치를 기록합니다 (목록을 그 탭 바로 아래에 펼치기 위해).
private struct TabScreenFrameReporter: NSViewRepresentable {
    let kind: JobsPanelKind
    func makeNSView(context: Context) -> ReporterView { ReporterView(kind: kind) }
    func updateNSView(_ nsView: ReporterView, context: Context) { nsView.kind = kind; nsView.report() }

    final class ReporterView: NSView {
        var kind: JobsPanelKind
        init(kind: JobsPanelKind) { self.kind = kind; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 클릭은 버튼이 받도록
        override func layout() { super.layout(); report() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); report() }
        func report() {
            guard let win = window, bounds.width > 0 else { return }
            let rect = win.convertToScreen(convert(bounds, to: nil))
            MainActor.assumeIsolated { TopTabMenus.tabFrames[kind] = rect }
        }
    }
}

// MARK: - 상단 탭 드롭다운 목록 (탭 바로 아래로 내려오는 macOS 기본 메뉴)

/// 메뉴 항목을 누르면 클로저를 실행하는 NSMenuItem.
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, icon: String? = nil, checked: Bool = false, enabled: Bool = true,
         tip: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
        isEnabled = enabled
        toolTip = tip
        if let icon { image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func fire() { handler() }
}

@MainActor
enum TopTabMenus {
    /// 각 탭 버튼의 화면 위치 (TabScreenFrameReporter가 기록). 목록을 그 탭 바로 아래에 펼칩니다.
    static var tabFrames: [JobsPanelKind: NSRect] = [:]

    /// 탭 아래로 목록을 펼칩니다. 목록이 닫히면 `done`을 부릅니다.
    static func present(_ kind: JobsPanelKind, app: AppModel, jobs: JobQueue, settings: AppSettings,
                        library: LibraryStore, done: @escaping () -> Void) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        switch kind {
        case .run: buildRun(menu, jobs: jobs, settings: settings)
        case .power: buildPower(menu, app: app, jobs: jobs, settings: settings)
        case .transcribe: buildTranscribe(menu, app: app, settings: settings)
        case .translate: buildTranslate(menu, app: app, settings: settings)
        case .library: buildLibrary(menu, library: library, settings: settings)
        }
        let anchor: NSPoint
        if let r = tabFrames[kind], r.width > 0 {
            anchor = NSPoint(x: r.minX, y: r.minY - 4)
        } else {
            anchor = NSEvent.mouseLocation
        }
        _ = menu.popUp(positioning: nil, at: anchor, in: nil)
        done()
    }

    // MARK: 공통

    private static func item(_ title: String, icon: String? = nil, checked: Bool = false, enabled: Bool = true,
                             tip: String? = nil, _ action: @escaping () -> Void) -> NSMenuItem {
        ActionMenuItem(title, icon: icon, checked: checked, enabled: enabled, tip: tip, handler: action)
    }

    private static func header(_ title: String) -> NSMenuItem {
        NSMenuItem.sectionHeader(title: title)
    }

    /// 누를 수 없는 안내 줄
    private static func info(_ text: String, icon: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        i.isEnabled = false
        if let icon { i.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        return i
    }

    private static func openSettings(_ app: AppModel, _ tab: SettingsSectionTab, title: String = L("상세 설정 열기…")) -> NSMenuItem {
        item(title, icon: "slider.horizontal.3") { app.activeSettingsTab = tab }
    }

    // MARK: ① 실행

    private static func buildRun(_ menu: NSMenu, jobs: JobQueue, settings: AppSettings) {
        let eta = jobs.totalActiveETA.map { " · " + Fmt.eta($0) } ?? ""
        menu.addItem(info(jobs.statusSummary + eta, icon: "list.bullet"))
        menu.addItem(.separator())
        menu.addItem(item(jobs.userPaused ? L("모든 작업 재개") : L("모든 작업 일시정지"),
                          icon: jobs.userPaused ? "play.fill" : "pause.fill") { jobs.userPaused.toggle() })
        menu.addItem(.separator())
        let failed = jobs.failedCount
        let queued = jobs.queuedCount
        let finished = jobs.jobs.filter { !$0.state.isActive }.count
        menu.addItem(item(L("실패한 작업 다시 시도 (\(failed))"), icon: "arrow.clockwise", enabled: failed > 0) { jobs.retryAllFailed() })
        menu.addItem(item(L("대기 작업 모두 취소 (\(queued))"), icon: "xmark.circle", enabled: queued > 0) { jobs.cancelAllQueued() })
        menu.addItem(item(L("끝난 작업 목록에서 지우기 (\(finished))"), icon: "trash", enabled: finished > 0,
                          tip: L("완료·실패·취소된 작업을 목록에서 지웁니다 (만든 자막 파일은 그대로)")) { jobs.clearFinished() })
        menu.addItem(.separator())
        menu.addItem(header(L("자동 동작")))
        menu.addItem(item(L("모든 작업이 끝나면 Mac 잠자기"), checked: jobs.sleepAfterBatch) { jobs.sleepAfterBatch.toggle() })
        menu.addItem(item(L("영상 재생 중에는 작업 일시정지"), checked: settings.pauseJobsWhilePlaying) { settings.pauseJobsWhilePlaying.toggle() })
    }

    // MARK: ② 성능

    private static func buildPower(_ menu: NSMenu, app: AppModel, jobs: JobQueue, settings: AppSettings) {
        menu.addItem(header(L("CPU 전력 모드")))
        for m in PowerMode.allCases {
            menu.addItem(item("\(m.label) — \(m.subtitle)", icon: m.symbolName,
                              checked: settings.activePowerMode == m) { settings.applyPowerMode(m) })
        }
        menu.addItem(.separator())
        menu.addItem(header(L("GPU 가속 (Metal)")))
        for g in WhisperGPUMode.allCases {
            menu.addItem(item(g.displayLabel, icon: g.usesGPU ? "cpu.fill" : "cpu",
                              checked: settings.whisperGPUMode == g, tip: g.description) { settings.whisperGPUMode = g })
        }
        menu.addItem(.separator())
        menu.addItem(header(L("동시 자막 생성")))
        let auto = JobQueue.autoWhisperConcurrency(profile: settings.hardwareProfile)
        menu.addItem(item(L("자동 (이 Mac 최대 \(auto)개)"), icon: "wand.and.stars",
                          checked: settings.whisperConcurrency == 0,
                          tip: L("사양·남은 메모리·발열에 맞춰 조절합니다")) { settings.whisperConcurrency = 0 })
        for n in 1...3 {
            menu.addItem(item(L("\(n)개"), checked: settings.whisperConcurrency == n) { settings.whisperConcurrency = n })
        }
        menu.addItem(info(L("지금 \(jobs.whisperRunningCount)개 진행 중 · 최대 \(jobs.whisperConcurrencyLimit)개")))
        if let note = jobs.concurrencyNote {
            menu.addItem(info(note, icon: "info.circle"))
        }
        menu.addItem(.separator())
        menu.addItem(openSettings(app, .power))
    }

    // MARK: ③ 자막

    private static func buildTranscribe(_ menu: NSMenu, app: AppModel, settings: AppSettings) {
        menu.addItem(header(L("자막 생성 품질 (새로 추가하는 작업부터)")))
        for p in TranscribePreset.allCases {
            menu.addItem(item("\(p.label) — \(p.description)", icon: presetIcon(p),
                              checked: settings.preset == p) { settings.preset = p })
        }
        if settings.enableTranslation {
            menu.addItem(.separator())
            menu.addItem(item(L("자막 생성 후 자동으로 번역"), checked: settings.autoTranslateAfterTranscribe) {
                settings.autoTranslateAfterTranscribe.toggle()
            })
        }
        menu.addItem(.separator())
        menu.addItem(openSettings(app, .transcribe))
    }

    // MARK: ④ 번역

    private static func buildTranslate(_ menu: NSMenu, app: AppModel, settings: AppSettings) {
        guard settings.enableTranslation else {
            menu.addItem(info(L("번역 기능이 꺼져 있습니다"), icon: "info.circle"))
            menu.addItem(openSettings(app, .addons, title: L("부가 기능에서 켜기…")))
            return
        }
        menu.addItem(header(L("번역 엔진")))
        for p in TranslationProvider.allCases {
            let locked = (p == .openai && !settings.enableCloudAI)
            menu.addItem(item(p.label + (locked ? L(" — 부가 기능에서 먼저 켜기") : ""),
                              icon: p.isOnDevice ? "laptopcomputer" : "sparkles",
                              checked: settings.translationProvider == p, enabled: !locked) {
                settings.translationProvider = p
            })
        }
        menu.addItem(.separator())
        let langs = NSMenu()
        langs.autoenablesItems = false
        for opt in languageOptions where opt.code != "auto" {
            langs.addItem(item(opt.name, checked: settings.targetLanguage == opt.code) { settings.targetLanguage = opt.code })
        }
        let langItem = NSMenuItem(title: L("번역할 언어: \(languageName(settings.targetLanguage))"), action: nil, keyEquivalent: "")
        langItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        langItem.submenu = langs
        menu.addItem(langItem)
        let extras = Array(settings.allTargetLanguages.dropFirst())
        if !extras.isEmpty {
            menu.addItem(info(L("추가 언어: ") + extras.map(languageName).joined(separator: " · ")))
        }
        menu.addItem(.separator())
        menu.addItem(openSettings(app, .translate, title: L("추가 언어 · 용어집 등 상세 설정…")))
    }

    // MARK: ⑤ 라이브러리

    private static func buildLibrary(_ menu: NSMenu, library: LibraryStore, settings: AppSettings) {
        menu.addItem(info(L("영상 \(library.count(for: .all))개 · 폴더 \(library.roots.count)개"), icon: "film.stack"))
        if let status = library.scanStatus {
            menu.addItem(info(L("스캔 중 \(Int(library.scanProgress * 100))% · \(status)"), icon: "arrow.triangle.2.circlepath"))
        }
        menu.addItem(.separator())
        menu.addItem(item(L("폴더 추가…"), icon: "folder.badge.plus") { library.promptAddRoot() })
        menu.addItem(item(library.isScanning ? L("스캔 중…") : L("모든 폴더 다시 스캔"), icon: "arrow.clockwise",
                          enabled: !library.isScanning) {
            library.scan(concurrency: settings.hardwareProfile.scanConcurrency)
        })
        menu.addItem(.separator())
        let showInfo = UserDefaults.standard.object(forKey: "showVideoInfo") as? Bool ?? true
        menu.addItem(item(L("아래쪽 영상 정보 패널 표시"), checked: showInfo) {
            UserDefaults.standard.set(!showInfo, forKey: "showVideoInfo")
        })
    }

    // MARK: 색 · 아이콘

    static func powerTint(_ mode: PowerMode) -> Color {
        switch mode {
        case .eco: return .green
        case .balancedCPU: return .blue
        case .maxCPU: return .orange
        }
    }

    private static func presetIcon(_ p: TranscribePreset) -> String {
        switch p {
        case .fast: return "hare"
        case .balanced: return "scalemass"
        case .accurate: return "scope"
        case .max: return "star"
        }
    }
}

// MARK: - 실시간 작업 진행 막대 (상단 탭 바로 아래)

/// 진행 중인 작업마다 얇은 막대를 하나씩 보여 줍니다.
/// 음성 인식과 번역이 동시에 돌면(병렬 파이프라인) 막대 두 개가 겹쳐 쌓입니다.
/// 색: 음성 인식 파랑 · 온디바이스 번역 초록 · 외부 AI 번역 보라 · 광고 자르기 주황, 일시정지 중이면 회색.
/// 막대에 마우스를 올리면 영상 이름 · 단계 · 퍼센트 · 남은 시간이 보입니다.
struct JobsLiveProgressBar: View {
    @EnvironmentObject var jobs: JobQueue

    private var active: [Job] {
        Array(jobs.jobs.filter { $0.state == .running || $0.state == .paused }.prefix(2))
    }

    var body: some View {
        let list = active
        VStack(spacing: 1) {
            ForEach(list) { job in
                LiveBarRow(job: job, paused: jobs.isPaused || job.state == .paused)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.2), value: list.map(\.id))
    }
}

private struct LiveBarRow: View {
    let job: Job
    let paused: Bool
    @State private var hovering = false

    var body: some View {
        let tint: Color = paused ? .gray : job.effectiveCategory.tintColor
        let pct = min(1, max(0, job.progress))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(tint.opacity(0.18))
                Rectangle().fill(tint)
                    .frame(width: geo.size.width * pct)
                    .animation(.linear(duration: 0.35), value: pct)
            }
        }
        .frame(height: hovering ? 6 : 3)
        .contentShape(Rectangle().inset(by: -4))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(helpText(pct))
    }

    private func helpText(_ pct: Double) -> String {
        var parts = [job.title, job.effectiveCategory.title, "\(Int(pct * 100))%"]
        if paused { parts.append(L("일시정지")) }
        if !job.message.isEmpty { parts.append(job.message) }
        if let e = job.eta { parts.append(Fmt.eta(e)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 재사용 컴포넌트

/// 상단바의 탭 버튼 모양: 아이콘 + 작은 제목 + 현재 값 + 펼침 화살표.
private struct TopBarTabLabel: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color
    let badge: Int
    let isOpen: Bool
    var layout: TopTabLayout = .full
    @State private var hovering = false

    var body: some View {
        HStack(spacing: layout == .iconOnly ? 2 : 6) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16)
            if layout != .iconOnly {
                VStack(alignment: .leading, spacing: 0) {
                    if layout != .compact {
                        Text(title)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(value)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 2)
            }
            if badge > 0 {
                Text("\(badge)")
                    .font(.caption2.bold().monospacedDigit())
                    .padding(.horizontal, layout == .iconOnly ? 3 : 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.red))
                    .foregroundStyle(.white)
            }
            if layout != .iconOnly {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
        }
        .padding(.horizontal, layout == .iconOnly ? 4 : 9)
        .padding(.vertical, 4)
        .frame(width: layout.tabWidth, height: 30)   // 모든 탭 같은 폭 (창 폭에 따라 단계별로 줄어듦)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isOpen ? tint.opacity(0.18) : (hovering ? Color.secondary.opacity(0.12) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: isOpen)
        .help("\(title): \(value)")
    }
}
