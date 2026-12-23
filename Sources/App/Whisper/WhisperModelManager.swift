import Foundation
import SwiftUI

/// Curated, verified whisper.cpp / Silero VAD downloadable models managed in-app.
struct DownloadableWhisperModel: Identifiable, Hashable, Sendable {
    var id: String { fileName }
    var fileName: String
    var displayName: String
    var summary: String
    var sizeLabel: String
    var url: URL
    var isVAD: Bool
    var recommendedFor: [HardwareProfile]

    static let catalog: [DownloadableWhisperModel] = [
        DownloadableWhisperModel(
            fileName: "ggml-large-v3-turbo-q5_0.bin",
            displayName: L("Large-v3 Turbo (Q5_0 · 다국어 추천)"),
            summary: L("한국어·영어·일본어·중국어 속도와 정확도 최고 균형"),
            sizeLabel: L("약 574 MB"),
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!,
            isVAD: false,
            recommendedFor: [.standard, .high]
        ),
        DownloadableWhisperModel(
            fileName: "ggml-small-q5_1.bin",
            displayName: L("Small (Q5_1 · 경량/저사양 추천)"),
            summary: L("가볍고 빠른 다국어 모델 · 8GB RAM Mac에서도 쾌적"),
            sizeLabel: L("약 190 MB"),
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin")!,
            isVAD: false,
            recommendedFor: [.low]
        ),
        DownloadableWhisperModel(
            fileName: "ggml-base-q5_1.bin",
            displayName: L("Base (Q5_1 · 실시간 자막용)"),
            summary: L("가장 빠른 다국어 모델 · Intel Mac에서 실시간 자막이 늦을 때"),
            sizeLabel: L("약 57 MB"),
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base-q5_1.bin")!,
            isVAD: false,
            recommendedFor: []
        ),
        DownloadableWhisperModel(
            fileName: "ggml-kotoba-whisper-v2.0-q5_0.bin",
            displayName: L("Kotoba v2.0 (일본어 특화)"),
            summary: L("일본어 영상 자동 감지 시 최우선 라우팅되는 초정밀 모델"),
            sizeLabel: L("약 538 MB"),
            url: URL(string: "https://huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml/resolve/main/ggml-kotoba-whisper-v2.0-q5_0.bin")!,
            isVAD: false,
            recommendedFor: [.standard, .high]
        ),
        DownloadableWhisperModel(
            fileName: "ggml-large-v3-q5_0.bin",
            displayName: L("Large-v3 (Q5_0 · 최고 품질)"),
            summary: L("긴 영상·밤샘 배치용 최고 정확도 다국어 모델"),
            sizeLabel: L("약 1.08 GB"),
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin")!,
            isVAD: false,
            recommendedFor: [.high]
        ),
        DownloadableWhisperModel(
            fileName: "ggml-silero-v5.1.2.bin",
            displayName: L("Silero VAD v5.1.2 (신경망 음성 구간 분리)"),
            summary: L("1 MB 미만 초경량 · BGM/효과음과 사람 목소리를 정밀 분리"),
            sizeLabel: L("약 0.9 MB"),
            url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin")!,
            isVAD: true,
            recommendedFor: [.low, .standard, .high]
        ),
    ]
}

@MainActor
final class WhisperModelManager: NSObject, ObservableObject {
    static let shared = WhisperModelManager()

    struct DownloadState {
        var progress: Double = 0
        var writtenBytes: Int64 = 0
        var totalBytes: Int64 = 0
    }

    @Published private(set) var activeDownloads: [String: DownloadState] = [:]
    @Published private(set) var installedFileNames: Set<String> = []
    @Published var lastError: String?
    @Published var essentialPackStatus: String?

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var taskIDToFile: [Int: String] = [:]
    private weak var pendingApplySettings: AppSettings?
    private var pendingApplyProfile: HardwareProfile?
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForResource = 3600
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    override init() {
        super.init()
        refreshInstalled()
    }

    func refreshInstalled() {
        var names = Set<String>()
        for m in WhisperCatalog.allModels() {
            names.insert(m.name.lowercased())
        }
        for v in WhisperCatalog.vadModels() {
            names.insert(v.name.lowercased())
        }
        installedFileNames = names
    }

    func isInstalled(_ item: DownloadableWhisperModel) -> Bool {
        installedFileNames.contains(item.fileName.lowercased())
    }

    func startDownload(_ item: DownloadableWhisperModel) {
        guard tasks[item.fileName] == nil else { return }
        lastError = nil
        try? FileManager.default.createDirectory(at: AppPaths.models, withIntermediateDirectories: true)

        let task = session.downloadTask(with: item.url)
        tasks[item.fileName] = task
        taskIDToFile[task.taskIdentifier] = item.fileName
        activeDownloads[item.fileName] = DownloadState(progress: 0, writtenBytes: 0, totalBytes: 0)
        task.resume()
    }

    func cancelDownload(_ fileName: String) {
        if let task = tasks.removeValue(forKey: fileName) {
            taskIDToFile.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        activeDownloads.removeValue(forKey: fileName)
    }

    func deleteInstalled(_ item: DownloadableWhisperModel) {
        let target = AppPaths.models.appendingPathComponent(item.fileName)
        try? FileManager.default.removeItem(at: target)
        refreshInstalled()
    }

    // MARK: - 1-Click Essential & Optional Pack Install

    /// Returns the essential model bundle (profile-matched core speech model + Silero Neural VAD).
    func essentialPack(for profile: HardwareProfile) -> [DownloadableWhisperModel] {
        let primaryName = (profile == .low) ? "ggml-small-q5_1.bin" : "ggml-large-v3-turbo-q5_0.bin"
        let vadName = "ggml-silero-v5.1.2.bin"
        return DownloadableWhisperModel.catalog.filter { $0.fileName == primaryName || $0.fileName == vadName }
    }

    /// Returns optional add-on models not included in the essential pack for `profile`.
    func optionalPack(for profile: HardwareProfile) -> [DownloadableWhisperModel] {
        let essentialNames = Set(essentialPack(for: profile).map(\.fileName))
        return DownloadableWhisperModel.catalog.filter { !essentialNames.contains($0.fileName) }
    }

    func essentialPackSummary(for profile: HardwareProfile) -> String {
        let modelLabel = (profile == .low) ? L("Small Q5_1 + Silero VAD · 약 191 MB") : L("Large-v3 Turbo Q5_0 + Silero VAD · 약 575 MB")
        return L("내장 고속 엔진 + \(modelLabel)")
    }

    func isEssentialPackInstalled(for profile: HardwareProfile) -> Bool {
        essentialPack(for: profile).allSatisfy { isInstalled($0) }
    }

    func isEssentialPackDownloading(for profile: HardwareProfile) -> Bool {
        essentialPack(for: profile).contains { activeDownloads[$0.fileName] != nil }
    }

    func essentialPackProgress(for profile: HardwareProfile) -> Double {
        combinedProgress(for: essentialPack(for: profile))
    }

    func combinedProgress(for items: [DownloadableWhisperModel]) -> Double {
        guard !items.isEmpty else { return 0 }
        var total = 0.0
        for item in items {
            if isInstalled(item) {
                total += 1.0
            } else if let dl = activeDownloads[item.fileName] {
                total += dl.progress
            }
        }
        return min(1.0, total / Double(items.count))
    }

    func isAnyDownloading(_ items: [DownloadableWhisperModel]) -> Bool {
        items.contains { activeDownloads[$0.fileName] != nil }
    }

    /// Installs any user-selected combination of the Essential Pack (recommended) and Optional Pack items.
    func installSelectedPacks(
        includeEssential: Bool,
        optionalFileNames: Set<String>,
        profile: HardwareProfile,
        settings: AppSettings
    ) {
        lastError = nil
        refreshInstalled()
        var targets: [DownloadableWhisperModel] = []
        if includeEssential {
            applyEssentialPackSettings(for: profile, to: settings)
            targets += essentialPack(for: profile)
        }
        targets += optionalPack(for: profile).filter { optionalFileNames.contains($0.fileName) }

        var seen = Set<String>()
        let uniqueTargets = targets.filter { seen.insert($0.fileName).inserted }
        let missing = uniqueTargets.filter { !isInstalled($0) }
        if missing.isEmpty {
            essentialPackStatus = includeEssential
                ? L("선택한 팩이 이미 설치되어 있어 최적 설정을 바로 적용했습니다.")
                : L("선택한 팩이 이미 설치되어 있습니다.")
            return
        }
        if includeEssential {
            pendingApplySettings = settings
            pendingApplyProfile = profile
        }
        essentialPackStatus = L("선택한 \(missing.count)개 항목 설치 중…")
        for item in missing {
            startDownload(item)
        }
    }

    func cancelItems(_ items: [DownloadableWhisperModel]) {
        for item in items { cancelDownload(item.fileName) }
        essentialPackStatus = nil
    }

    /// Applies optimized runtime settings for the essential pack (hardware profile, resident patched engine, VAD, hallucination filter, safe GPU).
    func applyEssentialPackSettings(for profile: HardwareProfile, to settings: AppSettings) {
        settings.applyHardwareProfile(profile)
        settings.useSmartVAD = true
        settings.filterHallucinations = true
        if Tools.libwhisper != nil {
            settings.useResidentEngine = true
        }
        if WhisperCatalog.bestVADModel != nil {
            settings.useNeuralVAD = true
        }
        if OnDeviceTranslationHelper.isSupportedOS {
            settings.enableTranslation = true
        }
        // Keep CPU as the primary default; GPU remains an explicit opt-in option under Power settings.
        if profile == .low {
            settings.whisperGPUMode = .cpuOnly
            settings.useGPU = false
        }
        settings.whisperGPUDeviceIndex = -1
    }

    /// Installs all missing items of the essential pack at once and automatically applies optimal settings.
    func installEssentialPack(for profile: HardwareProfile, settings: AppSettings) {
        lastError = nil
        refreshInstalled()
        applyEssentialPackSettings(for: profile, to: settings)

        let missing = essentialPack(for: profile).filter { !isInstalled($0) }
        if missing.isEmpty {
            essentialPackStatus = L("필수팩이 이미 설치되어 있어 최적 설정을 바로 적용했습니다.")
            return
        }

        pendingApplySettings = settings
        pendingApplyProfile = profile
        essentialPackStatus = L("필수팩 \(missing.count)개 항목 설치 중… 완료 시 최적 설정이 자동 적용됩니다.")
        for item in missing {
            startDownload(item)
        }
    }

    func cancelEssentialPack(for profile: HardwareProfile) {
        for item in essentialPack(for: profile) {
            cancelDownload(item.fileName)
        }
        pendingApplySettings = nil
        pendingApplyProfile = nil
        essentialPackStatus = nil
    }

    private func finalizePendingEssentialPackIfReady() {
        guard let settings = pendingApplySettings, let profile = pendingApplyProfile else { return }
        if isEssentialPackInstalled(for: profile) {
            applyEssentialPackSettings(for: profile, to: settings)
            pendingApplySettings = nil
            pendingApplyProfile = nil
            essentialPackStatus = L("필수팩 설치 및 최적 설정 적용이 완료되었습니다.")
        } else if !isEssentialPackDownloading(for: profile) {
            pendingApplySettings = nil
            pendingApplyProfile = nil
        }
    }
}

extension WhisperModelManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let file = self.taskIDToFile[taskID] else { return }
            let frac = totalBytesExpectedToWrite > 0
                ? min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                : 0
            self.activeDownloads[file] = DownloadState(
                progress: frac,
                writtenBytes: totalBytesWritten,
                totalBytes: totalBytesExpectedToWrite
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let fm = FileManager.default
        let staging = AppPaths.models.appendingPathComponent("dl-\(UUID().uuidString).tmp")
        var movedOK = false
        var moveErr: String?

        if httpStatus >= 400 {
            moveErr = L("모델 다운로드 서버 응답 오류 (HTTP \(httpStatus))")
        } else {
            do {
                try fm.createDirectory(at: AppPaths.models, withIntermediateDirectories: true)
                try? fm.removeItem(at: staging)
                try fm.moveItem(at: location, to: staging)
                let size = (try? staging.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size < 100_000 {
                    try? fm.removeItem(at: staging)
                    moveErr = L("다운로드된 파일 크기가 비정상적으로 작습니다.")
                } else {
                    movedOK = true
                }
            } catch {
                moveErr = error.localizedDescription
            }
        }

        Task { @MainActor in
            guard let file = self.taskIDToFile.removeValue(forKey: taskID) else {
                try? fm.removeItem(at: staging)
                return
            }
            self.tasks.removeValue(forKey: file)
            self.activeDownloads.removeValue(forKey: file)
            if movedOK {
                let dest = AppPaths.models.appendingPathComponent(file)
                do {
                    try? fm.removeItem(at: dest)
                    try fm.moveItem(at: staging, to: dest)
                } catch {
                    try? fm.removeItem(at: staging)
                    self.lastError = L("모델 저장 실패: \(error.localizedDescription)")
                }
            } else if let moveErr {
                self.lastError = moveErr
            }
            self.refreshInstalled()
            self.finalizePendingEssentialPackIfReady()
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        let isCancelled = (error as? URLError)?.code == .cancelled
        Task { @MainActor in
            guard let file = self.taskIDToFile.removeValue(forKey: taskID) else { return }
            self.tasks.removeValue(forKey: file)
            self.activeDownloads.removeValue(forKey: file)
            if !isCancelled {
                self.lastError = L("다운로드 실패 (\(file)): \(error.localizedDescription)")
            }
            self.finalizePendingEssentialPackIfReady()
        }
    }
}
