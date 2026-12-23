import SwiftUI

/// First-launch hardware & optional add-on setup sheet.
/// Automatically recommends a profile from physical cores and RAM, while letting the user
/// intentionally pick a lighter profile (e.g. 2019 MBP 13"/14"/16" base specs) or opt into add-ons.
struct SetupWizardView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var modelManager = WhisperModelManager.shared

    @State private var selectedProfile: HardwareProfile = HardwareProfile.recommended
    @State private var enableTranslation = true
    @State private var enableAdCut = false
    @State private var enableCloudAI = false
    @State private var whisperGPUMode: WhisperGPUMode = .cpuOnly
    @State private var useNeuralVAD = false
    @State private var useResidentEngine = true
    @State private var useMPV = true
    @State private var selectEssentialPack = true
    @State private var selectedOptionalFiles: Set<String> = []

    @State private var hasGPU = false
    @State private var hasNeuralVAD = false
    @State private var hasResident = false
    @State private var hasMPV = false
    @State private var langPackSummary: (installed: Int, total: Int) = (0, 0)

    private let recommended = HardwareProfile.recommended

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Strix 초기 사양 · 기능 설정")).font(.title2.bold())
                Text(L("현재 Mac: 물리 \(Tools.physicalCPUCount)코어 · \(Tools.physicalMemoryGB) GB RAM (추천: \(recommended.label))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("1. 하드웨어 사양 프로파일")).font(.headline)
                        ForEach(HardwareProfile.allCases) { prof in
                            Button {
                                selectedProfile = prof
                                if prof == .low { whisperGPUMode = .cpuOnly }
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: selectedProfile == prof ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedProfile == prof ? Color.accentColor : .secondary)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(prof.label).font(.body.bold())
                                            Text(prof.subtitle).font(.caption).foregroundStyle(.secondary)
                                            if prof == recommended {
                                                Text(L("추천"))
                                                    .font(.caption2.bold())
                                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                        Text(prof.detail).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(selectedProfile == prof ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(selectedProfile == prof ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("2. 부가 기능 (선택)")).font(.headline)
                        VStack(alignment: .leading, spacing: 6) {
                            let trTitle = langPackSummary.installed > 0
                                ? L("온디바이스 다국어 번역 · 이중 자막 (Mac 언어팩 \(langPackSummary.installed)개 감지됨)")
                                : L("온디바이스 다국어 번역 · 이중 자막 (Apple 내장 · 우선)")
                            toggleRow(trTitle, installed: OnDeviceTranslationHelper.isSupportedOS, isOn: $enableTranslation)
                            HStack {
                                Toggle(L("GPU 가속 별도 사용 (선택 · 기본은 CPU 메인)"), isOn: Binding(
                                    get: { whisperGPUMode.usesGPU },
                                    set: { whisperGPUMode = $0 ? .assisted : .cpuOnly }
                                ))
                                Spacer()
                                if whisperGPUMode.usesGPU {
                                    Picker("", selection: Binding(
                                        get: { whisperGPUMode == .fullGPU ? WhisperGPUMode.fullGPU : WhisperGPUMode.assisted },
                                        set: { whisperGPUMode = $0 }
                                    )) {
                                        Text(L("보조")).tag(WhisperGPUMode.assisted)
                                        Text(L("최대")).tag(WhisperGPUMode.fullGPU)
                                    }
                                    .labelsHidden()
                                    .frame(width: 90)
                                }
                                Text(hasGPU ? L("GPU 지원") : "CPU")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill((hasGPU ? Color.green : Color.secondary).opacity(0.18)))
                                    .foregroundStyle(hasGPU ? Color.green : Color.secondary)
                            }
                            toggleRow(L("고속 상주 음성 엔진"), installed: hasResident, isOn: $useResidentEngine)
                            toggleRow(L("광고 장면 자동 자르기 (macOS 기본 기능)"), installed: true, isOn: $enableAdCut)
                            toggleRow(L("신경망 VAD"), installed: hasNeuralVAD, isOn: $useNeuralVAD)
                            toggleRow(L("확장 영상 재생 (libmpv · 기본 탑재)"), installed: hasMPV, isOn: $useMPV)
                            toggleRow(L("외부 AI API 키 사용 (선택)"), installed: nil, isOn: $enableCloudAI)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
                        Text(L("모든 항목은 나중에 설정 > 부가 기능·성능에서 언제든 켜고 끌 수 있습니다."))
                            .font(.caption2).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("3. 설치팩 선택 (필수 · 선택 개별 지정)")).font(.headline)

                        let essentialItems = modelManager.essentialPack(for: selectedProfile)
                        let optionalItems = modelManager.optionalPack(for: selectedProfile)
                        let packInstalled = modelManager.isEssentialPackInstalled(for: selectedProfile)
                        let selectedTargetItems: [DownloadableWhisperModel] =
                            (selectEssentialPack ? essentialItems : []) +
                            optionalItems.filter { selectedOptionalFiles.contains($0.fileName) }
                        let anyDownloading = modelManager.isAnyDownloading(essentialItems + optionalItems)
                        let missingSelected = selectedTargetItems.filter { !modelManager.isInstalled($0) }

                        // 필수 설치팩 (권장)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 8) {
                                Toggle(isOn: $selectEssentialPack) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(L("필수 설치팩")).font(.callout.bold())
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
                                        Text(modelManager.essentialPackSummary(for: selectedProfile))
                                            .font(.caption).foregroundStyle(.primary)
                                        Text(L("권장 — 바로 사용할 수 있는 고속 다국어 자막 생성과 정확한 음성 구간 분리를 위해 필수 설치팩 설치를 권장합니다. (원치 않으면 선택 해제 가능)"))
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(selectEssentialPack ? Color.accentColor.opacity(0.4) : Color.clear, lineWidth: 1)
                        )

                        // 선택 설치팩 (개별 선택)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(L("선택 설치팩")).font(.callout.bold())
                                Text(L("필요 시 추가"))
                                    .font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.16)))
                                    .foregroundStyle(.secondary)
                            }
                            Text(L("일본어 특화 정확도나 최고 품질 배치가 필요할 때만 원하는 팩을 골라 추가로 설치하세요."))
                                .font(.caption2).foregroundStyle(.secondary)

                            ForEach(optionalItems) { item in
                                let installed = modelManager.isInstalled(item)
                                let isSelected = Binding<Bool>(
                                    get: { selectedOptionalFiles.contains(item.fileName) },
                                    set: { on in
                                        if on { selectedOptionalFiles.insert(item.fileName) }
                                        else { selectedOptionalFiles.remove(item.fileName) }
                                    }
                                )
                                HStack(alignment: .top, spacing: 8) {
                                    Toggle(isOn: isSelected) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            HStack(spacing: 6) {
                                                Text(item.displayName).font(.caption.bold())
                                                Text(item.sizeLabel).font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Text(item.summary).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    Spacer()
                                    if installed {
                                        Text(L("설치됨"))
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(Capsule().fill(Color.green.opacity(0.18)))
                                            .foregroundStyle(.green)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))

                        HStack(spacing: 10) {
                            if anyDownloading {
                                let pct = modelManager.combinedProgress(for: selectedTargetItems.isEmpty ? essentialItems : selectedTargetItems)
                                ProgressView(value: pct)
                                Text("\(Int(pct * 100))%").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                                Button(L("다운로드 취소")) {
                                    modelManager.cancelItems(essentialItems + optionalItems)
                                }
                                .controlSize(.small)
                            } else {
                                if let status = modelManager.essentialPackStatus {
                                    Text(status).font(.caption2).foregroundStyle(.green)
                                } else if missingSelected.isEmpty && !selectedTargetItems.isEmpty {
                                    Text(L("선택한 설치팩이 이미 준비되어 있습니다.")).font(.caption2).foregroundStyle(.green)
                                } else if selectedTargetItems.isEmpty {
                                    Text(L("설치팩을 선택하지 않아도 나중에 설정 > 음성 인식에서 언제든 다운로드할 수 있습니다.")).font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(missingSelected.isEmpty ? L("최적 설정 적용") : L("선택한 팩 설치 (\(missingSelected.count)개)")) {
                                    modelManager.installSelectedPacks(
                                        includeEssential: selectEssentialPack,
                                        optionalFileNames: selectedOptionalFiles,
                                        profile: selectedProfile,
                                        settings: settings
                                    )
                                    if selectEssentialPack {
                                        useNeuralVAD = true
                                        useResidentEngine = hasResident
                                        if selectedProfile == .low { whisperGPUMode = .cpuOnly }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(selectedTargetItems.isEmpty)
                            }
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }

            Divider()

            HStack {
                Button(L("기본값으로 건너뛰기")) {
                    settings.applyHardwareProfile(recommended)
                    settings.hasCompletedSetup = true
                    dismiss()
                }
                Spacer()
                Button(L("이 설정으로 시작")) {
                    settings.applyHardwareProfile(selectedProfile)
                    settings.enableAdCut = enableAdCut
                    settings.enableCloudAI = enableCloudAI
                    settings.enableTranslation = enableTranslation
                    settings.whisperGPUMode = whisperGPUMode
                    settings.useGPU = whisperGPUMode.usesGPU
                    settings.useNeuralVAD = useNeuralVAD
                    settings.useResidentEngine = useResidentEngine
                    settings.useMPV = useMPV
                    settings.hasCompletedSetup = true
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(minWidth: 520, idealWidth: 620, maxWidth: 820, minHeight: 540, idealHeight: 700, maxHeight: 860)
        .onAppear {
            modelManager.refreshInstalled()
            hasGPU = WhisperBackendFactory.isGPUAvailable
            hasNeuralVAD = WhisperCatalog.bestVADModel != nil
            hasResident = Tools.libwhisper != nil
            hasMPV = PlayerFactory.mpvAvailable

            selectedProfile = settings.hasCompletedSetup ? settings.hardwareProfile : recommended
            enableAdCut = settings.enableAdCut
            enableCloudAI = settings.enableCloudAI
            enableTranslation = settings.hasCompletedSetup ? settings.enableTranslation : true
            whisperGPUMode = settings.hasCompletedSetup
                ? settings.whisperGPUMode
                : .cpuOnly
            useNeuralVAD = settings.useNeuralVAD
            useResidentEngine = settings.hasCompletedSetup ? settings.useResidentEngine : hasResident
            useMPV = settings.hasCompletedSetup ? settings.useMPV : hasMPV
        }
        .task {
            langPackSummary = await OnDeviceTranslationHelper.installedSummary(to: settings.targetLanguage)
        }
    }

    private func toggleRow(_ title: String, installed: Bool?, isOn: Binding<Bool>) -> some View {
        HStack {
            Toggle(title, isOn: isOn)
            Spacer()
            if let installed {
                Text(installed ? L("설치됨") : L("미설치"))
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill((installed ? Color.green : Color.secondary).opacity(0.18)))
                    .foregroundStyle(installed ? Color.green : Color.secondary)
            }
        }
    }
}
