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
}
