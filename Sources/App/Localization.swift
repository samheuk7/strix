import Foundation

/// 앱 화면에 쓰는 언어. macOS가 Mac의 언어 순서(또는 시스템 설정에서 Strix에만 지정한 언어)와
/// 앱 안의 `*.lproj` 폴더를 비교해 고르고, 맞는 언어가 없으면 `CFBundleDevelopmentRegion`(영어)을 씁니다.
enum AppLanguage {
    /// 성능 측정 보고서는 진행 문구로 단계를 구분하고 한국어로만 쓰므로, 측정 모드는 항상 한국어로 실행함
    static let code: String = CommandLine.arguments.contains { $0.hasPrefix("--perf-") }
        ? "ko" : (Bundle.main.preferredLocalizations.first ?? "ko")

    /// 원문이 한국어이므로 한국어 화면은 번역 표를 거치지 않음
    static let isSource = base(code) == "ko"

    /// 날짜, 숫자, 언어 이름을 표시할 때 쓰는 지역 설정
    static let locale: Locale = {
        if isSource { return Locale(identifier: "ko_KR") }
        return base(Locale.current.identifier) == base(code) ? Locale.current : Locale(identifier: code)
    }()

    static func base(_ identifier: String) -> String {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() } ?? ""
    }

    /// 처음 설치한 Mac에서 기본으로 고를 번역 언어: 화면 언어가 번역 언어 목록에 있으면 그 언어, 없으면 영어
    static func defaultTranslationTarget(among codes: [String], appLanguage: String = AppLanguage.code) -> String {
        let lower = appLanguage.lowercased()
        if lower.hasPrefix("zh") {
            let traditional = ["hant", "-tw", "-hk", "_tw", "_hk"].contains { lower.contains($0) }
            return traditional ? "zh-Hant" : "zh"
        }
        return codes.first { $0 == base(appLanguage) } ?? "en"
    }
}

/// `Localizable.strings` 번역 표. 고른 언어에 문구가 없으면 영어, 영어에도 없으면 한국어 원문을 씁니다.
struct StringTables {
    var tables: [[String: String]]

    static let app = StringTables(tables: AppLanguage.isSource ? [] : [AppLanguage.code, "en"].compactMap { code in
        Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: code)
            .flatMap(load)
    })

    static func load(_ url: URL) -> [String: String]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String]
    }

    func text(_ key: String) -> String {
        for table in tables { if let hit = table[key], !hit.isEmpty { return hit } }
        return key
    }

    /// `{1}`, `{2}` … 자리에 값을 넣음. 번역문에서는 순서를 바꿔 쓸 수 있고, 넣은 값 안의 `{1}`은 다시 바꾸지 않음.
    static func fill(_ template: String, _ values: [String]) -> String {
        guard !values.isEmpty else { return template }
        var out = "", rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let after = rest.index(after: open)
            if let close = rest[after...].firstIndex(of: "}"), let n = Int(rest[after..<close]), values.indices.contains(n - 1) {
                out += values[n - 1]
                rest = rest[rest.index(after: close)...]
            } else {
                out += "{"
                rest = rest[after...]
            }
        }
        return out + rest
    }
}

/// 앱 문구에는 마침표와 가운뎃점을 쓰지 않음. 가운뎃점 자리에는 쉼표를 넣고, 뒤에 문장이 더 있는 마침표는 줄바꿈으로 바꿉니다.
/// 값을 끼워 넣기 전의 문구에만 적용하므로 파일 이름, 주소, 숫자처럼 끼워 넣은 값은 바뀌지 않습니다.
enum PlainMarks {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: String] = [:]
    private static let marks: Set<Character> = ["·", "ㆍ", "・", ".", "。", "।", "۔"]
    private static let openers: Set<Character> = ["(", "（", "[", "“", "‘", "«", "„", "「", "『"]
    private static let closers: Set<Character> = [")", "）", "]", "”", "’", "»", "«", "“", "\"", "」", "』"]
    /// 마침표까지가 한 낱말인 줄임말 (문장 끝이 아님)
    private static let abbreviations: Set<String> = [
        "approx", "min", "max", "sec", "etc", "vs", "ca", "sek", "maks", "usw", "bzw", "bijv", "esim", "ex", "es", "ör",
        "np", "npr", "napr", "např", "pl", "kb", "pr", "f.eks", "t.ex", "e.g", "i.e", "π.χ", "δ", "г", "р", "вкл", "से", "मि", "घं",
    ]

    static func text(_ s: String) -> String {
        guard s.contains(where: marks.contains) else { return s }
        lock.lock()
        defer { lock.unlock() }
        if let hit = known[s] { return hit }
        let made = make(s, comma: comma(for: AppLanguage.base(AppLanguage.code)))
        known[s] = made
        return made
    }

    static func comma(for language: String) -> String {
        switch language {
        case "ja", "zh": return "、"
        case "ar", "fa", "ur": return "، "
        default: return ", "
        }
    }

    /// macOS와 도구가 보낸 문장, 저장해 둔 문구에서 마침표를 뺌. 파일 이름에 들어 있을 수 있는 가운뎃점은 그대로 둡니다.
    static func withoutStops(_ s: String) -> String {
        s.contains(where: marks.contains) ? make(s, comma: nil) : s
    }

    /// `comma`가 nil이면 가운뎃점은 바꾸지 않음
    static func make(_ s: String, comma: String?) -> String {
        let c = Array(s)
        var out = ""
        var i = 0
        func skipSpaces() { while i < c.count, c[i] == " " { i += 1 } }
        while i < c.count {
            let ch = c[i]
            if let comma, ch == "·" || ch == "ㆍ" || ch == "・" {
                while out.last == " " { out.removeLast() }
                i += 1
                skipSpaces()
                if i > 0, !(out.isEmpty && c[0] == ch) { out += comma }
            } else if ch == ".", i > 0, c[..<i].allSatisfy(\.isNumber), i + 1 < c.count, c[i + 1] == " " {
                out += ")"   // 제목 번호: "1. 이름" → "1) 이름"
                i += 1
            } else if ch == "。" || ch == "।" || ch == "۔" || (ch == "." && endsSentence(c, at: i)) {
                i += 1
                while i < c.count, closers.contains(c[i]) { out.append(c[i]); i += 1 }
                let end = i
                skipSpaces()
                if i == c.count { out += String(c[end...]) } else if c[i] != "\n" { out += "\n" }
            } else {
                out.append(ch)
                i += 1
            }
        }
        return out
    }

    private static func endsSentence(_ c: [Character], at i: Int) -> Bool {
        guard i > 0, c[i - 1] != ".", !["(", "（", "["].contains(c[i - 1]) else { return false }
        var next = i + 1
        while next < c.count, closers.contains(c[next]) { next += 1 }
        if next == c.count || c[next] == "\n" { return true }
        guard c[next] == " " else { return false }
        while next < c.count, c[next] == " " { next += 1 }
        let start = (c[..<i].lastIndex { $0.isWhitespace || openers.contains($0) } ?? -1) + 1
        let word = String(c[start..<i]).lowercased()
        // 한 글자 약자, 줄임말
        if word.count == 1, word.first!.isLetter, word.unicodeScalars.allSatisfy({ $0.value < 0x1100 }) { return false }
        if abbreviations.contains(word) { return false }
        return next == c.count || !c[next].isLowercase
    }
}

extension Error {
    /// 화면에 보여 줄 오류 설명 (마침표 없음)
    var shownDescription: String { PlainMarks.withoutStops(localizedDescription) }
}

/// `L("영상 \(count)개")`의 문구. 끼워 넣은 값을 `{1}`, `{2}` …로 바꾼 한국어 원문이 번역 표의 키입니다("영상 {1}개").
struct LocalizedText: ExpressibleByStringInterpolation {
    var key: String
    var values: [String] = []

    init(stringLiteral value: String) { key = value }
    init(stringInterpolation: StringInterpolation) { key = stringInterpolation.key; values = stringInterpolation.values }

    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var values: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) { key.reserveCapacity(literalCapacity + interpolationCount * 3) }
        mutating func appendLiteral(_ literal: String) { key += literal }
        mutating func appendInterpolation<T>(_ value: T) { add(String(describing: value)) }
        mutating func appendInterpolation(_ value: String) { add(value) }
        /// 큰 수는 화면 언어의 방식으로 자릿수를 구분함 (1,234)
        mutating func appendInterpolation(_ value: Int) { add(value.formatted(.number.locale(AppLanguage.locale))) }
        mutating func appendInterpolation(_ value: Double, specifier: String) { add(String(format: specifier, value)) }

        private mutating func add(_ value: String) {
            values.append(value)
            key += "{\(values.count)}"
        }
    }
}

/// 화면 문구를 앱 언어로 바꿈. 새 문구는 `L("한국어 원문")`으로 쓰고 `Resources/*.lproj/Localizable.strings`에 번역을 추가합니다.
/// 빠진 번역은 `scripts/check-localization.py`로 찾습니다.
func L(_ text: LocalizedText) -> String {
    StringTables.fill(PlainMarks.text(StringTables.app.text(text.key)), text.values)
}

/// 실행 중에 정해지는 원문(저장값으로도 쓰는 설정 이름 등)을 앱 언어로 바꿈
func L(key: String) -> String { PlainMarks.text(StringTables.app.text(key)) }
