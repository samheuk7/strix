import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 도구: 외부 도구 경로·내장 구성 요소

struct ToolSettings: View {
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        Form {
            Section(L("도구 경로 (비워두면 앱 내장 → 자동 검색 순)")) {
                pathRow("ffmpeg", $settings.ffmpegPath, found: Tools.ffmpeg) { Tools.ffmpegOverride = $0 }
                pathRow(L("음성 인식 라이브러리 (선택)"), $settings.libwhisperPath, found: Tools.libwhisper) { Tools.libwhisperOverride = $0 }
                pathRow(L("음성 인식 실행 파일 (폴백)"), $settings.whisperPath, found: Tools.whisper) { Tools.whisperOverride = $0 }
                pathRow("libmpv.dylib", $settings.libmpvPath, found: PlayerFactory.mpvPath) { _ in }
                Text(L("상주 라이브러리가 있으면 청크 재로딩 없이 실행합니다. 없으면 실행 파일로 자동 폴백합니다.")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("내장 런타임 안내")) {
                Text(L("음성 인식 엔진, 영상 재생 엔진(libmpv), ffmpeg, 신경망 VAD 모델은 Strix.app 안에 함께 포장되어 별도 설치 없이 동작합니다. 큰 음성 인식 모델만 ‘음성 인식’ 탭에서 다운로드합니다."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section { DependencyStatusView() }
        }
        .formStyle(.grouped)
    }

    private func pathRow(_ name: String, _ binding: Binding<String>, found: String?, apply: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading) {
            HStack {
                TextField(name, text: binding).onSubmit { apply(binding.wrappedValue) }
                Button(L("선택…")) {
                    let p = NSOpenPanel(); p.canChooseFiles = true; p.showsHiddenFiles = true
                    if p.runModal() == .OK, let u = p.url { binding.wrappedValue = u.path; apply(u.path) }
                }
            }
            Text(found.map { L("사용 중: \($0)") } ?? L("찾지 못함")).font(.caption).foregroundStyle(found == nil ? .red : .secondary)
        }
    }
}
