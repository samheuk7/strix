import Foundation
import SwiftUI

/// Speed/quality presets for Whisper transcription (orthogonal to hardware backend and priority).
enum TranscribePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case fast = "빠름"
    case balanced = "균형"
    case accurate = "고품질"
    case max = "최고 품질"

    var id: String { rawValue }
    /// 화면에 보이는 이름 (rawValue는 저장값이라 번역하지 않음)
    var label: String { L(key: rawValue) }
    var beam: Int { self == .max ? 5 : 1 }
    var description: String {
        switch self {
        case .fast: return L("가장 빠르고 가벼운 초벌 인식")
        case .balanced: return L("속도와 정확도의 균형 (기본, 언어에 맞춰 자동 최적화)")
        case .accurate: return L("높은 정확도, 실용적인 속도")
        case .max: return L("최고 정확도 정밀 인식 (긴 영상·밤샘 배치용)")
        }
    }

    init?(stored: String) {
        if let p = TranscribePreset(rawValue: stored) { self = p; return }
        switch stored {
        case "low": self = .fast
        case "medium", "high": self = .balanced
        case "xhigh": self = .accurate
        case "max": self = .max
        default: return nil
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private let d = UserDefaults.standard

    /// Bundle identifier used before 0.1.0 was renamed to `io.github.samheuk7.strix`.
    static let legacyDefaultsDomain = "local.strix.videomanager"

    /// Copies settings saved under the old bundle identifier into the current one, once.
    /// Keys already set in the current domain are left untouched.
    static func migrateLegacyDefaults() {
        let d = UserDefaults.standard
        let flag = "migratedLegacyDefaultsDomain"
        guard !d.bool(forKey: flag) else { return }
        if Bundle.main.bundleIdentifier != legacyDefaultsDomain,
           let old = d.persistentDomain(forName: legacyDefaultsDomain) {
            for (key, value) in old where d.object(forKey: key) == nil {
                d.set(value, forKey: key)
            }
        }
        d.set(true, forKey: flag)
    }

    // Tools
    @Published var ffmpegPath: String { didSet { d.set(ffmpegPath, forKey: "ffmpegPath") } }
    @Published var whisperPath: String { didSet { d.set(whisperPath, forKey: "whisperPath") } }
    @Published var libwhisperPath: String { didSet { d.set(libwhisperPath, forKey: "libwhisperPath") } }
    @Published var libmpvPath: String { didSet { d.set(libmpvPath, forKey: "libmpvPath") } }
    @Published var extraModelDir: String { didSet { d.set(extraModelDir, forKey: "extraModelDir") } }

    // Setup & Hardware Profile
    @Published var hasCompletedSetup: Bool { didSet { d.set(hasCompletedSetup, forKey: "hasCompletedSetup") } }
    @Published var hardwareProfile: HardwareProfile {
        didSet {
            d.set(hardwareProfile.rawValue, forKey: "hardwareProfile")
            ImageCache.shared.applyLimits(count: hardwareProfile.imageCacheCount, costMB: hardwareProfile.imageCacheMB)
        }
    }

    // Add-on (optional installable) features
    @Published var enableTranslation: Bool { didSet { d.set(enableTranslation, forKey: "addonTranslation") } }
    @Published var enableAdCut: Bool { didSet { d.set(enableAdCut, forKey: "addonAdCut") } }
    @Published var autoCutAdsAfterTranscribe: Bool { didSet { d.set(autoCutAdsAfterTranscribe, forKey: "addonAutoCutAds") } }
    /// 광고 자르기 때 외부 AI API로 광고 구간을 한 번 더 판별 (외부 AI가 켜져 있을 때만)
    @Published var useAIForAdCut: Bool { didSet { d.set(useAIForAdCut, forKey: "addonAdCutAI") } }
    @Published var enableCloudAI: Bool { didSet { d.set(enableCloudAI, forKey: "addonCloudAI") } }
    @Published var useGPU: Bool {
        didSet {
            d.set(useGPU, forKey: "whisperUseGPU")
            if !useGPU && whisperGPUMode != .cpuOnly {
                whisperGPUMode = .cpuOnly
            } else if useGPU && whisperGPUMode == .cpuOnly {
                whisperGPUMode = .assisted
            }
        }
    }
    @Published var whisperGPUMode: WhisperGPUMode {
        didSet {
            d.set(whisperGPUMode.rawValue, forKey: "whisperGPUMode")
            let wantsGPU = whisperGPUMode.usesGPU
            if useGPU != wantsGPU { useGPU = wantsGPU }
        }
    }
    @Published var whisperGPUDeviceIndex: Int { didSet { d.set(whisperGPUDeviceIndex, forKey: "whisperGPUDeviceIndex") } }
    @Published var useNeuralVAD: Bool { didSet { d.set(useNeuralVAD, forKey: "addonNeuralVAD") } }
    @Published var useResidentEngine: Bool { didSet { d.set(useResidentEngine, forKey: "addonResidentEngine") } }
    @Published var useMPV: Bool { didSet { d.set(useMPV, forKey: "addonUseMPV") } }

    // Transcription
    @Published var preset: TranscribePreset { didSet { d.set(preset.rawValue, forKey: "preset") } }
    @Published var modelOverride: String { didSet { d.set(modelOverride, forKey: "modelOverride") } }
    @Published var sourceLanguage: String { didSet { d.set(sourceLanguage, forKey: "sourceLanguage") } }
    @Published var threads: Int { didSet { d.set(threads, forKey: "threads") } }
    /// 동시에 돌릴 자막 생성(음성 인식) 작업 수. 0 = 자동(사양·메모리·발열에 맞춰 조절), 1~3 = 최대 개수 고정
    @Published var whisperConcurrency: Int { didSet { d.set(whisperConcurrency, forKey: "whisperConcurrency") } }
    @Published var whisperPriority: WhisperExecutionPriority { didSet { d.set(whisperPriority.rawValue, forKey: "whisperPriority") } }
    @Published var useSmartVAD: Bool { didSet { d.set(useSmartVAD, forKey: "useSmartVAD") } }
    @Published var filterHallucinations: Bool { didSet { d.set(filterHallucinations, forKey: "filterHallucinations") } }
    @Published var dialogueBoost: Bool { didSet { d.set(dialogueBoost, forKey: "dialogueBoost") } }
    @Published var lineLength: Int { didSet { d.set(lineLength, forKey: "lineLength") } }
    @Published var audioTrack: Int { didSet { d.set(audioTrack, forKey: "audioTrack") } }
    @Published var initialPrompt: String { didSet { d.set(initialPrompt, forKey: "initialPrompt") } }
    @Published var saveSidecar: Bool { didSet { d.set(saveSidecar, forKey: "saveSidecar") } }
    @Published var pauseJobsWhilePlaying: Bool { didSet { d.set(pauseJobsWhilePlaying, forKey: "pauseJobsWhilePlaying") } }
    @Published var autoTranslateAfterTranscribe: Bool { didSet { d.set(autoTranslateAfterTranscribe, forKey: "autoTranslate") } }

    // Automation & Playback Power Features
    @Published var watchFolders: Bool { didSet { d.set(watchFolders, forKey: "watchFolders") } }
    @Published var watchedFolderPaths: [String] { didSet { d.set(watchedFolderPaths, forKey: "watchedFolderPaths") } }
    @Published var autoTranscribeNewFiles: Bool { didSet { d.set(autoTranscribeNewFiles, forKey: "autoTranscribeNewFiles") } }
    /// 「폴더 추가」 → after scanning, queue subtitle generation for videos without subtitles.
    @Published var autoTranscribeOnAddFolder: Bool { didSet { d.set(autoTranscribeOnAddFolder, forKey: "autoTranscribeOnAddFolder") } }
    @Published var notifyOnJobComplete: Bool { didSet { d.set(notifyOnJobComplete, forKey: "notifyOnJobComplete") } }
    @Published var autoPlayNext: Bool { didSet { d.set(autoPlayNext, forKey: "autoPlayNext") } }
    @Published var preventSleepDuringJobs: Bool { didSet { d.set(preventSleepDuringJobs, forKey: "preventSleepDuringJobs") } }

    // Translation
    @Published var translationProvider: TranslationProvider { didSet { d.set(translationProvider.rawValue, forKey: "translationProvider") } }
    @Published var openAIBaseURL: String { didSet { d.set(openAIBaseURL, forKey: "openAIBaseURL") } }
    @Published var openAIModel: String { didSet { d.set(openAIModel, forKey: "openAIModel") } }
    @Published var targetLanguage: String { didSet { d.set(targetLanguage, forKey: "targetLanguage") } }
    /// Additional languages translated in the same job (multi-subtitle output: Movie.ko.srt, Movie.en.srt, …).
    @Published var extraTargetLanguages: [String] { didSet { d.set(extraTargetLanguages, forKey: "extraTargetLanguages") } }
    @Published var glossary: String { didSet { d.set(glossary, forKey: "glossary") } }
    @Published var translationStyle: String { didSet { d.set(translationStyle, forKey: "translationStyle") } }
    @Published var makeBilingual: Bool { didSet { d.set(makeBilingual, forKey: "makeBilingual") } }
    @Published var translateBatchSize: Int { didSet { d.set(translateBatchSize, forKey: "translateBatchSize") } }

    // Support / Donation links (editable in Settings › 일반)
    @Published var sponsorGitHubURL: String { didSet { d.set(sponsorGitHubURL, forKey: "sponsorGitHubURL") } }
    @Published var sponsorCoffeeURL: String { didSet { d.set(sponsorCoffeeURL, forKey: "sponsorCoffeeURL") } }

    // Library / privacy
    @Published var blurThumbnails: Bool { didSet { d.set(blurThumbnails, forKey: "blurThumbnails") } }
    @Published var requireUnlock: Bool { didSet { d.set(requireUnlock, forKey: "requireUnlock") } }
    @Published var pauseOnDeactivate: Bool { didSet { d.set(pauseOnDeactivate, forKey: "pauseOnDeactivate") } }
    @Published var hoverPreview: Bool { didSet { d.set(hoverPreview, forKey: "hoverPreview") } }
    @Published var gridSize: Double { didSet { d.set(gridSize, forKey: "gridSize") } }
    @Published var subtitleFontSize: Double { didSet { d.set(subtitleFontSize, forKey: "subtitleFontSize") } }
    @Published var subtitleStyle: SubtitleStyle { didSet { d.set(subtitleStyle.rawValue, forKey: "subtitleStyle") } }
    /// Playing a video with no subtitle starts making one, shown provisionally until it is finished.
    @Published var autoTranscribeOnPlay: Bool { didSet { d.set(autoTranscribeOnPlay, forKey: "autoTranscribeOnPlay") } }
    /// Real-time captions in the target language (e.g. Korean) via Apple on-device translation.
    @Published var liveTranslateToTarget: Bool { didSet { d.set(liveTranslateToTarget, forKey: "liveTranslateToTarget") } }
    /// Language real-time captions are translated into ("" = the main translation language).
    @Published var liveTargetLanguage: String { didSet { d.set(liveTargetLanguage, forKey: "liveTargetLanguage") } }
    /// Show the original line under the translated one.
    @Published var liveShowOriginal: Bool { didSet { d.set(liveShowOriginal, forKey: "liveShowOriginal") } }
    /// Also make an SDH subtitle ("Movie.ko.sdh.srt") with [음악] / [웃음] / [박수]; off = dialogue only, the old behavior.
    @Published var soundEventTags: Bool { didSet { d.set(soundEventTags, forKey: "soundEventTags") } }

    init() {
        let d = UserDefaults.standard
        func s(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }
        func b(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
        func i(_ k: String, _ def: Int) -> Int { d.object(forKey: k) == nil ? def : d.integer(forKey: k) }
        func dbl(_ k: String, _ def: Double) -> Double { d.object(forKey: k) == nil ? def : d.double(forKey: k) }

        ffmpegPath = s("ffmpegPath", "")
        whisperPath = s("whisperPath", "")
        libwhisperPath = s("libwhisperPath", "")
        libmpvPath = s("libmpvPath", "")
        extraModelDir = s("extraModelDir", "")
        let prof = HardwareProfile(rawValue: s("hardwareProfile", "")) ?? HardwareProfile.recommended
        hasCompletedSetup = b("hasCompletedSetup", false)
        hardwareProfile = prof
        ImageCache.shared.applyLimits(count: prof.imageCacheCount, costMB: prof.imageCacheMB)
        preset = TranscribePreset(stored: s("preset", "")) ?? prof.defaultPreset
        modelOverride = s("modelOverride", "")
        sourceLanguage = s("sourceLanguage", "auto")
        threads = i("threads", prof.defaultThreads)
        whisperConcurrency = max(0, min(3, i("whisperConcurrency", 0)))
        enableTranslation = b("addonTranslation", true)
        enableAdCut = b("addonAdCut", false)
        autoCutAdsAfterTranscribe = b("addonAutoCutAds", false)
        useAIForAdCut = b("addonAdCutAI", false)
        enableCloudAI = b("addonCloudAI", false)
        let savedUseGPU = b("whisperUseGPU", false)
        let savedGPUMode = WhisperGPUMode(stored: s("whisperGPUMode", "")) ?? (savedUseGPU ? .assisted : .cpuOnly)
        whisperGPUMode = savedGPUMode
        useGPU = savedGPUMode.usesGPU
        whisperGPUDeviceIndex = i("whisperGPUDeviceIndex", -1)
        useNeuralVAD = b("addonNeuralVAD", false)
        useResidentEngine = b("addonResidentEngine", Tools.libwhisper != nil)
        useMPV = b("addonUseMPV", PlayerFactory.mpvAvailable)
        whisperPriority = WhisperExecutionPriority(stored: s("whisperPriority", "")) ?? .normal
        useSmartVAD = b("useSmartVAD", true)
        filterHallucinations = b("filterHallucinations", true)
        dialogueBoost = b("dialogueBoost", false)
        lineLength = i("lineLength", 0)
        audioTrack = i("audioTrack", 0)
        initialPrompt = s("initialPrompt", "")
        saveSidecar = b("saveSidecar", true)
        pauseJobsWhilePlaying = b("pauseJobsWhilePlaying", prof != .high)
        autoTranslateAfterTranscribe = b("autoTranslate", false)
        watchFolders = b("watchFolders", true)
        watchedFolderPaths = d.stringArray(forKey: "watchedFolderPaths") ?? []
        autoTranscribeNewFiles = b("autoTranscribeNewFiles", false)
        notifyOnJobComplete = b("notifyOnJobComplete", true)
        autoTranscribeOnAddFolder = b("autoTranscribeOnAddFolder", true)
        autoPlayNext = b("autoPlayNext", true)
        preventSleepDuringJobs = b("preventSleepDuringJobs", true)
        // 예전에 저장된 "ollama" 값은 더 이상 없으므로 온디바이스로 돌아갑니다.
        translationProvider = TranslationProvider(rawValue: s("translationProvider", "")) ?? .onDevice
        openAIBaseURL = s("openAIBaseURL", "https://api.openai.com/v1")
        openAIModel = s("openAIModel", "")
        // 처음 설치한 Mac에서는 화면 언어를 번역 언어로 정해 저장하고, 전부터 쓰던 Mac은 예전 기본값(한국어)을 유지합니다.
        if d.object(forKey: "targetLanguage") == nil && d.object(forKey: "hasCompletedSetup") == nil {
            d.set(AppLanguage.defaultTranslationTarget(among: languageOptions.map(\.code)), forKey: "targetLanguage")
        }
        targetLanguage = s("targetLanguage", "ko")
        extraTargetLanguages = (d.stringArray(forKey: "extraTargetLanguages") ?? [])
        glossary = s("glossary", "")
        translationStyle = s("translationStyle", L("자연스러운 구어체, 자막에 맞게 간결하게"))
        makeBilingual = b("makeBilingual", true)
        translateBatchSize = i("translateBatchSize", 12)
        blurThumbnails = b("blurThumbnails", false)
        requireUnlock = b("requireUnlock", false)
        pauseOnDeactivate = b("pauseOnDeactivate", false)
        hoverPreview = b("hoverPreview", true)
        gridSize = dbl("gridSize", 220)
        subtitleFontSize = dbl("subtitleFontSize", 28)
        subtitleStyle = SubtitleStyle(rawValue: s("subtitleStyle", "")) ?? .outline
        autoTranscribeOnPlay = b("autoTranscribeOnPlay", true)
        liveTranslateToTarget = b("liveTranslateToTarget", true)
        liveTargetLanguage = s("liveTargetLanguage", "")
        liveShowOriginal = b("liveShowOriginal", false)
        soundEventTags = b("soundEventTags", false)
        sponsorGitHubURL = s("sponsorGitHubURL", "https://github.com/sponsors/samheuk7")
        let savedCoffeeURL = s("sponsorCoffeeURL", "https://buymeacoffee.com/sanbeom")
        if savedCoffeeURL == "https://buymeacoffee.com/samheuk7" {
            sponsorCoffeeURL = "https://buymeacoffee.com/sanbeom"
            d.set("https://buymeacoffee.com/sanbeom", forKey: "sponsorCoffeeURL")
        } else {
            sponsorCoffeeURL = savedCoffeeURL
        }
    }

    /// Current effective 1-click CPU power mode (independent of the optional GPU toggle).
    var activePowerMode: PowerMode {
        switch whisperPriority {
        case .eco, .background: return .eco
        case .normal: return .balancedCPU
        case .highPerformance: return .maxCPU
        }
    }

    /// Applies a 1-click CPU power/performance preset without forcing GPU on or off.
    func applyPowerMode(_ mode: PowerMode) {
        switch mode {
        case .eco:
            whisperPriority = .eco
            threads = max(2, min(4, Tools.physicalCPUCount / 2))
            pauseJobsWhilePlaying = true
        case .balancedCPU:
            whisperPriority = .normal
            threads = hardwareProfile.defaultThreads
            pauseJobsWhilePlaying = (hardwareProfile != .high)
            preventSleepDuringJobs = true
        case .maxCPU:
            whisperPriority = .highPerformance
            threads = Tools.physicalCPUCount
            pauseJobsWhilePlaying = (hardwareProfile != .high)
            preventSleepDuringJobs = true
        }
    }

    /// Applies a hardware profile's tuned defaults (CPU-primary by default; GPU assist remains opt-in).
    func applyHardwareProfile(_ profile: HardwareProfile) {
        hardwareProfile = profile
        threads = profile.defaultThreads
        preset = profile.defaultPreset
        pauseJobsWhilePlaying = (profile != .high)
        if profile == .low {
            whisperGPUMode = .cpuOnly
            useGPU = false
        }
    }

    var translationModel: String {
        switch translationProvider {
        case .onDevice: return "apple-ondevice"
        case .openai: return openAIModel
        }
    }

    /// External AI host that subtitle text is sent to (nil if the address can't be parsed).
    var cloudAIHost: String? {
        URL(string: openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host
    }

    /// True when the OpenAI-compatible server runs on this Mac (LM Studio, Ollama …), so nothing leaves it.
    var cloudAIIsLocal: Bool {
        guard let host = cloudAIHost?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".localhost")
    }

    /// API key lives in the Keychain, read only when needed.
    var openAIKey: String {
        get { Keychain.get("openai-api-key") }
        set { Keychain.set("openai-api-key", newValue); objectWillChange.send() }
    }

    /// Primary target first, then extra targets (deduplicated, order preserved).
    var allTargetLanguages: [String] {
        var seen = Set<String>()
        return ([targetLanguage] + extraTargetLanguages).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// "한국어" or "한국어 외 2개" for compact badges.
    /// The language real-time captions are translated into.
    var liveTarget: String {
        if !liveTargetLanguage.isEmpty { return liveTargetLanguage }
        return targetLanguage.isEmpty ? "ko" : targetLanguage
    }

    var targetLanguagesLabel: String {
        let all = allTargetLanguages
        guard let first = all.first else { return "" }
        return all.count == 1 ? languageName(first) : L("\(languageName(first)) 외 \(all.count - 1)개")
    }

    /// How many target languages may translate concurrently. Apple on-device translation runs on CPU
    /// on Intel Macs, so scale with physical cores; network/LLM engines stay sequential.
    var multiTranslateConcurrency: Int {
        guard translationProvider == .onDevice else { return 1 }
        switch hardwareProfile {
        case .low: return 1
        case .standard: return 2
        case .high: return max(2, min(3, Tools.physicalCPUCount / 2))
        }
    }

    func translateOptions(source: String, target: String? = nil, batchSize: Int? = nil) -> TranslateOptions {
        let baseURL: String
        switch translationProvider {
        case .onDevice: baseURL = ""
        case .openai: baseURL = openAIBaseURL
        }
        return TranslateOptions(
            provider: translationProvider,
            baseURL: baseURL,
            apiKey: translationProvider == .openai ? openAIKey : "",
            model: translationModel,
            source: source, target: target ?? targetLanguage, style: translationStyle,
            glossary: glossaryPairs, batchSize: batchSize ?? translateBatchSize
        )
    }

    func addWatchedFolder(_ url: URL) {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard !path.isEmpty, !watchedFolderPaths.contains(path) else { return }
        watchedFolderPaths.append(path)
    }

    func removeWatchedFolder(_ path: String) {
        watchedFolderPaths.removeAll { $0 == path }
    }

    func toggleWatchedFolder(_ path: String) {
        if watchedFolderPaths.contains(path) { removeWatchedFolder(path) }
        else { watchedFolderPaths.append(path) }
    }

    /// Parses "원문 = 번역" lines into pairs.
    var glossaryPairs: [(String, String)] {
        glossary.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            return (parts[0], parts[1])
        }
    }
}

/// How the player draws subtitles. Box styles stay readable on bright or busy scenes.
enum SubtitleStyle: String, CaseIterable, Identifiable {
    case outline, box, highContrast
    var id: String { rawValue }
    var label: String {
        switch self {
        case .outline: return L("외곽선 (기본)")
        case .box: return L("반투명 배경 상자")
        case .highContrast: return L("고대비 (노란 글씨 · 검은 상자)")
        }
    }
}
