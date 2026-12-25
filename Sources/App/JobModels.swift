import Foundation
import AppKit
import Combine

// 작업 목록의 자료형: 작업 종류·상태, 진행 공유 플래그, 번역 단계로 넘길 자료

enum JobEngineCategory: String, Codable, Hashable, Sendable {
    case transcribe
    case onDeviceTranslate
    case aiTranslate
    case cutAds

    var title: String {
        switch self {
        case .transcribe: return L("음성 인식")
        case .onDeviceTranslate: return L("온디바이스 번역")
        case .aiTranslate: return L("AI 모델 번역")
        case .cutAds: return L("광고 자르기")
        }
    }

    var symbolName: String {
        switch self {
        case .transcribe: return "waveform"
        case .onDeviceTranslate: return "laptopcomputer"
        case .aiTranslate: return "sparkles"
        case .cutAds: return "scissors"
        }
    }
}

enum JobKind: Codable, Hashable {
    case transcribe(translateAfter: Bool)
    case translate(subtitlePath: String, sourceLang: String)
    case cutAds

    var label: String {
        switch self {
        case .transcribe(let t): return t ? L("음성 인식 + 번역") : L("음성 인식")
        case .translate: return L("자막 번역")
        case .cutAds: return L("광고 자르기")
        }
    }
}

enum JobState: String, Codable {
    case queued, running, paused, done, failed, cancelled
    var label: String {
        switch self {
        case .queued: return L("대기")
        case .running: return L("진행 중")
        case .paused: return L("일시정지")
        case .done: return L("완료")
        case .failed: return L("실패")
        case .cancelled: return L("취소됨")
        }
    }
    var isActive: Bool { self == .queued || self == .running || self == .paused }
}

struct Job: Identifiable, Codable, Hashable {
    var id = UUID()
    var videoID: Int64
    var title: String
    var kind: JobKind
    var state: JobState = .queued
    var progress: Double = 0
    var message: String = ""
    var eta: Double?
    var error: String?
    var startedAt: Double?
    var finishedAt: Double?
    var note: String?
    var engineCategory: JobEngineCategory?
    var engineBadge: String?
    /// Translate only into the languages this video has no subtitle in yet (existing files stay as they are).
    var onlyMissing: Bool?
    /// 광고 자르기: 감지한 구간. 사용자가 확인하기 전에는 자르지 않습니다.
    var cuts: [CutCandidate]?
    var cutsApproved: Bool?

    /// 광고 구간을 찾아 놓고 사용자의 확인을 기다리는 중
    var needsCutReview: Bool { kind == .cutAds && state == .done && cutsApproved != true && !(cuts ?? []).isEmpty }
    /// 앱을 다시 열어도 목록에 남길 작업: 끝나지 않은 것, 실패한 것, 확인을 기다리는 것
    var survivesRestart: Bool { state.isActive || state == .failed || needsCutReview }

    var effectiveCategory: JobEngineCategory {
        if let engineCategory { return engineCategory }
        switch kind {
        case .transcribe: return .transcribe
        case .translate: return .onDeviceTranslate
        case .cutAds: return .cutAds
        }
    }
}

extension Notification.Name {
    static let strixSubtitleReady = Notification.Name("strixSubtitleReady")
    /// A provisional cue while a subtitle is being made (object: video id, userInfo["cue"]: Cue).
    static let strixLiveSubtitle = Notification.Name("strixLiveSubtitle")
    /// Making the subtitle stopped (finished, failed or cancelled); object: video id.
    static let strixLiveSubtitleEnded = Notification.Name("strixLiveSubtitleEnded")
}

/// Thread-safe flags shared with background work.
final class SharedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    private var _pid: Int32 = 0
    var value: Bool { get { lock.lock(); defer { lock.unlock() }; return _value } set { lock.lock(); _value = newValue; lock.unlock() } }
    var pid: Int32 { get { lock.lock(); defer { lock.unlock() }; return _pid } set { lock.lock(); _pid = newValue; lock.unlock() } }
}

/// 작업 목록에 보여 줄 순서: 진행 중·멈춤 → 대기 → 끝난 작업(최근 것부터)
enum JobOrdering {
    static func displayOrder(_ list: [Job]) -> [Job] {
        let active = list.filter { $0.state == .running || $0.state == .paused }
        let queued = list.filter { $0.state == .queued }
        let done = list.filter { !$0.state.isActive }.reversed()
        return active + queued + done
    }
}
