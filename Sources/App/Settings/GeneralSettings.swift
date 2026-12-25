import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 일반: 라이브러리·감시 폴더·개인정보·후원

struct GeneralSettings: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var settings: AppSettings
    @State private var showSetup = false
    @State private var showSupport = false
    @State private var showBackups = false
    var body: some View {
        Form {
            Section(L("프라이버시")) {
                Toggle(L("실행할 때 Touch ID / 암호로 잠금"), isOn: $settings.requireUnlock)
                Toggle(L("썸네일 흐리게 (마우스를 올리면 보임)  ⇧⌘B"), isOn: $settings.blurThumbnails)
                Toggle(L("다른 앱으로 전환하면 재생 일시정지"), isOn: $settings.pauseOnDeactivate)
            }
            Section(L("폴더 추가")) {
                Toggle(L("폴더를 추가하면 자막 없는 영상의 자막 자동 생성"), isOn: $settings.autoTranscribeOnAddFolder)
                Text(settings.enableTranslation && settings.autoTranslateAfterTranscribe
                     ? L("스캔이 끝나면 자막이 없는 영상만 작업 목록에 넣고, 음성 인식 후 \(settings.targetLanguagesLabel) 번역까지 진행합니다.")
                     : L("스캔이 끝나면 자막이 없는 영상만 작업 목록에 넣습니다. 번역까지 하려면 ‘음성 인식’ 탭에서 ‘음성 인식이 끝나면 자동으로 번역’을 켜세요."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("라이브러리 · 지정 폴더 자동 감시")) {
                Toggle(L("지정 폴더 실시간 자동 감시 (새 영상 자동 등록)"), isOn: $settings.watchFolders)
                if settings.watchFolders {
                    VStack(alignment: .leading, spacing: 6) {
                        if settings.watchedFolderPaths.isEmpty {
                            Text(L("감시할 폴더가 지정되지 않았습니다. 아래에서 폴더를 추가하면 해당 폴더에 들어오는 새 영상만 실시간으로 자동 등록합니다."))
                                .font(.caption2).foregroundStyle(.secondary)
                        } else {
                            ForEach(settings.watchedFolderPaths, id: \.self) { path in
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.badge.gearshape").foregroundStyle(Color.accentColor)
                                    Text(path).font(.caption).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Button(role: .destructive) {
                                        settings.removeWatchedFolder(path)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L("자동 감시 목록에서 제거"))
                                    .accessibilityLabel(L("자동 감시 목록에서 제거"))
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            Button {
                                let p = NSOpenPanel()
                                p.canChooseDirectories = true
                                p.canChooseFiles = false
                                p.allowsMultipleSelection = true
                                p.prompt = L("감시 폴더 추가")
                                p.message = L("실시간으로 새 영상을 감시할 폴더를 선택하세요.")
                                if p.runModal() == .OK {
                                    p.urls.forEach { settings.addWatchedFolder($0) }
                                }
                            } label: {
                                Label(L("감시 폴더 추가…"), systemImage: "folder.badge.plus")
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                    }
                    .padding(.leading, 18)
                    Toggle(L("지정 폴더에 새 영상 감지 시 자동으로 자막 생성 큐에 추가"), isOn: $settings.autoTranscribeNewFiles)
                        .padding(.leading, 18)
                }
                Toggle(L("썸네일에 마우스를 올리면 장면 미리보기"), isOn: $settings.hoverPreview)
            }
            Section(L("플레이어 · 알림")) {
                Toggle(L("시리즈 연속 재생 (영상 종료 시 같은 폴더 다음 영상 자동 재생)"), isOn: $settings.autoPlayNext)
                Toggle(L("실시간 자막을 \(languageName(settings.liveTarget))로 번역해서 보기 (Apple 기기 내 번역 · macOS 26 이상)"), isOn: $settings.liveTranslateToTarget)
                Toggle(L("자막 생성 · 번역 완료 시 macOS 알림 표시 (클릭해 바로 재생)"), isOn: $settings.notifyOnJobComplete)
                Slider(value: $settings.subtitleFontSize, in: 16...56, step: 1) { Text(L("자막 글자 크기 \(Int(settings.subtitleFontSize))")) }
                Picker(L("자막 모양"), selection: $settings.subtitleStyle) {
                    ForEach(SubtitleStyle.allCases) { Text($0.label).tag($0) }
                }
                SubtitleLine(text: L("[음악] 자막은 이렇게 보입니다"), size: min(settings.subtitleFontSize, 28), style: settings.subtitleStyle)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(LinearGradient(colors: [Color(white: 0.85), Color(white: 0.25)], startPoint: .leading, endPoint: .trailing))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(L("자막 미리보기"))
            }
            Section(L("후원")) {
                TextField(L("GitHub Sponsors 주소"), text: $settings.sponsorGitHubURL)
                TextField(L("Buy Me a Coffee 주소"), text: $settings.sponsorCoffeeURL)
                Button { showSupport = true } label: { Label(L("후원 화면 열기…"), systemImage: "heart.fill") }
            }
            Section(L("데이터 · 초기 설정")) {
                LabeledContent(L("라이브러리 위치"), value: AppPaths.support.path)
                HStack {
                    Button(L("백업에서 되돌리기…")) { showBackups = true }
                    Text(L("하루에 한 번, 그리고 라이브러리 형식을 바꾸기 전에 자동으로 백업합니다."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(L("Finder에서 열기")) { NSWorkspace.shared.open(AppPaths.support) }
                    Button(L("작업 캐시 비우기")) {
                        try? FileManager.default.removeItem(at: AppPaths.work)
                        try? FileManager.default.removeItem(at: AppPaths.sub("compat"))
                    }.help(L("중단된 자막 작업의 이어하기 데이터와 호환 모드 변환 파일을 지웁니다"))
                }
                Toggle(L("하루에 한 번 새 버전 확인 (GitHub)"), isOn: $settings.checkForUpdates)
                Button(L("초기 사양·기능 마법사 다시 열기…")) { showSetup = true }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showSetup) {
            SetupWizardView().environmentObject(settings)
        }
        .sheet(isPresented: $showBackups) {
            BackupRestoreSheet().environmentObject(app)
        }
        .sheet(isPresented: $showSupport) {
            SupportView().environmentObject(settings)
        }
    }
}
