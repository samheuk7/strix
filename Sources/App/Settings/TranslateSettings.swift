import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 번역: 번역 엔진·멀티 자막 (+ 온디바이스 언어팩 상태)

struct TranslateSettings: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var settings: AppSettings
    @State private var models: [ChatModelInfo] = []
    @State private var error: String?
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Section(L("번역 엔진 선택")) {
                Picker(L("엔진"), selection: $settings.translationProvider) {
                    ForEach(TranslationProvider.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: settings.translationProvider) { _, _ in Task { await refresh() } }

                if settings.translationProvider == .onDevice {
                    #if canImport(Translation)
                    if #available(macOS 15.0, *) {
                        OnDeviceTranslationStatusView(targetLanguage: settings.targetLanguage)
                    } else {
                        Text(L("온디바이스 번역은 macOS 15 이상에서 지원됩니다."))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    #else
                    Text(L("이 빌드에는 온디바이스 번역 프레임워크가 포함되어 있지 않습니다."))
                        .font(.caption).foregroundStyle(.orange)
                    #endif
                } else if settings.translationProvider == .openai {
                    if !settings.enableCloudAI {
                        HStack(spacing: 8) {
                            Text(L("외부 AI API 연동이 꺼져 있습니다."))
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button(L("‘부가 기능’ 탭에서 연결 설정")) { app.activeSettingsTab = .addons }
                                .controlSize(.small)
                        }
                    } else {
                        HStack {
                            Text(L("연결 주소: \(settings.openAIBaseURL)"))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(L("주소·키 변경")) { app.activeSettingsTab = .addons }
                                .buttonStyle(.link).font(.caption2)
                        }
                        modelPicker(selection: $settings.openAIModel)
                        CloudAIPrivacyNote(settings: settings)
                        Text(L("OpenAI 서버를 쓰면 사용량만큼 요금이 부과되며, 로컬 호환 서버(LM Studio 등)는 오프라인으로 동작합니다."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
                HStack {
                    Button(testing ? L("테스트 중…") : L("번역 테스트")) { Task { await test() } }
                        .disabled(
                            testing
                            || settings.translationModel.isEmpty
                            || (settings.translationProvider == .openai && !settings.enableCloudAI)
                        )
                    if let testResult { Text(testResult).font(.caption).textSelection(.enabled) }
                }
            }
            Section(L("번역 방식")) {
                Picker(L("번역할 언어 (기본)"), selection: $settings.targetLanguage) {
                    ForEach(languageOptions.filter { $0.code != "auto" }, id: \.code) { Text($0.name).tag($0.code) }
                }
                DisclosureGroup(L("멀티 자막 · 추가 번역 언어 (\(settings.extraTargetLanguages.filter { $0 != settings.targetLanguage }.count)개)")) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 4) {
                        ForEach(languageOptions.filter { $0.code != "auto" && $0.code != settings.targetLanguage }, id: \.code) { opt in
                            Toggle(opt.name, isOn: Binding(
                                get: { settings.extraTargetLanguages.contains(opt.code) },
                                set: { on in
                                    if on { if !settings.extraTargetLanguages.contains(opt.code) { settings.extraTargetLanguages.append(opt.code) } }
                                    else { settings.extraTargetLanguages.removeAll { $0 == opt.code } }
                                }
                            ))
                            .toggleStyle(.checkbox)
                        }
                    }
                    .padding(.vertical, 4)
                    if !settings.extraTargetLanguages.isEmpty {
                        HStack {
                            Text(L("한 번의 작업으로 \(settings.allTargetLanguages.map(languageName).joined(separator: " · ")) 자막을 만듭니다 (영상이름.언어.srt). 이 Mac에서는 최대 \(settings.multiTranslateConcurrency)개 언어를 동시에 번역합니다."))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(L("모두 해제")) { settings.extraTargetLanguages = [] }.controlSize(.small)
                        }
                        if settings.translationProvider == .onDevice {
                            Text(L("각 언어의 온디바이스 언어팩이 설치되어 있어야 합니다. 설치되지 않은 언어는 건너뛰고 나머지 언어만 저장합니다."))
                                .font(.caption2).foregroundStyle(.orange)
                        }
                    }
                }
                TextField(L("문체"), text: $settings.translationStyle)
                Stepper(L("한 번에 보낼 줄 수: \(settings.translateBatchSize)"), value: $settings.translateBatchSize, in: 4...60)
                Text(L("앞 6줄의 원문·번역을 문맥으로 함께 보내 말투와 호칭이 영상 전체에서 일관되게 유지됩니다. 클라우드 API는 30줄 이상으로 올리면 더 빠릅니다."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(L("이중 자막(번역 + 원문) ASS 파일도 만들기"), isOn: $settings.makeBilingual)
            }
            Section(L("용어집 (한 줄에 하나: 원문 = 번역)")) {
                TextEditor(text: $settings.glossary)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 90)
                Text(L("예) 田中 = 다나카\n인물 이름이나 작품 고유 용어를 넣으면 번역이 흔들리지 않습니다.")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.enableCloudAI) { _, _ in Task { await refresh() } }
        .task {
            await refresh()
        }
    }

    @ViewBuilder private func modelPicker(selection: Binding<String>) -> some View {
        HStack {
            if models.isEmpty {
                TextField(L("모델 이름 (예: gpt-4o-mini)"), text: selection)
            } else {
                Picker(L("모델"), selection: selection) {
                    Text(L("선택하세요")).tag("")
                    ForEach(models) { m in Text(m.size > 0 ? "\(m.name)  (\(Fmt.bytes(m.size)))" : m.name).tag(m.name) }
                    if !selection.wrappedValue.isEmpty && !models.contains(where: { $0.name == selection.wrappedValue }) {
                        Text(selection.wrappedValue).tag(selection.wrappedValue)
                    }
                }
            }
            Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }.help(L("모델 목록 새로고침"))
                .accessibilityLabel(L("모델 목록 새로고침"))
        }
    }

    private func refresh() async {
        if settings.translationProvider == .onDevice {
            models = []
            error = nil
            return
        }
        if settings.translationProvider == .openai && !settings.enableCloudAI {
            models = []
            error = nil
            return
        }
        do {
            let list = try await settings.translateOptions(source: "auto").makeClient().modelNames()
            // OpenAI returns embeddings/audio/image models too — keep chat-capable ones near the top.
            if settings.translationProvider == .openai {
                let skip = ["embedding", "whisper", "tts", "dall-e", "image", "moderation", "audio", "realtime", "transcribe", "search"]
                models = list.filter { m in !skip.contains { m.name.lowercased().contains($0) } }
            } else {
                models = list
            }
            error = models.isEmpty ? L("사용 가능한 모델이 없습니다.") : nil
        } catch {
            models = []
            self.error = error.localizedDescription
        }
    }

    private func test() async {
        testing = true; defer { testing = false }
        let samples: [Cue] = settings.targetLanguage == "ja"
            ? [Cue(start: 0, end: 2, text: "잠깐만, 어디 가고 있어?"),
               Cue(start: 2, end: 4, text: "I will be right back, don't worry.")]
            : [Cue(start: 0, end: 2, text: "ちょっと待って、どこに行くの？"),
               Cue(start: 2, end: 4, text: "I will be right back, don't worry.")]
        let tr = SubtitleTranslator(options: settings.translateOptions(source: "auto", batchSize: 4), sourceKey: "test-\(UUID())")
        let start = Date()
        do {
            let out = try await tr.translate(samples) { _, _ in }
            testResult = out.compactMap(\.translation).joined(separator: " / ") + String(format: L("  (%.1f초)"), Date().timeIntervalSince(start))
        } catch {
            testResult = error.localizedDescription
        }
    }
}

#if canImport(Translation)
@available(macOS 15.0, *)
private struct OnDeviceTranslationStatusView: View {
    let targetLanguage: String
    @State private var packs: [OnDevicePackInfo] = []
    @State private var showAllPacks = false
    @State private var installConfig: TranslationSession.Configuration?
    @State private var installMessage: String?

    private var installedCount: Int { packs.filter { $0.status == .installed }.count }

    private var visiblePacks: [OnDevicePackInfo] {
        if showAllPacks { return packs }
        return Array(packs.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("Mac에 설치된 Apple 온디바이스 다국어 언어팩을 자동 인식해 오프라인으로 번역합니다 (다국어 혼용 자막 자동 분기 지원)."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !packs.isEmpty {
                    Text(L("\(installedCount)/\(packs.count)개 설치됨"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill((installedCount > 0 ? Color.green : Color.orange).opacity(0.18)))
                        .foregroundStyle(installedCount > 0 ? .green : .orange)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(visiblePacks) { item in
                    HStack(spacing: 8) {
                        Text("\(item.name) → \(languageName(targetLanguage))")
                            .font(.caption)
                        Spacer()
                        switch item.status {
                        case .installed:
                            Text(L("설치됨"))
                                .font(.caption2.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                                .foregroundStyle(.green)
                        case .downloadable:
                            Button(L("언어팩 설치…")) {
                                requestInstall(sourceCode: item.code)
                            }
                            .controlSize(.small)
                        case .unsupported, .osUnsupported:
                            Text(L("미지원"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if packs.count > 6 {
                    Button(showAllPacks ? L("접기") : L("전체 \(packs.count)개 언어팩 보기…")) {
                        showAllPacks.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .padding(.top, 2)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))

            if let installMessage {
                Text(installMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: targetLanguage) {
            await refreshStatuses()
        }
        .translationTask(installConfig) { session in
            do {
                try await session.prepareTranslation()
                await MainActor.run {
                    installMessage = L("언어팩 설치가 완료되었습니다.")
                    installConfig = nil
                }
            } catch {
                await MainActor.run {
                    installMessage = L("언어팩 설치가 취소되었거나 실패했습니다: \(error.localizedDescription)")
                    installConfig = nil
                }
            }
            await refreshStatuses()
        }
    }

    private func requestInstall(sourceCode: String) {
        let src = OnDeviceTranslationHelper.localeLanguage(for: sourceCode)
        let tgt = OnDeviceTranslationHelper.localeLanguage(for: targetLanguage)
        installMessage = L("\(languageName(sourceCode)) → \(languageName(targetLanguage)) 언어팩 설치 창을 여는 중…")
        installConfig = TranslationSession.Configuration(source: src, target: tgt)
    }

    private func refreshStatuses() async {
        let next = await OnDeviceTranslationHelper.allPackStatuses(to: targetLanguage)
        await MainActor.run { packs = next }
    }
}
#endif
