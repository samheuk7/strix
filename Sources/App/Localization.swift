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
    StringTables.fill(StringTables.app.text(text.key), text.values)
}

/// 실행 중에 정해지는 원문(저장값으로도 쓰는 설정 이름 등)을 앱 언어로 바꿈
func L(key: String) -> String { StringTables.app.text(key) }
