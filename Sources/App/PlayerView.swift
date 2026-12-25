import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Plays a video inside the main window (replaces the old separate player window).
struct InlinePlayerView: View {
    let request: PlayerRequest
    let onClose: () -> Void
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Label(backTitle, systemImage: "chevron.left")
                }
                .help(L("\(backTitle)(으)로 돌아가기 (Esc 또는 ⌘[)"))
                Text(library.video(request.videoID)?.title ?? "")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.bar)
            Divider()
            if let v = library.video(request.videoID) {
                PlayerContainer(video: v, start: request.start, library: library, jobs: jobs, settings: settings, onClose: onClose)
                    .id(request.nonce)
            } else {
                ContentUnavailableView(L("영상을 찾을 수 없습니다"), systemImage: "film")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 재생 전에 보던 화면 이름 (닫으면 그 화면으로 돌아갑니다).
    private var backTitle: String {
        switch library.sidebar ?? .all {
        case .jobs: return L("자막 작업")
        case .transcriptSearch: return L("대사 검색")
        case .duplicates: return L("중복 찾기")
        default: return L("영상 목록")
        }
    }
}

struct PlayerContainer: View {
    @StateObject private var model: PlayerModel
    @EnvironmentObject var settings: AppSettings
    @State private var showPanel = false
    @State private var panelTab = 0
    @State private var controlsVisible = true
    @State private var lastMove = Date()
    /// 영상을 연 직후 잠시는 실시간 자막 언어 선택 줄을 보여 줌 (그 뒤로는 조작 막대와 함께 숨김)
    @State private var liveIntro = true
    /// 메뉴(영상 언어·자막 언어 등)가 열려 있는 동안은 조작 막대를 숨기지 않음
    @State private var menuOpen = false
    @FocusState private var focused: Bool
    let onClose: () -> Void

    init(video: Video, start: Double?, library: LibraryStore, jobs: JobQueue, settings: AppSettings, onClose: @escaping () -> Void = {}) {
        _model = StateObject(wrappedValue: PlayerModel(video: video, start: start, library: library, jobs: jobs, settings: settings))
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geo in
            let sideWidth = min(380, max(260, geo.size.width * 0.30))
            let videoWidth = max(320, geo.size.width - (showPanel ? sideWidth + 1 : 0))
            let subScale = min(1.25, max(0.60, videoWidth / 960.0))
            let scaledFontSize = settings.subtitleFontSize * subScale
            let subPadH = max(16, min(48, videoWidth * 0.04))

            HStack(spacing: 0) {
                ZStack {
                    Color.black
                    EngineView(engine: model.engine)
                    if model.screenTextOn {
                        ScreenTextOverlay(items: model.screenTexts, picture: model.screenPicture)
                            .allowsHitTesting(false)
                    }
                    SubtitleOverlay(model: model, fontSize: scaledFontSize, horizontalPadding: subPadH, style: settings.subtitleStyle)
                        .opacity(model.isShowingLive ? 0.82 : 1)
                        .padding(.bottom, controlsVisible ? (videoWidth < 640 ? 72 : 86) : 28)
                        .animation(.easeOut(duration: 0.2), value: controlsVisible)
                    if model.isShowingLive && model.showSubtitles && model.status == nil {
                        // 처음 열었을 때·멈췄을 때·마우스를 움직였을 때만 보이고, 재생 중에는 조작 막대와 함께 사라짐.
                        // 자막이 아직 따라오지 못한 동안에는 안내 문구만 남겨 둠 (자막이 곧 나온다는 걸 알 수 있게).
                        let barVisible = controlsVisible || model.paused || liveIntro
                        VStack(spacing: 6) {
                            Label(model.isRealtimeCaptioning
                                    ? (model.liveIsBehind ? L("실시간 자막 준비 중…") : L("실시간 자막"))
                                    : (model.liveIsBehind ? L("자막 만드는 중 · 이 구간은 아직 처리 전입니다") : L("자막 만드는 중 · 임시 자막")),
                                  systemImage: "text.badge.plus")
                                .font(.caption)
                            if model.isRealtimeCaptioning && barVisible { LiveLanguageBar(model: model) }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .opacity(barVisible || model.liveIsBehind ? 1 : 0)
                        .allowsHitTesting(barVisible)
                        .animation(.easeOut(duration: 0.25), value: barVisible)
                        .animation(.easeOut(duration: 0.25), value: model.liveIsBehind)
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
                    }
                    if let s = model.status {
                        Text(s).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
                    }
                    if let e = model.errorMessage {
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                            Text(e).multilineTextAlignment(.center)
                            if model.needsCodecPack {
                                CodecPackInline(onInstalled: {
                                    NotificationCenter.default.post(name: .strixOpenPlayer, object: model.video.id)
                                }, reopenLabel: L("다시 열기"))
                            }
                        }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(40)
                    }
                    if let next = model.nextVideoCandidate, let countdown = model.autoNextCountdown {
                        VStack(spacing: 10) {
                            Text(L("다음 영상 · \(countdown)초 후 자동 재생"))
                                .font(.caption.bold()).foregroundStyle(.secondary)
                            Text(next.title)
                                .font(.headline).lineLimit(2).multilineTextAlignment(.center)
                            HStack(spacing: 10) {
                                Button(L("취소")) { model.cancelAutoNext() }
                                Button(L("지금 재생")) { model.playNextNow() }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(18)
                        .frame(maxWidth: 360)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .shadow(radius: 12)
                    }
                    ControlsBar(model: model, showPanel: $showPanel, availableWidth: videoWidth)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .opacity(controlsVisible ? 1 : 0)
                        .animation(.easeOut(duration: 0.25), value: controlsVisible)
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active = phase { lastMove = Date(); controlsVisible = true; NSCursor.unhide() }
                }
                .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
                .onTapGesture { model.togglePause(); focused = true }

                if showPanel {
                    Divider()
                    SidePanel(model: model, tab: $panelTab)
                        .frame(width: sideWidth)
                }
            }
        }
        .frame(minWidth: 520, minHeight: 340)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .task {
            // 첫 몇 초는 언어를 고를 수 있게 그대로 두고, 그 뒤로는 조작 막대 규칙을 따름
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            liveIntro = false
        }
        .onDisappear { model.close() }
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            if !model.paused, !menuOpen, Date().timeIntervalSince(lastMove) > 2.5, controlsVisible {
                controlsVisible = false
                NSCursor.setHiddenUntilMouseMoves(true)
            }
            if model.paused { controlsVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in menuOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            menuOpen = false; lastMove = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: .strixPauseAll)) { _ in model.pause() }
        .onReceive(NotificationCenter.default.publisher(for: .strixLiveSubtitle)) { note in
            if let vid = note.object as? Int64, vid == model.video.id, let cue = note.userInfo?["cue"] as? Cue {
                model.addJobLiveCue(cue)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .strixLiveSubtitleEnded)) { note in
            if let vid = note.object as? Int64, vid == model.video.id { model.jobLiveEnded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .strixSubtitleReady)) { note in
            if let vid = note.object as? Int64, vid == model.video.id {
                if note.userInfo?["listOnly"] as? Bool == true {
                    model.refreshSubtitleList()
                    return
                }
                if let path = note.userInfo?["path"] as? String {
                    model.applyFinishedSubtitle(path: path)
                } else {
                    model.reloadSubtitles(selectDefault: true, useRemembered: false)
                }
                let shown = L("새 자막이 자동으로 적용되었습니다")
                model.status = shown
                Task {
                    try? await Task.sleep(nanoseconds: 2_200_000_000)
                    if model.status == shown { model.status = nil }
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDroppedSubtitle(providers)
        }
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
    }

    private func handleDroppedSubtitle(_ providers: [NSItemProvider]) -> Bool {
        let valid = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !valid.isEmpty else { return false }
        for provider in valid {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, subtitleExtensions.contains(url.pathExtension.lowercased()) else { return }
                Task { @MainActor in
                    if let sub = model.library.registerSubtitle(
                        videoID: model.video.id,
                        url: url,
                        lang: SubtitleIO.guessLanguage(fromFileName: url.lastPathComponent),
                        kind: "sidecar",
                        pickedByUser: true
                    ) {
                        model.reloadSubtitles()
                        model.primary = sub
                        let shown = L("자막 적용됨: \(url.lastPathComponent)")
                        model.status = shown
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        if model.status == shown { model.status = nil }
                    }
                }
            }
        }
        return true
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // Don't steal keys while the user is editing subtitle text in the side panel.
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView { return .ignored }
        let shift = press.modifiers.contains(.shift)
        switch press.key {
        case .escape:
            if let w = NSApp.keyWindow, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            else if showPanel { showPanel = false }
            else { onClose(); return .handled }
        case .space: model.togglePause()
        case .leftArrow: model.seek(by: shift ? -30 : -5)
        case .rightArrow: model.seek(by: shift ? 30 : 5)
        case .upArrow: model.volume = min(150, model.volume + 5)
        case .downArrow: model.volume = max(0, model.volume - 5)
        default:
            switch press.characters.lowercased() {
            case "f": NSApp.keyWindow?.toggleFullScreen(nil)
            case "b": model.addBookmark()
            case "p": model.captureSnapshot()
            case "m": model.muted.toggle()
            case "s", "c": model.showSubtitles.toggle()
            case "l": model.toggleLoopPoint()
            case "[": model.changeRate(by: -0.1)
            case "]": model.changeRate(by: 0.1)
            case "=": model.rate = 1
            case ",": model.stepFrame(false)
            case ".": model.stepFrame(true)
            case "z": model.subtitleDelay -= 0.1
            case "x": model.subtitleDelay += 0.1
            case "e": showPanel.toggle()
            case "j":  // jump to previous subtitle line
                if let i = model.currentIndex ?? PlayerModel.cueIndex(model.primaryCues, at: model.position), i > 0 { model.jump(to: model.primaryCues[i - 1]) }
            case "k":  // next subtitle line
                if let next = model.primaryCues.first(where: { $0.start > model.position - model.subtitleDelay + 0.05 }) { model.jump(to: next) }
            default:
                if let d = Int(press.characters), d >= 0, d <= 9, model.duration > 0 { model.seek(to: model.duration * Double(d) / 10) }
                else { return .ignored }
            }
        }
        lastMove = Date(); controlsVisible = true
        return .handled
    }
}

struct EngineView: NSViewRepresentable {
    let engine: PlayerEngine
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        let v = engine.view
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor),
            v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct SubtitleOverlay: View {
    @ObservedObject var model: PlayerModel
    let fontSize: Double
    var horizontalPadding: CGFloat = 40
    var style: SubtitleStyle = .outline
    var body: some View {
        VStack(spacing: 4) {
            if !model.currentText.isEmpty {
                SubtitleLine(text: model.currentText, size: fontSize, primary: true, style: style)
            }
            if !model.currentSecondary.isEmpty {
                SubtitleLine(text: model.currentSecondary, size: fontSize * 0.68, primary: false, style: style)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, horizontalPadding)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
    }
}

/// One subtitle line in the chosen style; also used for the preview in Settings.
struct SubtitleLine: View {
    let text: String
    let size: Double
    var primary: Bool = true
    var style: SubtitleStyle = .outline

    var body: some View {
        switch style {
        case .outline:
            Text(text)
                .font(.system(size: size, weight: primary ? .semibold : .regular))
                .foregroundStyle(primary ? Color.white : Color(white: 0.85))
                .shadow(color: .black, radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .black, radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .black, radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .black, radius: 0, x: -1.5, y: 1.5)
                .shadow(color: .black.opacity(0.6), radius: 6)
        case .box:
            boxed(color: primary ? .white : Color(white: 0.85), background: .black.opacity(0.72),
                  weight: primary ? .semibold : .regular)
        case .highContrast:
            boxed(color: primary ? Color(red: 1, green: 0.88, blue: 0.2) : .white, background: .black.opacity(0.92),
                  weight: primary ? .bold : .semibold)
        }
    }

    private func boxed(color: Color, background: Color, weight: Font.Weight) -> some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .padding(.horizontal, size * 0.4)
            .padding(.vertical, size * 0.12)
            .background(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous).fill(background))
    }
}

// MARK: - Controls

struct ControlsBar: View {
    @ObservedObject var model: PlayerModel
    @Binding var showPanel: Bool
    var availableWidth: CGFloat = 960

    var body: some View {
        let compact = availableWidth < 700
        let tight = availableWidth < 580
        VStack(spacing: compact ? 4 : 6) {
            SeekBar(model: model)
                .environment(\.layoutDirection, .leftToRight)   // 재생 시간은 어느 언어에서나 왼쪽에서 오른쪽으로 흐름
            HStack(spacing: compact ? 9 : 14) {
                Button { model.togglePause() } label: { Image(systemName: model.paused ? "play.fill" : "pause.fill").frame(width: 20) }
                Button { model.stopPlayback() } label: { Image(systemName: "stop.fill") }
                    .help(L("정지 (처음으로 돌아가 멈춤)"))
                    .accessibilityLabel(L("정지"))
                if !tight {
                    Button { model.restartFromBeginning() } label: { Image(systemName: "backward.end.fill") }
                        .help(L("처음부터 다시 보기"))
                        .accessibilityLabel(L("처음부터 다시 보기"))
                    Button { model.seek(by: -10) } label: { Image(systemName: "gobackward.10") }
                    Button { model.seek(by: 10) } label: { Image(systemName: "goforward.10") }
                    Button { model.jumpToEnd() } label: { Image(systemName: "forward.end.fill") }
                        .help(L("끝으로 가기"))
                        .accessibilityLabel(L("끝으로 가기"))
                }
                Text("\(Fmt.time(model.position)) / \(Fmt.time(model.duration))").monospacedDigit().font(compact ? .caption : .callout)
                Spacer()
                if model.loopA != nil {
                    Text(model.loopB == nil ? "A–" : L("A–B 반복")).font(.caption.bold()).foregroundStyle(.yellow)
                    if model.loopB != nil {
                        Button { model.exportABClip() } label: {
                            Label(L("클립 저장"), systemImage: "scissors")
                                .font(.caption.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.yellow.opacity(0.24)))
                                .foregroundStyle(.yellow)
                        }
                        .help(L("지정한 A–B 구간을 무손실 영상 클립으로 저장"))
                    }
                }
                if !tight {
                    Button { model.toggleLoopPoint() } label: { Image(systemName: "repeat") }.help(L("A-B 구간 반복 (L)"))
                    Button { model.addBookmark() } label: { Image(systemName: "bookmark") }.help(L("북마크 (B)"))
                        .accessibilityLabel(L("북마크 추가"))
                    Button { model.captureSnapshot() } label: { Image(systemName: "camera") }.help(L("현재 장면 스냅샷 저장 (P)"))
                        .accessibilityLabel(L("현재 장면 스냅샷 저장"))
                    Button { model.toggleScreenText() } label: {
                        Image(systemName: "text.viewfinder")
                            .foregroundStyle(model.screenTextOn ? Color.accentColor : Color.primary)
                    }
                    .help(model.screenTextOn ? L("화면 글자 번역 끄기") : L("화면에 나오는 글자 번역 (간판·제목·메시지 등)"))
                    .accessibilityLabel(model.screenTextOn ? L("화면 글자 번역 끄기") : L("화면 글자 번역 켜기"))
                }
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { r in
                        Button(r == model.rate ? "✓ \(r, specifier: "%.2g")x" : "\(r, specifier: "%.2g")x") { model.rate = r }
                    }
                } label: { Text("\(model.rate, specifier: "%.2g")x").font((compact ? Font.caption : Font.callout).monospacedDigit()) }
                    .menuStyle(.borderlessButton).fixedSize()
                SubtitleMenu(model: model)
                Button { model.muted.toggle() } label: { Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
                    .help(model.muted ? L("소리 켜기 (M)") : L("음소거 (M)"))
                    .accessibilityLabel(model.muted ? L("소리 켜기") : L("음소거"))
                if !compact {
                    Slider(value: $model.volume, in: 0...150).frame(width: availableWidth < 820 ? 64 : 90)
                        .accessibilityLabel(L("볼륨"))
                }
                Button { showPanel.toggle() } label: { Image(systemName: "sidebar.right") }.help(L("자막 편집 · 북마크 (E)"))
                    .accessibilityLabel(showPanel ? L("자막 편집 패널 닫기") : L("자막 편집 패널 열기"))
                Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help(L("전체화면 (F)"))
                    .accessibilityLabel(L("전체화면"))
            }
            .buttonStyle(.plain)
            .font(compact ? .body : .title3)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 10 : 16).padding(.vertical, compact ? 8 : 10)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }
}

struct SubtitleMenu: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        let files = model.subtitleFiles.filter { $0.kind != "bilingual" }
        let labels = SubtitleFile.menuLabels(files)
        Menu {
            Toggle(L("자막 표시 (S)"), isOn: $model.showSubtitles)
            Section(L("주 자막")) {
                Button(model.primary == nil ? L("✓ 없음") : L("없음")) { model.primary = nil }
                ForEach(files) { s in
                    Button((model.primary == s ? "✓ " : "") + (labels[s.id] ?? s.fileName)) { model.primary = s }
                }
            }
            Section(L("보조 자막 (아래 작게)")) {
                Button(model.secondary == nil ? L("✓ 없음") : L("없음")) { model.secondary = nil }
                ForEach(files) { s in
                    Button((model.secondary == s ? "✓ " : "") + (labels[s.id] ?? s.fileName)) { model.secondary = s }
                }
            }
            let embedded = model.tracks.filter { $0.type == "sub" }
            if !embedded.isEmpty {
                Section(L("영상 내장 자막 (mpv)")) {
                    Button(L("끄기")) { model.selectTrack(nil) }
                    ForEach(embedded) { t in Button((t.selected ? "✓ " : "") + t.label) { model.selectTrack(t) } }
                }
            }
            Section(L("실시간 자막")) {
                Toggle(L("실시간 자막"), isOn: Binding(get: { model.isRealtimeCaptioning }, set: { model.setRealtimeCaptions($0) }))
            }
            if model.isRealtimeCaptioning {
                let choice = model.liveLanguageChoice
                let heard = model.liveSpokenLanguage
                let s = model.settings
                Section(L("실시간 자막 · 보여 줄 자막")) {
                    Button((!s.liveTranslateToTarget ? "✓ " : "") + L("원어 그대로")) { model.setLiveDisplay(translate: false) }
                    Menu((s.liveTranslateToTarget ? "✓ " : "") + L("번역: \(languageName(s.liveTarget))")) {
                        ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { opt in
                            Button((s.liveTranslateToTarget && s.liveTarget == opt.code ? "✓ " : "") + opt.name) {
                                model.setLiveDisplay(translate: true, target: opt.code)
                            }
                        }
                    }
                    Button((s.liveTranslateToTarget && s.liveShowOriginal ? "✓ " : "") + L("번역 + 원어 함께 보기")) {
                        model.setLiveDisplay(translate: true, showOriginal: !(s.liveTranslateToTarget && s.liveShowOriginal))
                    }
                }
                Section(L("실시간 자막 · 영상 언어")) {
                    Button((choice == "auto" ? "✓ " : "") + L("자동") + (choice == "auto" && heard != "auto" ? " (\(languageName(heard)))" : "")) {
                        model.setLiveLanguage("auto")
                    }
                    ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { opt in
                        Button((choice == opt.code ? "✓ " : "") + opt.name) { model.setLiveLanguage(opt.code) }
                    }
                }
            }
            Toggle(L("화면에 나오는 글자 번역 (간판·제목·메시지 등)"),
                   isOn: Binding(get: { model.screenTextOn }, set: { if $0 != model.screenTextOn { model.toggleScreenText() } }))
            let audio = model.tracks.filter { $0.type == "audio" }
            if audio.count > 1 {
                Section(L("음성 트랙")) {
                    ForEach(audio) { t in Button((t.selected ? "✓ " : "") + t.label) { model.selectTrack(t) } }
                }
            }
            Section(L("싱크 \(model.subtitleDelay, specifier: "%+.1f")초  (Z / X)")) {
                Button(L("0.5초 빠르게")) { model.subtitleDelay -= 0.5 }
                Button(L("0.5초 느리게")) { model.subtitleDelay += 0.5 }
                Button(L("초기화")) { model.subtitleDelay = 0 }
            }
        } label: { Image(systemName: model.primary == nil ? "captions.bubble" : "captions.bubble.fill") }
            .menuStyle(.borderlessButton).fixedSize()
    }
}

struct SeekBar: View {
    @ObservedObject var model: PlayerModel
    @State private var dragging: Double?
    @State private var hoverX: CGFloat?
    @State private var strip: NSImage?

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let dur = max(1, model.duration)
            let pos = dragging ?? model.position
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(height: 5)
                if let a = model.loopA {
                    let b = model.loopB ?? pos
                    Rectangle().fill(.yellow.opacity(0.5)).frame(width: max(2, CGFloat((b - a) / dur) * w), height: 5)
                        .offset(x: CGFloat(a / dur) * w)
                }
                Capsule().fill(Color.accentColor).frame(width: max(0, CGFloat(pos / dur) * w), height: 5)
                ForEach(model.bookmarks) { b in
                    Rectangle().fill(.orange).frame(width: 2, height: 11).offset(x: CGFloat(b.time / dur) * w - 1)
                }
                Circle().fill(.white).frame(width: 13, height: 13).offset(x: CGFloat(pos / dur) * w - 6.5)
                if let hx = hoverX {
                    let t = Double(hx / w) * dur
                    VStack(spacing: 3) {
                        if let strip {
                            StripFrame(image: strip, index: Int(Double(Thumbnailer.stripFrames) * t / dur), count: Thumbnailer.stripFrames)
                                .frame(width: 160, height: 90).clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text(Fmt.time(t)).font(.caption.monospacedDigit()).padding(.horizontal, 5).background(.black.opacity(0.7), in: Capsule())
                    }
                    .offset(x: min(max(0, hx - 80), w - 160), y: strip == nil ? -20 : -62)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: 16)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in dragging = Double(max(0, min(w, v.location.x)) / w) * dur }
                .onEnded { v in
                    model.seek(to: Double(max(0, min(w, v.location.x)) / w) * dur)
                    dragging = nil
                })
            .onContinuousHover { p in
                if case .active(let pt) = p { hoverX = max(0, min(w, pt.x)) } else { hoverX = nil }
            }
        }
        .frame(height: 16)
        .task {
            let url = AppPaths.preview(model.video.id)
            if let u = FileManager.default.fileExists(atPath: url.path) ? url : await model.library.ensurePreview(model.video) {
                strip = await ImageCache.shared.image(at: u)
            }
        }
    }
}

// MARK: - Side panel: subtitle editor, bookmarks

struct SidePanel: View {
    @ObservedObject var model: PlayerModel
    @Binding var tab: Int
    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text(L("자막")).tag(0)
                Text(L("북마크 \(model.bookmarks.count)")).tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().padding(8)
            Divider()
            if tab == 0 { SubtitleEditor(model: model) } else { BookmarkPanel(model: model) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct SubtitleEditor: View {
    @ObservedObject var model: PlayerModel
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @State private var filter = ""
    @State private var follow = true

    var body: some View {
        VStack(spacing: 0) {
            if model.primary == nil {
                VStack(spacing: 12) {
                    Text(L("자막이 없습니다")).foregroundStyle(.secondary)
                    Button { jobs.enqueueTranscribe([model.video.id], translateAfter: false) } label: { Label(L("AI 자막 생성"), systemImage: "waveform") }
                    Button { jobs.enqueueTranscribe([model.video.id], translateAfter: true) } label: { Label(L("생성 + \(settings.targetLanguagesLabel) 번역"), systemImage: "character.bubble") }
                    Text(L("생성이 끝나면 열려 있는 플레이어에 자막이 자동으로 적용됩니다.")).font(.caption).foregroundStyle(.secondary)
                    Button(L("자막 목록 새로고침")) { model.reloadSubtitles(selectDefault: true) }.buttonStyle(.link)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    TextField(L("자막 내 검색"), text: $filter).textFieldStyle(.roundedBorder)
                    Toggle(L("따라가기"), isOn: $follow).toggleStyle(.checkbox).font(.caption)
                }.padding(8)
                ScrollViewReader { proxy in
                    List {
                        ForEach($model.primaryCues) { $cue in
                            if filter.isEmpty || cue.text.localizedCaseInsensitiveContains(filter) {
                                CueRow(cue: $cue, active: model.currentIndex.map { model.primaryCues.indices.contains($0) && model.primaryCues[$0].id == cue.id } ?? false,
                                       secondary: secondaryText(for: cue),
                                       onJump: { model.jump(to: cue) },
                                       onSync: { model.syncSelectedCue(cue) },
                                       onEdit: { model.noteEdit(cue.id.uuidString) })
                                    .id(cue.id)
                                    .contextMenu {
                                        if settings.enableTranslation {
                                            Button(L("이 줄만 다시 번역")) { model.retranslateCue(cueID: cue.id) }
                                        }
                                        Button(L("다음 줄과 합치기")) { model.mergeWithNext(cueID: cue.id) }
                                        Button(L("현재 시점에서 줄 나누기")) { model.splitCue(cueID: cue.id) }
                                        Divider()
                                        Button(L("이 줄 삭제"), role: .destructive) { model.deleteCue(cueID: cue.id) }
                                    }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .onChange(of: model.currentIndex) { _, i in
                        guard follow, filter.isEmpty, let i, i < model.primaryCues.count else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(model.primaryCues[i].id, anchor: .center) }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L("싱크 \(model.subtitleDelay, specifier: "%+.2f")초")).monospacedDigit().font(.caption)
                        Stepper("", value: $model.subtitleDelay, step: 0.1).labelsHidden()
                        Button(L("확정")) { model.applyDelay() }.disabled(model.subtitleDelay == 0)
                            .help(L("현재 싱크 보정을 자막 파일 시간에 반영"))
                        Spacer()
                        Button { model.undoEdit() } label: { Image(systemName: "arrow.uturn.backward") }
                            .help(L("실행 취소")).accessibilityLabel(L("실행 취소")).disabled(!model.canUndoEdit)
                        Button { model.restoreOriginal() } label: { Image(systemName: "clock.arrow.circlepath") }
                            .help(L("원본으로 되돌리기")).accessibilityLabel(L("원본으로 되돌리기")).disabled(!model.canRestoreOriginal)
                        Button(L("저장")) { model.saveCues() }.keyboardShortcut("s", modifiers: .command)
                            .disabled(!model.cuesDirty)
                    }
                    HStack {
                        if let p = model.primary, p.kind != "translated" {
                            Button { jobs.enqueueTranslate(p) } label: { Label(L("번역"), systemImage: "character.bubble") }
                        }
                        Menu(L("내보내기")) {
                            ForEach(SubtitleFormat.allCases) { f in
                                Button(f.label) { model.export(format: f, bilingual: false) }
                            }
                            if model.secondary != nil {
                                Divider()
                                ForEach(SubtitleFormat.allCases) { f in
                                    Button(L("이중 자막 \(f.label)")) { model.export(format: f, bilingual: true) }
                                }
                            }
                        }.fixedSize()
                        Spacer()
                        Button { model.reloadSubtitles() } label: { Image(systemName: "arrow.clockwise") }.help(L("자막 목록 새로고침"))
                            .accessibilityLabel(L("자막 목록 새로고침"))
                    }
                    Text(L("시간을 누르면 이동 · ⌥클릭하면 그 줄을 지금 시점에 맞춤 · J/K 이전/다음 대사")).font(.caption2).foregroundStyle(.secondary)
                }
                .padding(8)
            }
        }
    }

    private func secondaryText(for cue: Cue) -> String? {
        guard !model.secondaryCues.isEmpty, let i = PlayerModel.cueIndex(model.secondaryCues, at: cue.start + 0.05) else { return nil }
        return model.secondaryCues[i].text
    }
}

struct CueRow: View {
    @Binding var cue: Cue
    let active: Bool
    let secondary: String?
    let onJump: () -> Void
    let onSync: () -> Void
    let onEdit: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button {
                if NSEvent.modifierFlags.contains(.option) { onSync() } else { onJump() }
            } label: {
                Text(Fmt.time(cue.start)).font(.caption.monospacedDigit())
                    .foregroundStyle(active ? Color.white : Color.accentColor)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(active ? Color.accentColor : .clear))
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                TextField("", text: $cue.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.callout.weight(active ? .semibold : .regular))
                    .onChange(of: cue.text) { _, _ in onEdit() }
                if let secondary {
                    Text(secondary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .listRowBackground(active ? Color.accentColor.opacity(0.12) : Color.clear)
    }
}

struct BookmarkPanel: View {
    @ObservedObject var model: PlayerModel
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        VStack(spacing: 0) {
            if model.bookmarks.isEmpty {
                VStack(spacing: 8) {
                    Text(L("북마크가 없습니다")).foregroundStyle(.secondary)
                    Text(L("재생 중 B 키를 누르면 현재 장면이 썸네일과 함께 저장됩니다.")).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            } else {
                List(model.bookmarks) { b in
                    HStack {
                        AsyncThumb(url: AppPaths.bookmarkThumb(b.id)).frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 4))
                            .blur(radius: settings.blurThumbnails ? 8 : 0)
                        VStack(alignment: .leading) {
                            Text(Fmt.time(b.time)).font(.callout.monospacedDigit().bold())
                            if !b.title.isEmpty { Text(b.title).font(.caption) }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { model.seek(to: b.time) }
                    .contextMenu { Button(L("삭제"), role: .destructive) { model.deleteBookmark(b) } }
                }
                .listStyle(.plain)
            }
            Divider()
            FlowLayout(spacing: 6) {
                Button { model.addBookmark() } label: { Label(L("현재 장면 북마크"), systemImage: "bookmark") }
                Button(L("현재 장면을 썸네일로")) { model.setCoverHere() }
                Button { model.generateSummaryAndChapters() } label: {
                    Label(model.isSummarizing ? L("AI 분석 중…") : L("AI 요약·챕터"), systemImage: "sparkles")
                }
                .disabled(model.isSummarizing || (model.primaryCues.isEmpty && model.secondaryCues.isEmpty))
                .help(L("자막을 AI로 분석해 3줄 요약과 챕터 북마크를 자동 생성합니다"))
            }.padding(8)
        }
    }
}

/// Two pickers on the player for real-time captions: the language spoken in the video (pick it to avoid
/// mix-ups) and the language to show captions in (the original, or a translation).
struct LiveLanguageBar: View {
    @ObservedObject var model: PlayerModel

    /// Real-time translation uses on-device TranslationSession(installedSource:target:), macOS 26+.
    static var liveTranslationSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    var body: some View {
        let s = model.settings
        let choice = model.liveLanguageChoice
        let heard = model.liveSpokenLanguage
        HStack(spacing: 6) {
            Menu {
                Button((choice == "auto" ? "✓ " : "") + L("자동 감지")) { model.setLiveLanguage("auto") }
                Divider()
                ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { opt in
                    Button((choice == opt.code ? "✓ " : "") + opt.name) { model.setLiveLanguage(opt.code) }
                }
            } label: {
                Text(L("영상 언어: ") + (choice == "auto"
                    ? (heard == "auto" ? L("자동") : L("자동 (\(languageName(heard)))"))
                    : languageName(choice)))
            }
            .help(L("영상에서 말하는 언어. 잘못 알아들으면 여기서 고르세요 (이 영상은 계속 기억합니다)"))
            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
            Menu {
                Button((!s.liveTranslateToTarget ? "✓ " : "") + L("원어 그대로")) { model.setLiveDisplay(translate: false) }
                Divider()
                if !LiveLanguageBar.liveTranslationSupported {
                    Text(L("실시간 번역은 macOS 26 이상에서 됩니다 (지금은 원어로 보여 줍니다)"))
                }
                ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { opt in
                    Button((s.liveTranslateToTarget && s.liveTarget == opt.code ? "✓ " : "") + L("\(opt.name) 번역")) {
                        model.setLiveDisplay(translate: true, target: opt.code)
                    }
                    .disabled(!LiveLanguageBar.liveTranslationSupported)
                }
                Divider()
                Button((s.liveTranslateToTarget && s.liveShowOriginal ? "✓ " : "") + L("번역 아래에 원어도 보기")) {
                    model.setLiveDisplay(translate: true, showOriginal: !(s.liveTranslateToTarget && s.liveShowOriginal))
                }
            } label: {
                Text(L("자막: ") + (s.liveTranslateToTarget && Self.liveTranslationSupported
                    ? (s.liveShowOriginal ? L("\(languageName(s.liveTarget)) + 원어") : languageName(s.liveTarget))
                    : L("원어")))
            }
            .help(L("자막을 보여 줄 언어"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.caption)
    }
}

/// Translations of text found in the picture, each laid over the spot where the original text is.
struct ScreenTextOverlay: View {
    let items: [ScreenTextItem]
    /// Shape of the picture, to find where it sits inside the view (letterboxing).
    let picture: CGSize

    var body: some View {
        GeometryReader { geo in
            let frame = ScreenTextPlacement.pictureRect(in: geo.size, video: picture)
            ScreenTextLayout(boxes: items.map { ScreenTextPlacement.box($0.rect, in: frame) }, picture: frame) {
                ForEach(items) { item in
                    Text(item.translated)
                        .font(.system(size: ScreenTextPlacement.fontSize(for: ScreenTextPlacement.box(item.rect, in: frame)),
                                      weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        // Fills the whole spot of the original text, with the translation in the middle.
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                        .help(item.original)
                        .accessibilityLabel(L("화면 글자 \(item.original), 번역 \(item.translated)"))
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)   // 화면 좌표는 언어와 관계없이 왼쪽 위 기준
    }
}

/// Puts each label over its box; labels longer than the picture wrap.
private struct ScreenTextLayout: Layout {
    let boxes: [CGRect]
    let picture: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (label, box) in zip(subviews, boxes) {
            var size = label.sizeThatFits(.unspecified)
            if size.width > picture.width {
                size = label.sizeThatFits(ProposedViewSize(width: picture.width, height: nil))
            }
            let f = ScreenTextPlacement.frame(for: box, label: size, in: picture)
            label.place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), anchor: .topLeading,
                        proposal: ProposedViewSize(width: f.width, height: f.height))
        }
    }
}
