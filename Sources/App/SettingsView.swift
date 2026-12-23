import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

enum SettingsSectionTab: String, CaseIterable, Identifiable {
    case power = "성능"
    case transcribe = "음성 인식"
    case translate = "번역"
    case addons = "부가 기능"
    case general = "일반"
    case tools = "도구"

    var id: String { rawValue }
    /// 화면에 보이는 이름 (rawValue는 저장값이라 번역하지 않음)
    var label: String { L(key: rawValue) }
    var icon: String {
        switch self {
        case .power: return "bolt.fill"
        case .transcribe: return "waveform"
        case .translate: return "character.bubble"
        case .addons: return "puzzlepiece.extension"
        case .general: return "gearshape"
        case .tools: return "cpu"
        }
    }
    var fullTitle: String {
        switch self {
        case .power: return L("성능 · 전력 (CPU/GPU)")
        case .transcribe: return L("음성 인식 (원문 자막 만들기)")
        case .translate: return L("번역 (다른 언어 자막 만들기)")
        case .addons: return L("부가 기능 · AI 연동 켜기/끄기")
        case .general: return L("일반 · 라이브러리 · 개인정보")
        case .tools: return L("도구 경로 · 내장 구성 요소")
        }
    }
}

/// Always-visible slim right-edge rail; clicking any feature/setting slides its drawer open or closed.
struct RightSettingsRail: View {
    @EnvironmentObject var settings: AppSettings
    @Binding var activeTab: SettingsSectionTab?

    private var visibleTabs: [SettingsSectionTab] {
        SettingsSectionTab.allCases.filter { $0 != .translate || settings.enableTranslation }
    }

    var body: some View {
        VStack(spacing: 6) {
            ForEach(visibleTabs) { item in
                let isOpen = (activeTab == item)
                Button {
                    withAnimation(.spring(duration: 0.28, bounce: 0.06)) {
                        activeTab = isOpen ? nil : item
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 15, weight: isOpen ? .semibold : .regular))
                        Text(item.label)
                            .font(.system(size: 10, weight: isOpen ? .semibold : .regular))
                    }
                    .frame(width: 48, height: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isOpen ? Color.accentColor.opacity(0.20) : Color.clear)
                    )
                    .overlay(alignment: .leading) {
                        if isOpen {
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: 3, height: 24)
                        }
                    }
                    .foregroundStyle(isOpen ? Color.accentColor : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("\(item.fullTitle) 슬라이드 열기/닫기"))
            }
            Spacer()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 5)
        .frame(width: 58)
        .background(.bar)
        .onChange(of: settings.enableTranslation) { _, enabled in
            if !enabled && activeTab == .translate { activeTab = nil }
        }
    }
}

/// 별도 설정 창 (툴바의 ⚙ 설정 버튼 또는 ⌘, 로 열기). 창 위치·크기는 macOS가 기억합니다.
struct SettingsWindowView: View {
    @EnvironmentObject var app: AppModel
    @AppStorage("lastSettingsTab") private var lastRaw = SettingsSectionTab.power.rawValue

    private var current: SettingsSectionTab {
        app.activeSettingsTab ?? SettingsSectionTab(rawValue: lastRaw) ?? .power
    }

    var body: some View {
        InlineSettingsPanel(tab: current, onSelect: { t in
            app.activeSettingsTab = t
            lastRaw = t.rawValue
        }, showsHeader: false) {
            app.activeSettingsTab = nil
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 480, idealHeight: 720)
        .onAppear {
            // 앱을 다시 켤 때 macOS가 설정 창을 복원한 경우에도 상태를 맞춥니다
            if app.activeSettingsTab == nil { app.activeSettingsTab = current }
        }
        .onDisappear {
            // 창 닫기 버튼(빨간 점)으로 닫아도 툴바 ⚙ 버튼 상태가 맞도록
            if app.activeSettingsTab != nil { app.activeSettingsTab = nil }
        }
    }
}

/// 설정 화면 본문: 맨 위 탭(성능 · 음성 인식 · 번역 · 부가 기능 · 일반 · 도구)으로 항목을 바꿉니다.
struct InlineSettingsPanel: View {
    let tab: SettingsSectionTab
    var onSelect: (SettingsSectionTab) -> Void = { _ in }
    /// 별도 창에서는 제목 줄(설정 · 닫기 버튼)을 숨깁니다 (창 제목 표시줄이 대신함)
    var showsHeader: Bool = true
    let onClose: () -> Void
    @EnvironmentObject var settings: AppSettings

    private var visibleTabs: [SettingsSectionTab] {
        SettingsSectionTab.allCases.filter { $0 != .translate || settings.enableTranslation }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
            HStack(spacing: 8) {
                Label(L("설정"), systemImage: "gearshape")
                    .font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "chevron.right.2")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .padding(5)
                        .background(Circle().fill(Color.secondary.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help(L("설정 슬라이드 닫기"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)
            }

            // 설정 항목 탭 (예전 오른쪽 세로 탭을 이 줄로 옮김)
            HStack(spacing: 2) {
                ForEach(visibleTabs) { item in
                    let selected = (item == tab)
                    Button { onSelect(item) } label: {
                        VStack(spacing: 2) {
                            Image(systemName: item.icon)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            Text(item.label)
                                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.20) : Color.clear)
                        )
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.fullTitle)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)

            Text(tab.fullTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .modifier(DrawerBody(tab: tab))
    }
}

/// 설정 본문 (선택된 탭의 설정 화면).
private struct DrawerBody: ViewModifier {
    let tab: SettingsSectionTab
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
            Group {
                switch tab {
                case .power: PowerSettings()
                case .transcribe: TranscribeSettings()
                case .translate: TranslateSettings()
                case .addons: AddOnSettings()
                case .general: GeneralSettings()
                case .tools: ToolSettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
