import SwiftUI
import AppKit
#if canImport(Translation)
import Translation
#endif

// 설정 > 성능: CPU/GPU·전력 모드

struct PowerSettings: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var jobs: JobQueue
    @State private var hasGPU = false
    @State private var metalDevices: [MetalGPUDeviceInfo] = []

    var body: some View {
        Form {
            Section(L("CPU 메인 전력 · 성능 모드")) {
                VStack(alignment: .leading, spacing: 8) {
                    let current = settings.activePowerMode
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            ForEach(PowerMode.allCases) { mode in
                                powerModeButton(mode, selected: current == mode, compact: false)
                            }
                        }
                        VStack(spacing: 6) {
                            ForEach(PowerMode.allCases) { mode in
                                powerModeButton(mode, selected: current == mode, compact: true)
                            }
                        }
                    }
                    Text(L("Strix는 CPU를 메인 엔진으로 동작합니다. 아래에서 실행 우선순위와 스레드를 조절하고, 필요할 때만 GPU를 별도로 켤 수 있습니다."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            Section(L("CPU 메인 세부 설정")) {
                Picker(L("실행 우선순위 (성능 단계)"), selection: $settings.whisperPriority) {
                    ForEach(WhisperExecutionPriority.allCases) { Text($0.label).tag($0) }
                }
                Text(settings.whisperPriority.description)
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(L("CPU 스레드: \(settings.threads)"), value: $settings.threads, in: 1...max(2, ProcessInfo.processInfo.activeProcessorCount))
                Text(L("물리 \(Tools.physicalCPUCount)코어 · \(Tools.physicalMemoryGB)GB RAM (권장 스레드: \(settings.hardwareProfile.defaultThreads))"))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(L("동시 자막 생성"), selection: $settings.whisperConcurrency) {
                    Text(L("자동 (이 Mac 최대 \(JobQueue.autoWhisperConcurrency(profile: settings.hardwareProfile))개)")).tag(0)
                    Text(L("1개")).tag(1)
                    Text(L("2개")).tag(2)
                    Text(L("3개")).tag(3)
                }
                Text(L("여러 영상을 동시에 처리합니다. 동시에 도는 작업끼리 CPU 스레드를 나눠 쓰며, 메모리가 3GB 미만으로 남았거나 발열이 높으면 자동으로 덜 돌립니다. CPU만 쓰는 Intel Mac은 효과가 작을 수 있습니다."))
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent(L("지금 상태"), value: L("\(jobs.whisperRunningCount)개 진행 중 · 최대 \(jobs.whisperConcurrencyLimit)개"))
                    .font(.caption)
                if let note = jobs.concurrencyNote {
                    Label(note, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
                LabeledContent(
                    L("현재 실행 백엔드"),
                    value: WhisperBackendFactory.activeSummary(
                        gpuMode: settings.whisperGPUMode,
                        gpuDeviceIndex: settings.whisperGPUDeviceIndex,
                        useResidentEngine: settings.useResidentEngine
                    )
                )
                .font(.caption)
            }

            Section(L("GPU 가속 (별도 선택 옵션)")) {
                Toggle(isOn: $settings.useGPU) {
                    HStack(spacing: 6) {
                        Text(L("GPU 가속 별도 사용 (Metal)"))
                        Text(hasGPU ? L("지원") : L("미지원"))
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill((hasGPU ? Color.green : Color.secondary).opacity(0.18)))
                            .foregroundStyle(hasGPU ? Color.green : Color.secondary)
                    }
                }
                if settings.useGPU {
                    Picker(L("GPU 가속 강도"), selection: Binding(
                        get: { settings.whisperGPUMode == .fullGPU ? WhisperGPUMode.fullGPU : WhisperGPUMode.assisted },
                        set: { settings.whisperGPUMode = $0 }
                    )) {
                        Text(L("보조 가속 (안전 폴백 권장)")).tag(WhisperGPUMode.assisted)
                        Text(L("최대 GPU 가속")).tag(WhisperGPUMode.fullGPU)
                    }
                    .pickerStyle(.segmented)
                    Text(settings.whisperGPUMode.description)
                        .font(.caption).foregroundStyle(.secondary)
                    if !metalDevices.isEmpty {
                        Picker(L("사용할 GPU 장치"), selection: $settings.whisperGPUDeviceIndex) {
                            Text(L("자동 (기본 Metal GPU)")).tag(-1)
                            ForEach(metalDevices) { dev in
                                Text(dev.label).tag(dev.index)
                            }
                        }
                    }
                } else {
                    Text(L("꺼짐 — 외장 GPU를 깨우지 않고 CPU 메인 엔진으로만 조용하게 처리합니다."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(L("절전 · 작업 연동")) {
                Toggle(L("작업 진행 중 Mac 자동 잠자기 방지"), isOn: $settings.preventSleepDuringJobs)
                Toggle(L("영상 재생 중에는 백그라운드 작업 일시정지"), isOn: $settings.pauseJobsWhilePlaying)
                Text(L("배치 완료 후 자동 잠자기는 왼쪽 ‘자막 작업’ 화면 상단에서 일회성으로 켤 수 있습니다."))
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Section(L("하드웨어 사양 프로파일")) {
                Picker(L("사양 모드"), selection: Binding(
                    get: { settings.hardwareProfile },
                    set: { settings.applyHardwareProfile($0) }
                )) {
                    ForEach(HardwareProfile.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("\(settings.hardwareProfile.subtitle) — \(settings.hardwareProfile.detail)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hasGPU = WhisperBackendFactory.isGPUAvailable
            metalDevices = WhisperBackendFactory.availableMetalDevices()
        }
    }

    private func modeTint(_ mode: PowerMode) -> Color {
        switch mode {
        case .eco: return .green
        case .balancedCPU: return .blue
        case .maxCPU: return .orange
        }
    }

    @ViewBuilder
    private func powerModeButton(_ mode: PowerMode, selected: Bool, compact: Bool) -> some View {
        Button {
            settings.applyPowerMode(mode)
        } label: {
            Group {
                if compact {
                    HStack(spacing: 8) {
                        Image(systemName: mode.symbolName)
                            .foregroundStyle(modeTint(mode))
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(mode.label).font(.callout.bold())
                                if mode == .balancedCPU {
                                    Text(L("기본"))
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(mode.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(modeTint(mode))
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Image(systemName: mode.symbolName)
                                .foregroundStyle(modeTint(mode))
                            Text(mode.label).font(.callout.bold())
                            if mode == .balancedCPU {
                                Text(L("기본"))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        Text(mode.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(compact ? 8 : 10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? modeTint(mode).opacity(0.14) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? modeTint(mode).opacity(0.6) : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }
}
