import Foundation

struct Video: Identifiable, Hashable {
    var id: Int64
    var rootID: Int64
    var path: String
    var title: String
    var size: Int64
    var mtime: Double
    var added: Double
    var duration: Double
    var width: Int
    var height: Int
    var vcodec: String
    var acodec: String
    var bitrate: Int64
    var audioTracks: Int
    var subTracks: Int
    var qhash: String
    var rating: Int
    var playCount: Int
    var lastPlayed: Double?
    var resumePos: Double
    var note: String
    var missing: Bool
    var probed: Bool
    var thumbVer: Int
    // Derived, filled by LibraryStore
    var tagIDs: Set<Int64> = []
    var subtitleCount: Int = 0

    var url: URL { URL(fileURLWithPath: path) }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var ext: String { (path as NSString).pathExtension.lowercased() }
    var progress: Double { duration > 0 ? min(1, resumePos / duration) : 0 }
    var hasSubtitles: Bool { subtitleCount > 0 || subTracks > 0 }

    var resolutionLabel: String {
        let h = min(width, height) > 0 ? min(width, height) : height
        switch h {
        case 0: return ""
        case 2000...: return "4K"
        case 1300...: return "1440p"
        case 1000...: return "1080p"
        case 700...: return "720p"
        case 470...: return "480p"
        default: return "\(h)p"
        }
    }

    /// Rough quality score used when choosing which duplicate to keep.
    var qualityScore: Double { Double(width * height) * 1_000 + Double(bitrate) / 1_000 + Double(size) / 1e9 }

    init(row r: Row) {
        id = r.int("id"); rootID = r.int("root_id"); path = r.string("path"); title = r.string("title")
        size = r.int("size"); mtime = r.double("mtime"); added = r.double("added"); duration = r.double("duration")
        width = Int(r.int("width")); height = Int(r.int("height")); vcodec = r.string("vcodec"); acodec = r.string("acodec")
        bitrate = r.int("bitrate"); audioTracks = Int(r.int("audio_tracks")); subTracks = Int(r.int("sub_tracks"))
        qhash = r.string("qhash"); rating = Int(r.int("rating")); playCount = Int(r.int("play_count"))
        lastPlayed = r.optDouble("last_played"); resumePos = r.double("resume_pos"); note = r.string("note")
        missing = r.int("missing") != 0; probed = r.int("probed") != 0; thumbVer = Int(r.int("thumb_ver"))
    }
}

struct Tag: Identifiable, Hashable {
    var id: Int64
    var name: String
    var color: String
    var category: String
    var count: Int = 0

    static let categories = ["", "인물", "시리즈", "장르", "제작사"]
}

struct Root: Identifiable, Hashable {
    var id: Int64
    var path: String
    var name: String
}

struct Bookmark: Identifiable, Hashable {
    var id: Int64
    var videoID: Int64
    var time: Double
    var title: String
    var created: Double
}

struct SubtitleFile: Identifiable, Hashable, Sendable {
    var id: Int64
    var videoID: Int64
    var lang: String
    var kind: String   // generated | translated | bilingual | sidecar
    var path: String
    var created: Double
    var model: String

    var kindLabel: String {
        switch kind {
        case "generated": return L("음성 인식 원문")
        case "generated-sdh": return L("음성 인식 원문 (SDH · 소리 표기)")
        case "translated": return L("번역")
        case "bilingual": return L("이중 자막")
        default: return SubtitleIO.isSDH(fileName: fileName) ? L("외부 자막 파일 (SDH)") : L("외부 자막 파일")
        }
    }
    var fileName: String { (path as NSString).lastPathComponent }

    /// Names for the player's subtitle menu. A finished translation is simply that language's subtitle ("한국어");
    /// files that would get the same name are told apart by their file name.
    static func menuLabels(_ files: [SubtitleFile]) -> [Int64: String] {
        func name(_ s: SubtitleFile) -> String {
            s.kind == "translated" ? languageName(s.lang) : "\(languageName(s.lang)) · \(s.kindLabel)"
        }
        let count = Dictionary(grouping: files, by: name).mapValues(\.count)
        return Dictionary(files.map { s in
            let n = name(s)
            return (s.id, count[n, default: 0] > 1 ? "\(n) · \(s.fileName)" : n)
        }, uniquingKeysWith: { a, _ in a })
    }
}


enum SidebarItem: Hashable {
    case all, recent, continueWatching, unwatched, noSubtitles, duplicates, missing
    case root(Int64)
    case folder(String)
    case tag(Int64)
    case transcriptSearch
    case jobs
}

enum SortKey: String, CaseIterable, Identifiable {
    case added = "추가일", title = "이름", duration = "길이", size = "크기", lastPlayed = "최근 재생", resolution = "해상도"
    var id: String { rawValue }
    var label: String { L(key: rawValue) }
}

enum ViewMode: String { case grid, list }

// MARK: - Formatting helpers

enum Fmt {
    static func time(_ s: Double, forceHours: Bool = false) -> String {
        guard s.isFinite, s >= 0 else { return "--:--" }
        let t = Int(s.rounded(.down))
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return (h > 0 || forceHours) ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    private static let dateLock = NSLock()
    private static let cachedDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.locale = AppLanguage.locale
        return f
    }()

    static func date(_ t: Double) -> String {
        dateLock.lock()
        defer { dateLock.unlock() }
        return cachedDateFormatter.string(from: Date(timeIntervalSince1970: t))
    }
    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        if seconds < 60 { return L("약 \(Int(seconds))초 남음") }
        if seconds < 3600 { return L("약 \(Int(seconds / 60))분 남음") }
        return String(format: L("약 %.1f시간 남음"), seconds / 3600)
    }
}


/// 음성 인식과 번역에서 고를 수 있는 언어. 한국어가 아닌 화면에서는 macOS가 아는 언어 이름을 씁니다.
let languageOptions: [(code: String, name: String)] = [("auto", L("자동 감지"))]
    + koreanLanguageNames.map { ($0.code, AppLanguage.isSource ? $0.name : systemLanguageName($0.code)) }

private let koreanLanguageNames: [(code: String, name: String)] = [
    ("ko", "한국어"),
    ("ja", "일본어"),
    ("en", "영어"),
    ("zh", "중국어 (간체)"),
    ("zh-Hant", "중국어 (번체)"),
    ("es", "스페인어"),
    ("fr", "프랑스어"),
    ("de", "독일어"),
    ("it", "이탈리아어"),
    ("pt", "포르투갈어"),
    ("ru", "러시아어"),
    ("ar", "아랍어"),
    ("hi", "힌디어"),
    ("th", "태국어"),
    ("vi", "베트남어"),
    ("id", "인도네시아어"),
    ("nl", "네덜란드어"),
    ("pl", "폴란드어"),
    ("tr", "튀르키예어"),
    ("uk", "우크라이나어"),
]

/// macOS가 화면 언어로 표시하는 언어 이름 ("ko" → 영어 화면에서 "Korean")
private func systemLanguageName(_ code: String) -> String {
    let name = AppLanguage.locale.localizedString(forIdentifier: code == "zh" ? "zh-Hans" : code) ?? code
    return name.prefix(1).uppercased(with: AppLanguage.locale) + name.dropFirst()
}

func languageName(_ code: String) -> String {
    let raw = code.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty || raw == "und" { return L("자동 감지") }
    let lower = raw.lowercased()
    if let hit = languageOptions.first(where: { $0.code.lowercased() == lower }) {
        return hit.name
    }
    guard AppLanguage.isSource else {
        return systemLanguageName(["chs": "zh-Hans", "cht": "zh-Hant"][lower] ?? raw)
    }
    switch lower {
    case "zh-hans", "zh-cn", "chs": return "중국어 (간체)"
    case "zh-tw", "zh-hk", "cht": return "중국어 (번체)"
    case "en-us": return "영어 (미국)"
    case "en-gb": return "영어 (영국)"
    case "ar-ae": return "아랍어"
    case "pt-br": return "포르투갈어"
    default: break
    }
    if let base = lower.split(separator: "-").first.map(String.init),
       let hit = languageOptions.first(where: { $0.code.lowercased() == base }) {
        return hit.name
    }
    return Locale(identifier: "ko_KR").localizedString(forIdentifier: raw) ?? raw
}

/// Normalizes a UI/locale language code into the ISO-639-1 code expected by whisper.cpp (`zh-Hant` -> `zh`, `ar-AE` -> `ar`).
func whisperLanguageCode(_ code: String) -> String {
    let norm = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if norm.isEmpty || norm == "auto" || norm == "und" { return "auto" }
    return norm.split(separator: "-").first.map(String.init) ?? norm
}
