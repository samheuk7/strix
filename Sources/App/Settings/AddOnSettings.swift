import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 부가 기능: 광고 자르기·외부 AI 연결·범용 코덱 (+ 외부 AI 개인정보 안내)

struct AddOnSettings: View {
    @EnvironmentObject var settings: AppSettings
    @State private var hasNeuralVAD = false
    @State private var hasResident = false
    @State private var hasMPV = false
    @State private var apiKey = ""
    @State private var keySaved = false

    private static let cloudPresets: [(String, String)] = [
        ("OpenAI", "https://api.openai.com/v1"),
        (L("LM Studio (로컬)"), "http://127.0.0.1:1234/v1"),
        (L("llama.cpp server (로컬)"), "http://127.0.0.1:8080/v1"),
    ]

    var body: some View {
        Form {
            Section {
                Text(L("부가 기능 활성화 및 외부 AI 연결·인증 정보를 관리합니다. (CPU 성능 설정은 ‘성능’ 탭, 번역 세부 옵션은 ‘번역’ 탭)"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("영상 · 자막 편의 기능")) {
                addonRow(
                    title: L("광고 장면 자동 자르기"),
                    detail: L("macOS 기본 기능(AVFoundation)과 자막 분석으로 스폰서·광고 구간을 자동 감지해 잘라낸 새 영상과 동기화된 자막을 만듭니다. 원본 파일은 보존됩니다."),
                    installed: true,
                    installHint: "",
                    isOn: $settings.enableAdCut
                )
                if settings.enableAdCut {
                    Toggle(L("자막 생성 후 광고 구간 자동으로 찾기 (자르기 전에 확인)"), isOn: $settings.autoCutAdsAfterTranscribe)
                        .padding(.leading, 18)
                    if settings.enableCloudAI {
                        Toggle(L("외부 AI로 광고 구간 정밀 판별 (은근한 협찬·PPL 보조)"), isOn: $settings.useAIForAdCut)
                            .padding(.leading, 18)
                    } else {
                        Text(L("더 정밀한 광고 판별이 필요하면 아래에서 ‘외부 AI (API) 연결’을 켜세요."))
                            .font(.caption2).foregroundStyle(.secondary).padding(.leading, 18)
                    }
                }
                CodecPackSettingsRow()
                addonRow(
                    title: L("확장 영상 재생 (libmpv)"),
                    detail: L("MKV·AVI·WMV·FLV·HEVC 등 모든 형식을 변환 없이 바로 재생합니다. 꺼두면 macOS 기본 플레이어를 사용합니다. (다음 창부터 적용)"),
                    installed: hasMPV,
                    installHint: L("위의 ‘범용 코덱 다운로드’로 설치할 수 있습니다. (외부 경로 지정은 ‘도구’ 탭에서 가능)"),
                    isOn: $settings.useMPV
                )
            }
            Section(L("음성 인식 엔진 옵션")) {
                addonRow(
                    title: L("고속 상주 음성 엔진"),
                    detail: L("공유 라이브러리를 메모리에 상주시켜 청크·배치 간 재로딩 없이 실행합니다. 꺼두면 외부 실행 파일을 사용합니다."),
                    installed: hasResident,
                    installHint: L("‘도구’ 탭에서 상주 라이브러리 경로를 지정하거나 ~/lib 에 설치하세요."),
                    isOn: $settings.useResidentEngine
                )
                addonRow(
                    title: L("신경망 VAD"),
                    detail: L("별도 신경망 VAD 파일로 음악·배경 소음과 음성을 분리합니다. 꺼두면 내장 국소 적응형 VAD를 사용합니다."),
                    installed: hasNeuralVAD,
                    installHint: L("‘음성 인식’ 탭의 필수 설치팩에서 신경망 VAD(.bin)를 설치하면 활성화됩니다."),
                    isOn: $settings.useNeuralVAD
                )
            }
            Section(L("번역 · AI 연동 (선택)")) {
                addonRow(
                    title: L("자막 번역 기능 (Apple 온디바이스 기본)"),
                    detail: L("macOS 내장 온디바이스 번역으로 오프라인에서 자막을 번역하고 이중 자막(ASS)을 만듭니다. 켜면 설정에 ‘번역’ 탭이 나타납니다."),
                    installed: OnDeviceTranslationHelper.isSupportedOS,
                    installHint: "",
                    isOn: $settings.enableTranslation
                )
                addonRow(
                    title: L("외부 AI (API) 연결"),
                    detail: L("OpenAI 호환 클라우드/로컬 API 키를 등록해 번역·요약 등 AI 기능에 사용합니다. 키는 macOS 키체인에 안전하게 저장됩니다."),
                    installed: nil,
                    installHint: "",
                    isOn: $settings.enableCloudAI
                )
                if settings.enableCloudAI {
                    VStack(alignment: .leading, spacing: 6) {
                        CloudAIPrivacyNote(settings: settings)
                        HStack {
                            TextField(L("API 주소"), text: $settings.openAIBaseURL)
                            Menu(L("프리셋")) {
                                ForEach(Self.cloudPresets, id: \.1) { name, url in
                                    Button(name) { settings.openAIBaseURL = url }
                                }
                            }.fixedSize()
                        }
                        HStack {
                            SecureField(L("API 키 입력"), text: $apiKey)
                                .onSubmit { saveKey() }
                            Button(L("키 저장")) { saveKey() }
                        }
                        if keySaved {
                            Text(L("macOS 키체인에 저장되었습니다.")).font(.caption2).foregroundStyle(.green)
                        }
                    }
                    .padding(.leading, 18)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshStatus()
            apiKey = settings.openAIKey
        }
    }

    private func saveKey() {
        settings.openAIKey = apiKey
        keySaved = true
    }

    private func refreshStatus() {
        hasNeuralVAD = WhisperCatalog.bestVADModel != nil
        hasResident = Tools.libwhisper != nil
        hasMPV = PlayerFactory.mpvAvailable
    }

    private func addonRow(
        title: String,
        detail: String,
        installed: Bool?,
        installHint: String,
        isOn: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(title, isOn: isOn)
                if let installed {
                    Text(installed ? L("설치됨") : L("미설치"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill((installed ? Color.green : Color.secondary).opacity(0.18)))
                        .foregroundStyle(installed ? Color.green : Color.secondary)
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
            if isOn.wrappedValue && installed == false && !installHint.isEmpty {
                Text(installHint).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            } else if installed == nil && isOn.wrappedValue && !installHint.isEmpty {
                Text(installHint).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}


/// Tells the user, before any job runs, that external AI receives subtitle text and where it goes.
/// Strix is otherwise fully on-device, so this is the one place text can leave the Mac.
struct CloudAIPrivacyNote: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        if settings.cloudAIIsLocal {
            Label(L("이 Mac에서 도는 로컬 서버라 자막이 Mac 밖으로 나가지 않습니다."), systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Label(
                L("외부 AI를 쓰는 작업은 자막 문장을 \(settings.cloudAIHost ?? L("입력한 API 주소"))로 보냅니다. 번역은 번역할 문장을, 광고 정밀 판별은 영상의 자막 전체를 보냅니다. 오프라인으로 쓰려면 번역 엔진을 ‘Apple 온디바이스’로 두고 광고 정밀 판별은 끄세요."),
                systemImage: "exclamationmark.icloud"
            )
            .font(.caption).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
