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
    /// The items, and the shape of the picture they were found in (as shown: turned upright, with real proportions).
    private let onItems: ([ScreenTextItem], CGSize) -> Void
    private let onProblem: (String) -> Void
    private var loop: Task<Void, Never>?
    private var position = 0.0
    private var playing = false
    private var lastRead: Double = -100
    private var videoPath: String
    /// Language spoken in the video, a hint for which scripts to look for ("auto" = any).
    var spokenLanguage = "auto"
    private var translations: [String: String] = [:]
    /// Sessions to run one after another: one for a direct pair, two when going through English.
    private var sessions: [String: [AnyObject]] = [:]
    private var missingPacks: Set<String> = []
    /// Language pairs whose translation error was already shown (the picture is read again every 2 seconds).
    private var reportedErrors: Set<String> = []

    init(videoPath: String, settings: AppSettings, onItems: @escaping ([ScreenTextItem], CGSize) -> Void,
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
            guard await Thumbnailer.frame(of: videoPath, at: t, width: 1280, asShown: true, to: frameURL),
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
            onItems(items, CGSize(width: image.width, height: image.height))
        }
    }

    // MARK: Recognition

    typealias Line = (text: String, rect: CGRect)

    /// Vision text recognition. Lines with too little confidence or no letters are dropped.
    /// Automatic detection alone misreads short Japanese and other non-Latin text, so the picture is read twice:
    /// for the language spoken in the video (Japanese when unknown) and with automatic detection for the rest.
    nonisolated static func recognize(_ image: CGImage, hint: String) async -> [Line] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                func request() -> VNRecognizeTextRequest {
                    let r = VNRecognizeTextRequest()
                    r.recognitionLevel = .accurate
                    r.usesLanguageCorrection = true
                    r.minimumTextHeight = 0.015
                    return r
                }
                let automatic = request()
                automatic.automaticallyDetectsLanguage = true
                var requests = [automatic]
                let expected = hint == "auto" ? "ja" : hint
                let codes = ((try? automatic.supportedRecognitionLanguages()) ?? []).filter {
                    $0 == expected || $0.hasPrefix(expected + "-")
                }
                if !codes.isEmpty {
                    let chosen = request()
                    chosen.automaticallyDetectsLanguage = false
                    chosen.recognitionLanguages = codes + (expected == "en" ? [] : ["en-US"])
                    // On equal terms the first one wins: the known language, or automatic detection when unknown.
                    if hint == "auto" { requests.append(chosen) } else { requests.insert(chosen, at: 0) }
                }
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                // One at a time, so a failure of one still leaves the other's lines.
                for r in requests { try? handler.perform([r]) }

                var found: [(line: Line, score: Float)] = []
                for r in requests {
                    for obs in r.results ?? [] {
                        guard let best = obs.topCandidates(1).first else { continue }
                        let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard text.count >= 2, text.contains(where: { $0.isLetter }) else { continue }
                        // Letters of the expected language are believed sooner than look-alikes from another one.
                        let fits = r !== automatic && scriptLanguage(of: text, hint: hint) == expected
                        guard best.confidence >= (fits ? 0.3 : 0.5) else { continue }
                        let b = obs.boundingBox   // origin bottom-left
                        let rect = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
                        let score = best.confidence + (fits ? 0.5 : 0)
                        // The same spot read by both: keep the better one.
                        let same = found.indices.filter { overlaps(found[$0].line.rect, rect) }
                        if same.contains(where: { found[$0].score >= score }) { continue }
                        for k in same.reversed() { found.remove(at: k) }
                        found.append((line: (text: text, rect: rect), score: score))
                    }
                }
                cont.resume(returning: found.map { $0.line })
            }
        }
    }

    /// Two boxes cover the same text: at least half of the smaller one is shared.
    nonisolated static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        guard !shared.isNull else { return false }
        return shared.width * shared.height >= 0.5 * min(a.width * a.height, b.width * b.height)
    }

    // MARK: Translation

    private var target: String { settings.liveTarget }

    private func translate(_ lines: [(text: String, rect: CGRect)]) async -> [ScreenTextItem] {
        var items: [ScreenTextItem] = []
        var pending: [String: [Int]] = [:]   // source language → item indexes still to translate
        for line in lines {
            let source = Self.language(of: line.text, hint: spokenLanguage)
            // Already in the language captions are shown in: nothing to do.
            if SubtitleDedup.normLang(source) == SubtitleDedup.normLang(target) { continue }
            items.append(ScreenTextItem(rect: line.rect, original: line.text, translated: translations[line.text] ?? ""))
            if translations[line.text] == nil, !source.isEmpty { pending[source, default: []].append(items.count - 1) }
        }
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            for (source, indexes) in pending {
                guard let route = await route(from: source) else { continue }
                var texts = Dictionary(uniqueKeysWithValues: indexes.map { ($0, items[$0].original) })
                do {
                    for session in route {
                        let requests = texts.map { TranslationSession.Request(sourceText: $0.value, clientIdentifier: "\($0.key)") }
                        var out: [Int: String] = [:]
                        for r in try await session.translations(from: requests) {
                            if let i = r.clientIdentifier.flatMap(Int.init) { out[i] = r.targetText }
                        }
                        texts = out
                    }
                } catch {
                    if Task.isCancelled { return [] }
                    let key = "\(source)>\(target)"
                    sessions[key] = nil   // a new session next time
                    if reportedErrors.insert(key).inserted { onProblem(error.shownDescription) }
                    continue
                }
                for (i, raw) in texts where i < items.count {
                    let text = SubtitleText.withoutStops(raw)
                    items[i].translated = text
                    translations[items[i].original] = text
                }
            }
        }
        #endif
        if translations.count > 2000 { translations.removeAll() }
        return items.filter { !$0.translated.isEmpty }
    }

    #if canImport(Translation)
    /// The same choice as subtitle translation: directly when the language pair is installed, otherwise through English.
    @available(macOS 26.0, *)
    private func route(from source: String) async -> [TranslationSession]? {
        let key = "\(source)>\(target)"
        if let s = sessions[key] as? [TranslationSession] { return s }
        if missingPacks.contains(key) { return nil }
        let availability = LanguageAvailability()
        let supported = await availability.supportedLanguages
        let from = OnDeviceTranslationHelper.resolveLocaleLanguage(for: source, in: supported)
        let to = OnDeviceTranslationHelper.resolveLocaleLanguage(for: target, in: supported)
        let english = OnDeviceTranslationHelper.resolveLocaleLanguage(for: "en", in: supported)
        let route: [TranslationSession]
        if await availability.status(from: from, to: to) == .installed {
            route = [TranslationSession(installedSource: from, target: to)]
        } else if await availability.status(from: from, to: english) == .installed,
                  await availability.status(from: english, to: to) == .installed {
            route = [TranslationSession(installedSource: from, target: english),
                     TranslationSession(installedSource: english, target: to)]
        } else {
            missingPacks.insert(key)
            onProblem(L("화면 글자: \(languageName(source)) → \(languageName(target)) 번역 언어팩이 없습니다. 설정 > 번역에서 다운로드할 수 있습니다."))
            return nil
        }
        sessions[key] = route
        return route
    }
    #endif

    /// The language a short piece of text is written in. Signs and titles are often too short to tell from
    /// the words alone, so the script and the language spoken in the video decide first.
    nonisolated static func language(of text: String, hint: String) -> String {
        if let sure = scriptLanguage(of: text, hint: hint) { return sure }
        let r = NLLanguageRecognizer()
        r.processString(text)
        if let (lang, confidence) = r.languageHypotheses(withMaximum: 1).first, lang != .undetermined,
           confidence >= 0.6 {
            return lang.rawValue.hasPrefix("zh") ? "zh" : lang.rawValue
        }
        guard text.contains(where: { $0.isASCII && $0.isLetter }) else { return r.dominantLanguage?.rawValue ?? "" }
        // Latin letters in a Japanese, Chinese, Korean… video are mostly English.
        let latin: Set<String> = ["es", "fr", "de", "it", "pt", "nl", "pl", "tr", "vi", "id", "sv", "da", "nb", "no", "fi", "cs", "ro", "ms"]
        return latin.contains(hint) ? hint : "en"
    }

    /// Korean and Japanese by their own letters; Chinese characters alone are Japanese in a Japanese video.
    nonisolated static func scriptLanguage(of text: String, hint: String) -> String? {
        var han = false
        for c in text.unicodeScalars {
            switch c.value {
            case 0xAC00...0xD7A3: return "ko"
            case 0x3041...0x30FA, 0x30FC...0x30FF, 0xFF66...0xFF9F: return "ja"
            case 0x3400...0x4DBF, 0x4E00...0x9FFF: han = true
            default: break
            }
        }
        guard han else { return nil }
        return hint == "ja" ? "ja" : "zh"
    }
}
