import Foundation
import Testing
@testable import StrixCore

struct LocalizationTests {
    private static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")

    private static func table(_ language: String) -> [String: String] {
        StringTables.load(resources.appendingPathComponent("\(language).lproj/Localizable.strings")) ?? [:]
    }

    private static var languages: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: resources.path)) ?? [])
            .filter { $0.hasSuffix(".lproj") && $0 != "ko.lproj" }.map { String($0.dropLast(6)) }.sorted()
    }

    @Test func interpolatedTextBecomesNumberedKey() {
        let text: LocalizedText = "영상 \(3)개의 자막 \("a{1}")개"
        #expect(text.key == "영상 {1}개의 자막 {2}개")
        #expect(text.values == ["3", "a{1}"])
        let sync: LocalizedText = "싱크 \(0.5, specifier: "%+.1f")초"
        #expect(sync.values == ["+0.5"])
    }

    @Test func fillReordersValuesAndLeavesOtherBracesAlone() {
        #expect(StringTables.fill("{2} → {1}", ["a", "b"]) == "b → a")
        #expect(StringTables.fill("{1}{2}", ["{2}", "x"]) == "{2}x")
        #expect(StringTables.fill("{} {9} {1", ["a"]) == "{} {9} {1")
    }

    @Test func missingTextFallsBackToEnglishThenSource() {
        let tables = StringTables(tables: [["저장": "Sichern"], ["저장": "Save", "취소": "Cancel"]])
        #expect(tables.text("저장") == "Sichern")
        #expect(tables.text("취소") == "Cancel")
        #expect(tables.text("없는 문구") == "없는 문구")
    }

    @Test(arguments: [("en", "en"), ("en-GB", "en"), ("ko", "ko"), ("ja", "ja"), ("zh-Hans", "zh"), ("zh-Hant", "zh-Hant"),
                      ("zh_TW", "zh-Hant"), ("zh-HK", "zh-Hant"), ("pt-BR", "pt"), ("fi", "en")])
    func firstTranslationTargetFollowsAppLanguage(app: String, target: String) {
        let codes = ["ko", "ja", "en", "zh", "zh-Hant", "pt"]
        #expect(AppLanguage.defaultTranslationTarget(among: codes, appLanguage: app) == target)
    }

    @Test func everyLanguageHasTheSameTextsAsEnglish() {
        let english = Self.table("en")
        #expect(!english.isEmpty)
        for language in Self.languages {
            #expect(Set(Self.table(language).keys) == Set(english.keys), "\(language)")
        }
    }

    @Test func shownTextsHaveNoFullStopsOrMiddleDots() {
        for (text, expected) in [
            ("태그·별점·자막은 유지됩니다.", "태그, 별점, 자막은 유지됩니다"),
            ("내장 엔진 · {1}", "내장 엔진, {1}"),
            (" · 실패: ", ", 실패: "),
            ("· {1}회 재생", "{1}회 재생"),
            ("옮깁니다. 되돌릴 수 있습니다. (다음부터)", "옮깁니다\n되돌릴 수 있습니다\n(다음부터)"),
            ("옮기지 못했습니다.\n", "옮기지 못했습니다\n"),
            ("1. 하드웨어 (선택)", "1) 하드웨어 (선택)"),
            ("여유 메모리 %.1fGB, ffmpeg 7.1 (.bin)", "여유 메모리 %.1fGB, ffmpeg 7.1 (.bin)"),
            ("점(.)으로 시작", "점(.)으로 시작"),
            ("파일 검색 중...", "파일 검색 중..."),
            ("Wähle „Werkzeuge“. Dann „Laden“.", "Wähle „Werkzeuge“\nDann „Laden“"),
            ("Several (e.g. gpt) work. Try it.", "Several (e.g. gpt) work\nTry it"),
        ] { #expect(PlainMarks.make(text, comma: ", ") == expected) }
        #expect(PlainMarks.make("字幕・翻訳です。次。", comma: "、") == "字幕、翻訳です\n次")
        #expect(PlainMarks.withoutStops("The file “a·b.mp4” couldn’t be opened. Try again.") == "The file “a·b.mp4” couldn’t be opened\nTry again")
        // 끼워 넣은 값의 점은 그대로
        #expect(L("파일 · \("a·b. c.srt")") == "파일, a·b. c.srt")
    }

    @Test func everyShownTextKeepsItsPlaceholders() {
        for language in Self.languages {
            for text in Self.table(language).values {
                let shown = PlainMarks.make(text, comma: ", ")
                #expect(!shown.contains("·") && !shown.contains("。"), "\(language): \(text)")
                #expect(!shown.hasSuffix(".") || shown.hasSuffix("..."), "\(language): \(text)")
                #expect(shown.filter { $0 == "{" }.count == text.filter { $0 == "{" }.count, "\(language): \(text)")
            }
        }
    }
}
