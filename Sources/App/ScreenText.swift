import Foundation
import Vision
import NaturalLanguage
import CoreGraphics
import AppKit
#if canImport(Translation)
import Translation
#endif

/// One piece of text found in the picture, with its translation.
struct ScreenTextItem: Identifiable, Equatable {
    let id = UUID()
    /// Where it is in the picture: 0…1, origin top-left.
    var rect: CGRect
    var original: String
    var translated: String
}

/// Reads text that appears in the video picture (signs, titles, burned-in captions, messages on a phone…)
/// with Apple's on-device text recognition and translates it with on-device translation.
/// Runs about every 2 seconds while playing, once after pausing or seeking.
@MainActor
final class ScreenTextReader {
    private let settings: AppSettings
    private let onItems: ([ScreenTextItem]) -> Void
    private let onProblem: (String) -> Void
    private var loop: Task<Void, Never>?
    private var position = 0.0
    private var playing = false
    private var lastRead: Double = -100
    private var videoPath: String
    /// Language spoken in the video, a hint for which scripts to look for ("auto" = any).
    var spokenLanguage = "auto"
    private var translations: [String: String] = [:]
    private var sessions: [String: AnyObject] = [:]
    private var missingPacks: Set<String> = []

    init(videoPath: String, settings: AppSettings, onItems: @escaping ([ScreenTextItem]) -> Void,
         onProblem: @escaping (String) -> Void) {
        self.videoPath = videoPath
        self.settings = settings
        self.onItems = onItems
        self.onProblem = onProblem
    }

    func update(position: Double, playing: Bool) {
        // A jump (seek) reads the new spot at once.
        if abs(position - self.position) > 3 { lastRead = -100 }
        self.position = position
        self.playing = playing
        if loop == nil { loop = Task { [weak self] in await self?.run() } }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func run() async {
        let frameURL = FileManager.default.temporaryDirectory.appendingPathComponent("strix-screen-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: frameURL) }
        while !Task.isCancelled {
            let due = playing ? abs(position - lastRead) >= 2 : abs(position - lastRead) >= 0.2
            guard due else {
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            let t = position
            lastRead = t
            guard await Thumbnailer.frame(of: videoPath, at: t, width: 1280, to: frameURL),
                  let image = NSImage(contentsOf: frameURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let lines = await Self.recognize(image, hint: spokenLanguage)
            if Task.isCancelled { break }
            let items = await translate(lines)
            if Task.isCancelled { break }
            // Moved far while reading: this frame is stale.
            if abs(position - t) > 4 { continue }
            onItems(items)
        }
    }

    // MARK: Recognition

    /// Vision text recognition. Lines with too little confidence or no letters are dropped.
    nonisolated static func recognize(_ image: CGImage, hint: String) async -> [(text: String, rect: CGRect)] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.minimumTextHeight = 0.015
                let hints: [String: [String]] = [
                    "ja": ["ja-JP", "en-US"], "zh": ["zh-Hans", "zh-Hant", "en-US"], "ko": ["ko-KR", "en-US"],
                ]
                if let langs = hints[hint] {
                    request.recognitionLanguages = langs
                } else if #available(macOS 13.0, *) {
                    request.automaticallyDetectsLanguage = true
                }
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                try? handler.perform([request])
                let found: [(String, CGRect)] = (request.results ?? []).compactMap { obs in
                    guard let best = obs.topCandidates(1).first, best.confidence >= 0.5 else { return nil }
                    let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard text.count >= 2, text.contains(where: { $0.isLetter }) else { return nil }
                    let b = obs.boundingBox   // origin bottom-left
                    return (text, CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
                }
                cont.resume(returning: found)
            }
        }
    }

    // MARK: Translation

    private var target: String { settings.liveTarget }

    private func translate(_ lines: [(text: String, rect: CGRect)]) async -> [ScreenTextItem] {
        var items: [ScreenTextItem] = []
        var pending: [String: [Int]] = [:]   // source language → item indexes still to translate
        for line in lines {
            let source = Self.language(of: line.text)
            // Already in the language captions are shown in: nothing to do.
            if SubtitleDedup.normLang(source) == SubtitleDedup.normLang(target) { continue }
            items.append(ScreenTextItem(rect: line.rect, original: line.text, translated: translations[line.text] ?? ""))
            if translations[line.text] == nil, !source.isEmpty { pending[source, default: []].append(items.count - 1) }
        }
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            for (source, indexes) in pending {
                guard let session = await session(from: source) else { continue }
                let requests = indexes.map { TranslationSession.Request(sourceText: items[$0].original, clientIdentifier: "\($0)") }
                guard let responses = try? await session.translations(from: requests) else { continue }
                for r in responses {
                    guard let i = r.clientIdentifier.flatMap(Int.init), i < items.count else { continue }
                    items[i].translated = r.targetText
                    translations[items[i].original] = r.targetText
                }
            }
        }
        #endif
        if translations.count > 2000 { translations.removeAll() }
        return items.filter { !$0.translated.isEmpty }
    }

    #if canImport(Translation)
    @available(macOS 26.0, *)
    private func session(from source: String) async -> TranslationSession? {
        let key = "\(source)>\(target)"
        if let s = sessions[key] as? TranslationSession { return s }
        if missingPacks.contains(key) { return nil }
        let availability = LanguageAvailability()
        let supported = await availability.supportedLanguages
        let from = OnDeviceTranslationHelper.resolveLocaleLanguage(for: source, in: supported)
        let to = OnDeviceTranslationHelper.resolveLocaleLanguage(for: target, in: supported)
        guard await availability.status(from: from, to: to) == .installed else {
            missingPacks.insert(key)
            onProblem(L("화면 글자: \(languageName(source)) → \(languageName(target)) 번역 언어팩이 없습니다. 설정 > 번역에서 다운로드할 수 있습니다."))
            return nil
        }
        let s = TranslationSession(installedSource: from, target: to)
        sessions[key] = s
        return s
    }
    #endif

    /// The language a short piece of text is written in ("" when unsure).
    nonisolated static func language(of text: String) -> String {
        let r = NLLanguageRecognizer()
        r.processString(text)
        guard let lang = r.dominantLanguage, lang != .undetermined else { return "" }
        let code = lang.rawValue
        return code.hasPrefix("zh") ? "zh" : code
    }
}
