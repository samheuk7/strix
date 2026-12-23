import Foundation
import CryptoKit

// MARK: - Hardware Profile (Auto-detected or chosen at setup)

enum HardwareProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case low = "저사양"
    case standard = "기본형"
    case high = "고사양"

    var id: String { rawValue }
    /// 화면에 보이는 이름 (rawValue는 저장값이라 번역하지 않음)
    var label: String { L(key: rawValue) }

    static var recommended: HardwareProfile {
        let cores = Tools.physicalCPUCount
        let ramGB = Tools.physicalMemoryGB
        if ramGB <= 10 || cores <= 4 { return .low }
        if ramGB <= 20 || cores <= 6 { return .standard }
        return .high
    }

    var subtitle: String {
        switch self {
        case .low: return L("2019 MBP 13\"/14\" 기본형급 (4코어 · 8GB RAM)")
        case .standard: return L("2019 MBP 16\" 기본형급 (6코어 · 16GB RAM)")
        case .high: return L("고성능 Mac (8코어 이상 · 32GB+ RAM)")
        }
    }

    var detail: String {
        switch self {
        case .low: return L("스레드 3 · 60초 분할 · 메모리 상한 1.3GB · 작업 직후 메모리 해제 · 캐시 64MB")
        case .standard: return L("스레드 4~5 · 90초 분할 · 경량 우선(2.7GB 이하) · 30초 후 메모리 해제 · 캐시 100MB")
        case .high: return L("물리코어−1 스레드 · 150초 분할 · 메모리 여유 · 5분 상주 캐시 · 캐시 200MB")
        }
    }

    var defaultThreads: Int {
        let cores = Tools.physicalCPUCount
        switch self {
        case .low: return min(3, max(2, cores - 1))
        case .standard: return min(5, max(2, cores - 1))
        case .high: return max(2, min(12, cores - 1))
        }
    }

    var defaultPreset: TranscribePreset {
        self == .low ? .fast : .balanced
    }

    var preferQuantized: Bool { self != .high }

    var maxModelRAMBytes: Int64 {
        switch self {
        case .low: return 1_300_000_000
        case .standard: return 2_700_000_000
        case .high: return Int64.max
        }
    }

    var maxWindowSeconds: Double {
        switch self {
        case .low: return 60.0
        case .standard: return 90.0
        case .high: return 150.0
        }
    }

    var softSplitSeconds: Double {
        switch self {
        case .low: return 45.0
        case .standard: return 65.0
        case .high: return 90.0
        }
    }

    var residentIdleEvictSeconds: TimeInterval {
        switch self {
        case .low: return 0
        case .standard: return 30
        case .high: return 300
        }
    }

    var imageCacheCount: Int {
        switch self {
        case .low: return 200
        case .standard: return 300
        case .high: return 600
        }
    }

    var imageCacheMB: Int {
        switch self {
        case .low: return 64
        case .standard: return 100
        case .high: return 200
        }
    }

    /// Optimal parallel probe/thumbnail workers during library scan.
    var scanConcurrency: Int {
        switch self {
        case .low: return 2
        case .standard: return 4
        case .high: return max(4, min(8, Tools.physicalCPUCount - 1))
        }
    }

    /// Number of Whisper model contexts kept warm in RAM/VRAM simultaneously (eliminates turbo ↔ kotoba reload thrashing).
    var residentModelCapacity: Int {
        switch self {
        case .low, .standard: return 1
        case .high: return Tools.physicalMemoryGB >= 24 ? 2 : 1
        }
    }

    /// Allows Whisper ASR (Lane 1) and Translation/AdCut (Lane 2) to overlap across batch jobs.
    var enableDualLanePipeline: Bool {
        self != .low
    }

    /// Pass-2 Beam-5 refinement budget per speech window (keeps balanced preset fast while still rescuing low-confidence lines).
    func pass2MaxCandidates(for preset: TranscribePreset) -> Int {
        switch preset {
        case .fast, .max: return 0
        case .balanced: return 2
        case .accurate: return 4
        }
    }

    func pass2ProbThreshold(for preset: TranscribePreset) -> Double {
        switch preset {
        case .balanced: return 0.52
        default: return 0.66
        }
    }
}

// MARK: - Execution Modes

/// 4-tier execution priority controlling OS DispatchQoS, process nice level, and effective CPU thread budget.
enum WhisperExecutionPriority: String, Codable, CaseIterable, Identifiable, Sendable {
    case eco = "절전 (배터리·저소음)"
    case background = "백그라운드 (멀티태스킹)"
    case normal = "균형 (표준 권장)"
    case highPerformance = "최고 성능 (최대 속도)"

    var id: String { rawValue }
    /// 화면에 보이는 이름 (rawValue는 저장값이라 번역하지 않음)
    var label: String { L(key: rawValue) }
    var isLowPriority: Bool { self == .eco || self == .background }

    var dispatchQoS: DispatchQoS {
        switch self {
        case .eco: return .background
        case .background: return .utility
        case .normal: return .userInitiated
        case .highPerformance: return .userInteractive
        }
    }

    var niceValue: Int32 {
        switch self {
        case .eco: return 15
        case .background: return 10
        case .normal: return 0
        case .highPerformance: return -5
        }
    }

    /// Computes effective thread count respecting the chosen performance tier.
    func effectiveThreads(base: Int) -> Int {
        let cores = Tools.physicalCPUCount
        switch self {
        case .eco:
            return max(2, min(base, min(3, max(2, cores / 2))))
        case .background:
            return max(2, min(base, max(2, cores - 2)))
        case .normal:
            return max(2, min(base, max(2, cores - 1)))
        case .highPerformance:
            return max(base, cores)
        }
    }

    var description: String {
        switch self {
        case .eco:
            return L("최저 우선순위(.background · 스레드 제한)로 발열과 팬 소음을 최소화합니다.")
        case .background:
            return L("낮은 우선순위(.utility · 여유 2코어)로 다른 앱과 쾌적하게 멀티태스킹합니다.")
        case .normal:
            return L("표준 고속 우선순위(.userInitiated · UI용 1코어 여유)로 속도와 반응성 균형을 맞춥니다 (권장).")
        case .highPerformance:
            return L("최상위 우선순위(.userInteractive · 물리 코어 100% 투입)로 최대 속도로 처리합니다.")
        }
    }

    init?(stored: String) {
        if let p = WhisperExecutionPriority(rawValue: stored) { self = p; return }
        switch stored {
        case "일반 (최고 속도)": self = .normal
        case "백그라운드 (절전·멀티태스킹)": self = .background
        default: return nil
        }
    }
}

/// 1-click CPU power & thermal performance preset (CPU is always the main engine; GPU is a separate opt-in toggle).
enum PowerMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case eco = "절전"
    case balancedCPU = "균형"
    case maxCPU = "최고 성능"

    var id: String { rawValue }
    /// 화면에 보이는 이름 (rawValue는 저장값이라 번역하지 않음)
    var label: String { L(key: rawValue) }

    var symbolName: String {
        switch self {
        case .eco: return "leaf.fill"
        case .balancedCPU: return "cpu"
        case .maxCPU: return "flame.fill"
        }
    }

    var subtitle: String {
        switch self {
        case .eco: return L("저소음 · 배터리 절약 · 스레드 제한")
        case .balancedCPU: return L("기본 권장 · CPU 주력 고속 처리 · 쾌적한 반응성")
        case .maxCPU: return L("물리 코어 100% 투입 · 최대 CPU 처리량")
        }
    }
}

/// Metal GPU acceleration policy for speech recognition (CPU-primary by default; GPU is opt-in).
enum WhisperGPUMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case cpuOnly = "CPU 전용"
    case assisted = "보조 GPU 가속"
    case fullGPU = "전체 GPU 가속"

    var id: String { rawValue }
    var usesGPU: Bool { self != .cpuOnly }
    var allowsCPUFallback: Bool { self == .assisted }

    var displayLabel: String {
        switch self {
        case .cpuOnly: return L("CPU 주력 (기본)")
        case .assisted: return L("GPU 보조 (선택)")
        case .fullGPU: return L("GPU 최대 (선택)")
        }
    }

    var description: String {
        switch self {
        case .cpuOnly:
            return L("CPU 주력으로 처리합니다 (기본 권장 · 저발열·저전력 · 외장 GPU 미사용).")
        case .assisted:
            return L("선택 옵션: Metal GPU를 보조 가속으로 활용하며, 메모리 부족이나 오류 시 자동으로 CPU로 안전 전환합니다.")
        case .fullGPU:
            return L("선택 옵션: Metal GPU 가속을 최대로 사용합니다 (전원 연결 시 고부하 배치용).")
        }
    }

    init?(stored: String) {
        if let m = WhisperGPUMode(rawValue: stored) { self = m; return }
        switch stored {
        case "보조 GPU (자동 폴백)": self = .assisted
        case "GPU 우선": self = .fullGPU
        default: return nil
        }
    }
}

struct MetalGPUDeviceInfo: Identifiable, Hashable, Sendable {
    var id: Int { index }
    var index: Int
    var name: String
    var isLowPower: Bool
    var vramBytes: UInt64

    var label: String {
        let kind = isLowPower ? L("내장") : L("외장")
        if vramBytes > 0 {
            let gb = Double(vramBytes) / 1_073_741_824.0
            return String(format: "%@ (%@ · %.1fGB)", name, kind, gb)
        }
        return "\(name) (\(kind))"
    }
}

enum WhisperBackendKind: String, Codable, Hashable, Sendable {
    case libwhisperCPU = "내장 엔진 (CPU)"
    case libwhisperMetal = "내장 엔진 (Metal)"
    case cliCPU = "외부 엔진 (CPU)"
    case cliMetal = "외부 엔진 (Metal)"

    var isInProcess: Bool { self == .libwhisperCPU || self == .libwhisperMetal }
    var usesGPU: Bool { self == .libwhisperMetal || self == .cliMetal }
}

// MARK: - Models

struct WhisperModel: Identifiable, Hashable, Sendable {
    enum Quantization: String, Codable, Hashable, Sendable {
        case f16 = ""
        case q8_0 = "q8_0"
        case q5_1 = "q5_1"
        case q5_0 = "q5_0"
        case q4_1 = "q4_1"
        case q4_0 = "q4_0"
        case other = "quant"

        var isQuantized: Bool { self != .f16 }
    }

    var id: String { url.path }
    var url: URL
    var name: String
    var family: String      // tiny base small medium turbo large-v3 large kotoba other
    var quant: Quantization
    var englishOnly: Bool
    var bytes: Int64
    var hasCoreML: Bool

    var estimatedRAM: Int64 {
        // ggml weights + runtime KV/encoder workspace overhead (~1.35x + 256MB)
        Int64(Double(bytes) * 1.35) + 256 * 1024 * 1024
    }

    var label: String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let fam: String
        switch family {
        case "kotoba": fam = L("Kotoba (일본어 특화)")
        case "turbo": fam = "large-v3-turbo"
        default: fam = family
        }
        let q = quant.isQuantized ? " \(quant.rawValue)" : ""
        let en = englishOnly ? L(" (영어 전용)") : ""
        return "\(fam)\(q)\(en) · \(size)"
    }
}

struct VADModel: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    var url: URL
    var name: String
    var bytes: Int64
}

// MARK: - Timeline & Transcript Intermediate Types

/// A single contiguous interval [start, end) on the original video timeline.
/// Unlike stitched chunks, every window preserves exact 1:1 timeline coordinates (t_orig = window.start + t_local).
struct SpeechWindow: Codable, Hashable, Sendable {
    var index: Int
    var start: Double
    var end: Double
    /// True if preceded by a long silence (> 2s) or start of file; clears cross-scene text context.
    var resetContext: Bool

    var duration: Double { max(0, end - start) }
}

// MARK: - Options & Results

struct DecodeConfig: Codable, Hashable, Sendable {
    var language: String          // "auto" or ISO 639-1 code
    var threads: Int
    var beam: Int
    var maxContext: Int = 64
    var noContext: Bool = false
    var prompt: String = ""
    var carryInitialPrompt: Bool = true
    var suppressNonSpeech: Bool = true
    var noSpeechThold: Float = 0.60
    var entropyThold: Float = 2.40
    var logprobThold: Float = -1.00
    var vadModelPath: String? = nil
    var priority: WhisperExecutionPriority = .normal
    /// Encoder window in frames (50 per second). 0 = whisper's full 30 s window. Short pieces of audio
    /// (real-time captions) set this to their own length, so the encoder doesn't work on 30 s of padding.
    var audioContext: Int = 0
}

struct TranscribeOptions: Codable, Hashable, Sendable {
    var preset: TranscribePreset = .balanced
    var modelPath: String = ""     // explicit override; empty = auto-select after language detection
    var language: String = "auto"  // "auto" or ISO code
    var threads: Int = 4
    var beam: Int = 1
    var smartVAD: Bool = true
    var filterHallucinations: Bool = true
    var prompt: String = ""
    var audioTrack: Int = 0
    var dialogueBoost: Bool = false
    var lineLength: Int = 0        // 0 = automatic per language
    var useGPU: Bool = false       // opt-in Metal GPU acceleration (default: CPU)
    var gpuMode: WhisperGPUMode = .cpuOnly
    var gpuDeviceIndex: Int = -1   // -1 = automatic default GPU, 0+ = explicit Metal device index
    var useNeuralVAD: Bool = false // opt-in neural VAD add-on (default: built-in vDSP VAD)
    var useResidentEngine: Bool = true
    var hardwareProfile: HardwareProfile = .recommended
    var priority: WhisperExecutionPriority = .normal
    /// Keep non-speech sound tags ([음악], [웃음] …) instead of suppressing them.
    var soundTags: Bool = false

    func cacheKey(resolvedModelPath: String, resolvedLanguage: String, usesGPU: Bool) -> String {
        var s = "\(resolvedModelPath)|\(resolvedLanguage)|\(beam)|\(smartVAD)|\(dialogueBoost)|\(prompt)|\(audioTrack)"
        // Different decoding, so different checkpoints.
        if soundTags { s += "|soundTags" }
        // GPU and CPU results are kept apart, so windows a GPU got wrong aren't reused after switching to the CPU.
        // (Older checkpoints didn't record which one made them, so they are no longer read.)
        s += usesGPU ? "|gpu" : "|cpu"
        return SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

struct TranscribeProgress: Sendable {
    var fraction: Double
    var message: String
    var eta: Double?
}

struct TranscribeResult: Sendable {
    /// Plain subtitle (dialogue only).
    var cues: [Cue]
    var language: String
    var modelFamily: String
    var backend: WhisperBackendKind
    /// Subtitle for the deaf and hard of hearing ([음악] [웃음] …), when sound tags were requested.
    var sdhCues: [Cue]? = nil
    /// Set when the subtitle is probably incomplete (shown on the finished job).
    var warning: String? = nil
}

enum TranscribeError: LocalizedError, Sendable {
    case noModel
    case noWhisper
    case noFFmpeg
    case noAudioTrack
    case audioFailed(String)
    case whisperFailed(String)
    case brokenOutput
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .noModel: return L("음성 인식 모델(.bin)이 설치되어 있지 않습니다. 설정 > 음성 인식의 설치팩에서 다운로드하거나 폴더를 지정하세요.")
        case .noWhisper: return L("내장 또는 외부 음성 인식 엔진을 찾을 수 없습니다. 설정 > 도구에서 경로를 확인하세요.")
        case .noFFmpeg: return L("ffmpeg를 찾을 수 없습니다.")
        case .noAudioTrack: return L("영상에 오디오 트랙이 없습니다.")
        case .audioFailed(let s): return L("오디오 추출 실패: \(s)")
        case .whisperFailed(let s): return L("음성 인식 실패: \(s)")
        case .brokenOutput: return L("음성 인식 결과가 깨져서 자막을 저장하지 않았습니다. 다시 시도하거나 설정 > 음성 인식에서 다른 모델을 골라 보세요.")
        case .noSpeech: return L("인식된 대사가 없어 자막을 저장하지 않았습니다. 대사가 있는 영상이라면 오디오 트랙과 영상 언어 설정을 확인하세요.")
        }
    }
}
