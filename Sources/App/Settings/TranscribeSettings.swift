import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 음성 인식: 모델·설치팩·자막 생성 옵션

struct TranscribeSettings: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var modelManager = WhisperModelManager.shared
    @State private var selectedOptionalFiles: Set<String> = []

    var body: some View {
        Form {
            Section(L("품질 / 언어")) {
                Picker(L("프리셋"), selection: $settings.preset) {
                    ForEach(TranscribePreset.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
                Text(settings.preset.description).font(.caption).foregroundStyle(.secondary)
                Picker(L("원본 언어"), selection: $settings.sourceLanguage) {
                    ForEach(languageOptions, id: \.code) { Text($0.name).tag($0.code) }
                }
                Text(L("‘자동 감지’여도 발화 구간 3곳을 먼저 판별해 언어에 가장 잘 맞는 설정을 자동으로 고릅니다. (CPU/GPU 성능 설정은 ‘성능’ 탭)"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("정확도 · 자막 레이아웃")) {
                Toggle(L("음성 구간 감지(VAD) — 무음·배경 구간을 제외하고 말소리만 인식"), isOn: $settings.useSmartVAD)
                Toggle(L("환각 문구 자동 제거 (no_speech 확률 + 반복 압축 + 어휘 필터)"), isOn: $settings.filterHallucinations)
                Toggle(L("SDH 자막도 함께 만들기 (음악·웃음·박수를 [음악]처럼 표기)"), isOn: $settings.soundEventTags)
                Text(L("켜면 한 번 인식해서 대사만 있는 '영상.ko.srt'와 소리 표기가 들어간 '영상.ko.sdh.srt'를 함께 저장하고, 재생할 때는 SDH 자막을 먼저 고릅니다. 새로 만드는 자막부터 적용되며, 소리가 없는 구간에 잘못된 표기가 조금 늘 수 있습니다."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(L("작은 대사 보정 (속삭임·원거리 녹음용 다이나믹 음량 정규화)"), isOn: $settings.dialogueBoost)
                Stepper(L("자막 줄 길이: \(settings.lineLength == 0 ? L("언어별 자동") : L("\(settings.lineLength)자"))"), value: $settings.lineLength, in: 0...60, step: 2)
                Stepper(L("오디오 트랙 번호: \(settings.audioTrack)"), value: $settings.audioTrack, in: 0...8)
                TextField(L("힌트 문장 (인물 이름, 전문용어 등)"), text: $settings.initialPrompt, axis: .vertical)
                    .lineLimit(2...4)
                Text(L("모든 디코딩 창에 힌트가 유지됩니다.")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("저장 · 후처리")) {
                if settings.enableTranslation {
                    Toggle(L("음성 인식이 끝나면 자동으로 번역"), isOn: $settings.autoTranslateAfterTranscribe)
                }
                Toggle(L("자막을 영상 옆에 저장 (영상이름.언어.srt)"), isOn: $settings.saveSidecar)
            }
            Section(L("필수 음성 인식 모델 (권장)")) {
                let essentialItems = modelManager.essentialPack(for: settings.hardwareProfile)
                let packInstalled = modelManager.isEssentialPackInstalled(for: settings.hardwareProfile)
                let packDownloading = modelManager.isEssentialPackDownloading(for: settings.hardwareProfile)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(L("필수 설치팩 한 번에 설치 · 자동 적용")).font(.callout.bold())
                                Text(L("권장"))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.20)))
                                    .foregroundStyle(Color.accentColor)
                                if packInstalled {
                                    Text(L("설치됨"))
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.green.opacity(0.18)))
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(modelManager.essentialPackSummary(for: settings.hardwareProfile))
                                .font(.caption2).foregroundStyle(.primary)
                            Text(L("권장 — 고속 다국어 자막 생성과 정확한 음성 구간 분리를 위해 필수 설치팩 설치를 권장합니다. 아래 항목별로 개별 설치·삭제도 가능합니다."))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if packDownloading {
                            Button(L("취소")) {
                                modelManager.cancelEssentialPack(for: settings.hardwareProfile)
                            }
                            .controlSize(.small)
                        } else if packInstalled {
                            Button(L("최적 설정 적용")) {
                                modelManager.installEssentialPack(for: settings.hardwareProfile, settings: settings)
                            }
                            .controlSize(.small)
                        } else {
                            Button(L("필수 설치팩 설치")) {
                                modelManager.installEssentialPack(for: settings.hardwareProfile, settings: settings)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    if packDownloading {
                        let pct = modelManager.essentialPackProgress(for: settings.hardwareProfile)
                        HStack(spacing: 8) {
                            ProgressView(value: pct)
                            Text("\(Int(pct * 100))%").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    if let status = modelManager.essentialPackStatus {
                        Text(status).font(.caption2).foregroundStyle(.green)
                    }
                }
                .padding(.vertical, 4)

                ForEach(essentialItems) { item in
                    modelRow(item, selectable: false)
                }
            }
            Section(L("추가 음성 인식 모델 (선택)")) {
                let optionalItems = modelManager.optionalPack(for: settings.hardwareProfile)
                let chosenOptional = optionalItems.filter { selectedOptionalFiles.contains($0.fileName) && !modelManager.isInstalled($0) }
                HStack(alignment: .center, spacing: 10) {
                    Text(L("일본어 특화 정확도나 최고 품질 배치가 필요할 때 원하는 팩만 골라 설치하세요."))
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    if !chosenOptional.isEmpty {
                        Button(L("선택 항목 일괄 설치 (\(chosenOptional.count))")) {
                            modelManager.installSelectedPacks(
                                includeEssential: false,
                                optionalFileNames: selectedOptionalFiles,
                                profile: settings.hardwareProfile,
                                settings: settings
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                ForEach(optionalItems) { item in
                    modelRow(item, selectable: true)
                }
                if let err = modelManager.lastError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }
            Section(L("음성 인식 모델 폴더")) {
                LabeledContent(L("기본 저장 폴더"), value: AppPaths.models.path)
                    .font(.caption)
                HStack {
                    TextField(L("추가 폴더"), text: $settings.extraModelDir)
                    Button(L("선택…")) {
                        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                        if p.runModal() == .OK, let u = p.url {
                            settings.extraModelDir = u.path
                        }
                    }
                }
                Text(L("음성 인식 데이터 파일(.bin)이 들어 있는 폴더를 자동 인식합니다.")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { modelManager.refreshInstalled() }
    }

    @ViewBuilder
    private func modelRow(_ item: DownloadableWhisperModel, selectable: Bool) -> some View {
        let installed = modelManager.isInstalled(item)
        let dl = modelManager.activeDownloads[item.fileName]
        let isRec = item.recommendedFor.contains(settings.hardwareProfile)
        HStack(alignment: .center, spacing: 10) {
            if selectable && !installed {
                Toggle("", isOn: Binding(
                    get: { selectedOptionalFiles.contains(item.fileName) },
                    set: { on in
                        if on { selectedOptionalFiles.insert(item.fileName) }
                        else { selectedOptionalFiles.remove(item.fileName) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.displayName).font(.caption.bold())
                    Text(item.sizeLabel).font(.caption2).foregroundStyle(.secondary)
                    if isRec && !item.isVAD {
                        Text(L("내 Mac 추천"))
                            .font(.caption2.bold())
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.blue.opacity(0.16)))
                            .foregroundStyle(.blue)
                    }
                }
                Text(item.summary).font(.caption2).foregroundStyle(.secondary)
                if let dl {
                    HStack(spacing: 6) {
                        ProgressView(value: dl.progress).frame(maxWidth: 220)
                        Text(dl.totalBytes > 0
                             ? "\(Fmt.bytes(dl.writtenBytes)) / \(Fmt.bytes(dl.totalBytes))"
                             : "\(Fmt.bytes(dl.writtenBytes))")
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if dl != nil {
                Button(L("취소")) { modelManager.cancelDownload(item.fileName) }
                    .controlSize(.small)
            } else if installed {
                HStack(spacing: 6) {
                    Text(L("설치됨"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.18)))
                        .foregroundStyle(.green)
                    Button(role: .destructive) {
                        modelManager.deleteInstalled(item)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(L("설치된 모델 삭제"))
                    .accessibilityLabel(L("설치된 모델 삭제"))
                }
            } else {
                Button(L("다운로드")) { modelManager.startDownload(item) }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}
