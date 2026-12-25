import Foundation
import CryptoKit
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

enum TranslationProvider: String, CaseIterable, Identifiable {
    case onDevice, openai
    var id: String { rawValue }
    var label: String {
        switch self {
        case .onDevice: return L("Apple 온디바이스 (기본)")
        case .openai: return L("외부 AI (API)")
        }
    }
    var shortBadge: String {
        switch self {
        case .onDevice: return L("온디바이스 번역")
        case .openai: return L("외부 AI 번역")
        }
    }
    var isOnDevice: Bool { self == .onDevice }
}

// MARK: - Apple On-Device Translation Helpers

enum OnDevicePackStatus: Equatable, Sendable {
    case installed
    case downloadable
    case unsupported
    case osUnsupported
}

struct OnDevicePackInfo: Identifiable, Hashable, Sendable {
    var id: String { code }
    var code: String
    var name: String
    var status: OnDevicePackStatus
}

enum OnDeviceTranslationHelper {
    static var isSupportedOS: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    static var supportsDirectSession: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// Maps a UI / Whisper language code to a macOS Translation `Locale.Language`.
    static func localeLanguage(for code: String) -> Locale.Language {
        let norm = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "zh", "zh-cn", "zh-hans", "chs": return Locale.Language(identifier: "zh-Hans")
        case "zh-tw", "zh-hk", "zh-hant", "cht": return Locale.Language(identifier: "zh-TW")
        case "pt", "pt-br": return Locale.Language(identifier: "pt-BR")
        case "en", "en-us": return Locale.Language(identifier: "en-US")
        case "en-gb": return Locale.Language(identifier: "en-GB")
        case "ar", "ar-ae": return Locale.Language(identifier: "ar-AE")
        case "ko", "ko-kr": return Locale.Language(identifier: "ko")
        case "ja", "ja-jp": return Locale.Language(identifier: "ja")
        default: return Locale.Language(identifier: norm.isEmpty ? "en-US" : norm)
        }
    }

    /// Resolves a language code against the actual `Locale.Language` entries supported by this Mac's Translation framework.
    @available(macOS 15.0, *)
    static func resolveLocaleLanguage(for code: String, in supported: [Locale.Language]) -> Locale.Language {
        let norm = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm.isEmpty { return resolveLocaleLanguage(for: "en", in: supported) }
        if let exact = supported.first(where: { $0.minimalIdentifier.lowercased() == norm }) {
            return exact
        }
        if norm == "zh-hant" || norm == "zh-tw" || norm == "zh-hk" || norm == "cht" {
            if let tw = supported.first(where: { $0.minimalIdentifier.lowercased().hasPrefix("zh-tw") || $0.script == .hanTraditional }) {
                return tw
            }
        }
        if norm == "zh-hans" || norm == "zh-cn" || norm == "zh" || norm == "chs" {
            if let cn = supported.first(where: { $0.minimalIdentifier.lowercased() == "zh" || $0.script == .hanSimplified }) {
                return cn
            }
        }
        let base = norm.split(separator: "-").first.map(String.init) ?? norm
        if let match = supported.first(where: { $0.languageCode?.identifier.lowercased() == base }) {
            return match
        }
        return localeLanguage(for: code)
    }

    /// Canonical Strix language code from an `NLLanguage`.
    private static func mapNLLanguage(_ lang: NLLanguage) -> String? {
        switch lang {
        case .korean: return "ko"
        case .japanese: return "ja"
        case .english: return "en"
        case .simplifiedChinese: return "zh"
        case .traditionalChinese: return "zh-Hant"
        case .french: return "fr"
        case .german: return "de"
        case .spanish: return "es"
        case .russian: return "ru"
        case .italian: return "it"
        case .portuguese: return "pt"
        case .vietnamese: return "vi"
        case .thai: return "th"
        case .indonesian: return "id"
        case .arabic: return "ar"
        case .hindi: return "hi"
        case .dutch: return "nl"
        case .polish: return "pl"
        case .turkish: return "tr"
        case .ukrainian: return "uk"
        default:
            let raw = lang.rawValue
            return raw.isEmpty ? nil : raw
        }
    }

    /// Detects language for a single line/snippet with confidence, using script heuristics + `NLLanguageRecognizer`.
    static func detectTextLanguage(_ text: String) -> (code: String, confidence: Double, scriptDistinct: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Script-distinct checks work reliably even on short lines (2-4 characters)
        var kana = 0, hangul = 0, han = 0, arabic = 0, thai = 0, devanagari = 0, cyrillic = 0
        for s in trimmed.unicodeScalars {
            switch s.value {
            case 0x3040...0x30FF: kana += 1
            case 0xAC00...0xD7A3: hangul += 1
            case 0x4E00...0x9FFF: han += 1
            case 0x0600...0x06FF: arabic += 1
            case 0x0E00...0x0E7F: thai += 1
            case 0x0900...0x097F: devanagari += 1
            case 0x0400...0x04FF: cyrillic += 1
            default: break
            }
        }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hyps = recognizer.languageHypotheses(withMaximum: 2)
        let topHyp = hyps.max(by: { $0.value < $1.value })

        if kana >= 2 { return ("ja", 0.98, true) }
        if hangul >= 2 { return ("ko", 0.98, true) }
        if thai >= 2 { return ("th", 0.98, true) }
        if devanagari >= 2 { return ("hi", 0.98, true) }
        if arabic >= 2 { return ("ar", 0.95, true) }
        if cyrillic >= 3 {
            if let top = topHyp, top.key == .ukrainian && top.value >= 0.55 {
                return ("uk", top.value, true)
            }
            return ("ru", max(0.85, topHyp?.value ?? 0.85), true)
        }
        if han >= 2 && kana == 0 && hangul == 0 {
            if let top = topHyp, top.key == .traditionalChinese {
                return ("zh-Hant", max(0.85, top.value), true)
            }
            return ("zh", max(0.85, topHyp?.value ?? 0.85), true)
        }

        if let top = topHyp, let code = mapNLLanguage(top.key) {
            return (code, top.value, false)
        }
        return nil
    }

    /// Detect dominant language code from subtitle lines when source is "auto" / "und".
    static func detectSourceCode(from cues: [Cue], fallback: String = "en") -> String {
        let sample = cues.prefix(40).map(\.text).joined(separator: "\n")
        guard !sample.isEmpty else { return fallback }
        if let det = detectTextLanguage(sample) {
            return det.code
        }
        return fallback
    }

    static func packStatus(from sourceCode: String, to targetCode: String) async -> OnDevicePackStatus {
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return .osUnsupported }
        let avail = LanguageAvailability()
        let supported = await avail.supportedLanguages
        let src = resolveLocaleLanguage(for: sourceCode, in: supported)
        let tgt = resolveLocaleLanguage(for: targetCode, in: supported)
        if src.minimalIdentifier.lowercased() == tgt.minimalIdentifier.lowercased() { return .installed }
        let status = await avail.status(from: src, to: tgt)
        switch status {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
        #else
        return .osUnsupported
        #endif
    }

    /// Queries EVERY language supported by macOS Translation on this Mac and checks its pack status toward `targetCode`.
    static func allPackStatuses(to targetCode: String) async -> [OnDevicePackInfo] {
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return [] }
        let avail = LanguageAvailability()
        let supported = await avail.supportedLanguages
        let tgt = resolveLocaleLanguage(for: targetCode, in: supported)
        let tgtBase = tgt.languageCode?.identifier.lowercased() ?? ""

        // Deduplicate regional duplicates like en / en-GB while keeping zh vs zh-TW distinct
        var seenKeys = Set<String>()
        var candidates: [(key: String, lang: Locale.Language)] = []

        for lang in supported {
            let ident = lang.minimalIdentifier
            let lower = ident.lowercased()
            let base = lang.languageCode?.identifier.lowercased() ?? lower
            let dedupeKey = (base == "zh") ? (lower.contains("tw") || lower.contains("hk") || lang.script == .hanTraditional ? "zh-Hant" : "zh") : base
            if dedupeKey == tgtBase && !(base == "zh" && lower != tgt.minimalIdentifier.lowercased()) { continue }
            guard seenKeys.insert(dedupeKey).inserted else { continue }
            candidates.append((dedupeKey, lang))
        }

        // Query all language pack statuses concurrently instead of sequentially
        let results: [OnDevicePackInfo] = await withTaskGroup(of: OnDevicePackInfo.self) { group in
            for item in candidates {
                group.addTask {
                    let st = await avail.status(from: item.lang, to: tgt)
                    let mapped: OnDevicePackStatus
                    switch st {
                    case .installed: mapped = .installed
                    case .supported: mapped = .downloadable
                    case .unsupported: mapped = .unsupported
                    @unknown default: mapped = .unsupported
                    }
                    return OnDevicePackInfo(
                        code: item.key,
                        name: languageName(item.key),
                        status: mapped
                    )
                }
            }
            var list: [OnDevicePackInfo] = []
            list.reserveCapacity(candidates.count)
            for await info in group { list.append(info) }
            return list
        }

        // Order: installed first (matching languageOptions priority), then downloadable, then unsupported
        let priority = Dictionary(uniqueKeysWithValues: languageOptions.enumerated().map { ($0.element.code.lowercased(), $0.offset) })
        return results.sorted { a, b in
            let ra = (a.status == .installed ? 0 : a.status == .downloadable ? 1 : 2, priority[a.code.lowercased()] ?? 99, a.name)
            let rb = (b.status == .installed ? 0 : b.status == .downloadable ? 1 : 2, priority[b.code.lowercased()] ?? 99, b.name)
            return ra < rb
        }
        #else
        return []
        #endif
    }

    /// Returns `(installedCount, totalCount)` of macOS on-device packs available for translating into `targetCode`.
    static func installedSummary(to targetCode: String) async -> (installed: Int, total: Int) {
        let all = await allPackStatuses(to: targetCode)
        let installed = all.filter { $0.status == .installed }.count
        return (installed, all.count)
    }
}

struct ChatModelInfo: Identifiable, Hashable {
    var id: String { name }
    var name: String
    var size: Int64
}

enum TranslateError: LocalizedError {
    case unreachable(String), noModel, auth, bad(String), onDeviceUnavailable(String), onDevicePackNeeded(String, String)
    var errorDescription: String? {
        switch self {
        case .unreachable(let s): return L("\(s) 서버에 연결할 수 없습니다. 주소와 인터넷 연결(또는 로컬 서버 실행 여부)을 확인하세요.")
        case .noModel: return L("번역 모델이 선택되지 않았습니다. 설정 > 번역에서 모델을 고르세요.")
        case .auth: return L("API 키가 올바르지 않거나 권한이 없습니다. 설정 > 부가 기능에서 API 키를 확인하세요.")
        case .bad(let s): return L("번역 서버 응답 오류: \(s)")
        case .onDeviceUnavailable(let s): return L("온디바이스 번역을 사용할 수 없습니다: \(s)")
        case .onDevicePackNeeded(let src, let tgt):
            return L("온디바이스 번역 언어팩(\(languageName(src)) → \(languageName(tgt)))이 아직 설치되지 않았습니다. 설정 > 번역에서 ‘언어팩 설치’를 눌러 한 번만 다운로드하세요.")
        }
    }
}

/// Anything that can answer a chat prompt: OpenAI or any OpenAI-compatible server
/// (LM Studio, llama.cpp server, vLLM …).
protocol ChatBackend: Sendable {
    func modelNames() async throws -> [ChatModelInfo]
    func chat(model: String, system: String, user: String, schema: [String: Any]?, temperature: Double) async throws -> String
}

// MARK: - OpenAI / OpenAI-compatible Chat Completions

struct OpenAIClient: ChatBackend {
    var baseURL: String     // https://api.openai.com/v1, http://127.0.0.1:1234/v1 (LM Studio) …
    var apiKey: String

    private var host: String { URL(string: baseURL)?.host ?? baseURL }
    private func url(_ path: String) -> URL? { URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + path) }

    private func request(_ path: String, body: [String: Any]?) throws -> URLRequest {
        guard let u = url(path) else { throw TranslateError.unreachable(host) }
        var req = URLRequest(url: u)
        req.timeoutInterval = body == nil ? 8 : 300
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> (Int, [String: Any]) {
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch {
            if (error as? URLError)?.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw TranslateError.unreachable(host)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["raw": String(decoding: data.prefix(300), as: UTF8.self)]
        return (code, obj)
    }

    private func errorMessage(_ obj: [String: Any]) -> String {
        ((obj["error"] as? [String: Any])?["message"] as? String) ?? (obj["error"] as? String) ?? (obj["raw"] as? String) ?? ""
    }

    func modelNames() async throws -> [ChatModelInfo] {
        let (code, obj) = try await send(try request("/models", body: nil))
        if code == 401 || code == 403 { throw TranslateError.auth }
        guard code < 400 else { throw TranslateError.bad(errorMessage(obj)) }
        return ((obj["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }.sorted().map { ChatModelInfo(name: $0, size: 0) }
    }

    func chat(model: String, system: String, user: String, schema: [String: Any]?, temperature: Double) async throws -> String {
        var useTemperature = true
        var format = schema == nil ? 0 : 2   // 2 = json_schema (strict), 1 = json_object, 0 = plain
        var attempt = 0
        while true {
            attempt += 1
            var body: [String: Any] = [
                "model": model,
                "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            ]
            if useTemperature { body["temperature"] = temperature }
            if format == 2, let schema {
                body["response_format"] = ["type": "json_schema",
                                           "json_schema": ["name": "subtitle_lines", "strict": true, "schema": schema]]
            } else if format == 1 {
                body["response_format"] = ["type": "json_object"]
            }
            let (code, obj) = try await send(try request("/chat/completions", body: body))
            if code == 401 || code == 403 { throw TranslateError.auth }
            if code == 429 || code >= 500 {
                guard attempt < 6 else { throw TranslateError.bad(errorMessage(obj)) }
                try await Task.sleep(nanoseconds: UInt64(min(30, 2 << attempt)) * 1_000_000_000)   // back off on rate limits
                continue
            }
            if code >= 400 {
                let msg = errorMessage(obj).lowercased()
                // Reasoning models reject custom temperature; some local servers don't support json_schema.
                if useTemperature && msg.contains("temperature") { useTemperature = false; continue }
                if format > 0 && (msg.contains("response_format") || msg.contains("json_schema") || msg.contains("json")) { format -= 1; continue }
                throw TranslateError.bad(errorMessage(obj))
            }
            let content = (((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String) ?? ""
            return stripThinking(content)
        }
    }
}

private func stripThinking(_ s: String) -> String {
    var content = s
    if let r = content.range(of: "</think>") { content = String(content[r.upperBound...]) }
    return content.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct TranslateOptions: Sendable {
    var provider: TranslationProvider
    var baseURL: String
    var apiKey: String
    var model: String
    var source: String
    var target: String
    var style: String
    var glossary: [(String, String)]
    var batchSize: Int

    /// 외부 AI(OpenAI 호환) 클라이언트. 온디바이스 번역은 채팅 클라이언트를 쓰지 않습니다.
    func makeClient() -> ChatBackend {
        OpenAIClient(baseURL: baseURL, apiKey: apiKey)
    }
}

/// Context-aware subtitle translator.
/// - Sends numbered batches plus the previous lines (source + translation) as context so pronouns,
///   speaker tone and names stay consistent across the whole video.
/// - Uses structured output (JSON schema) and validates that every line came back.
/// - Saves progress after every batch so a cancelled translation resumes where it stopped.
final class SubtitleTranslator: @unchecked Sendable {
    let options: TranslateOptions
    let client: ChatBackend
    let progressFile: URL

    init(options: TranslateOptions, sourceKey: String, client: ChatBackend? = nil) {
        self.options = options
        self.client = client ?? options.makeClient()
        let unitTag = options.provider == .onDevice ? "|sentence-v2" : ""
        let key = SHA256.hash(data: Data("\(sourceKey)|\(options.provider.rawValue)|\(options.model)|\(options.target)\(unitTag)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        progressFile = AppPaths.work.appendingPathComponent("tr-\(key).json")
    }

    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "lines": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": ["i": ["type": "integer"], "t": ["type": "string"]],
                    "required": ["i", "t"],
                    "additionalProperties": false,
                ],
            ],
        ],
        "required": ["lines"],
        "additionalProperties": false,
    ]

    private var systemPrompt: String {
        let src = options.source == "auto" || options.source.isEmpty ? "the source language" : languageName(options.source)
        var p = """
        You are a professional subtitle translator. Translate subtitle lines from \(src) into \(languageName(options.target)).
        Rules:
        - Translate every line. Return exactly one translation per input id; never merge, split, skip or reorder lines.
        - These are spoken lines from a video. Write natural, colloquial \(languageName(options.target)) that a native speaker would actually say. Style: \(options.style).
        - Keep each line short enough to read as a subtitle. Do not add notes, explanations, romanization or quotes.
        - Keep names and recurring terms consistent. Use the context lines only to understand the situation; do not translate them again.
        - If a line is only a sound, laughter or an interjection, render it naturally (e.g. a short interjection) rather than leaving it empty.
        - Answer only with JSON: {"lines":[{"i":<id>,"t":"<translation>"}]}
        """
        if !options.glossary.isEmpty {
            p += "\nGlossary (always use these translations):\n" + options.glossary.map { "- \($0.0) → \($0.1)" }.joined(separator: "\n")
        }
        return p
    }

    /// Translates every line. The translations come without full stops and middle dots.
    func translate(_ cues: [Cue], progress: @escaping @Sendable (Double, String) -> Void,
                   pauseGate: @escaping @Sendable () async throws -> Void = {}) async throws -> [Cue] {
        try await translateLines(cues, progress: progress, pauseGate: pauseGate).map { cue in
            var cue = cue
            cue.translation = cue.translation.map(SubtitleText.withoutStops)
            return cue
        }
    }

    private func translateLines(_ cues: [Cue], progress: @escaping @Sendable (Double, String) -> Void,
                                pauseGate: @escaping @Sendable () async throws -> Void) async throws -> [Cue] {
        if options.provider == .onDevice {
            // Translate whole sentences (fragments split across cues read awkwardly), then spread the
            // result back over the original cue timings.
            let units = SubtitleText.mergeSentences(cues)
            let unitDraft = try await translateOnDevice(units.map(\.cue), progress: progress, pauseGate: pauseGate)
            var draft = cues
            for (u, tr) in zip(units, unitDraft) {
                let text = tr.translation ?? tr.text
                if u.range.count == 1 {
                    draft[u.range.lowerBound].translation = text
                } else {
                    let parts = SubtitleText.splitTranslation(text, over: cues[u.range])
                    for (k, idx) in u.range.enumerated() { draft[idx].translation = parts[k] }
                }
            }
            return draft
        }
        guard !options.model.isEmpty else { throw TranslateError.noModel }
        var translations: [Int: String] = [:]
        if let d = try? Data(contentsOf: progressFile), let saved = try? JSONDecoder().decode([Int: String].self, from: d) {
            translations = saved
        }
        let n = cues.count
        let batch = max(4, options.batchSize)
        let start = Date()
        var doneThisRun = 0

        // For external cloud/OpenAI APIs, run up to 3 batches concurrently for 2.5–3x speedup.
        if options.provider == .openai && n > batch {
            var batchRanges: [Range<Int>] = []
            var cursor = 0
            while cursor < n {
                let end = min(n, cursor + batch)
                if (cursor..<end).contains(where: { translations[$0] == nil }) {
                    batchRanges.append(cursor..<end)
                }
                cursor = end
            }

            let concurrency = 3
            var nextIdx = 0
            try await withThrowingTaskGroup(of: (Range<Int>, [Int: String]).self) { group in
                func enqueueNext() throws -> Bool {
                    guard nextIdx < batchRanges.count else { return false }
                    let range = batchRanges[nextIdx]
                    nextIdx += 1
                    let ids = Array(range).filter { translations[$0] == nil }
                    guard !ids.isEmpty else { return try enqueueNext() }
                    let ctxStart = max(0, range.lowerBound - 4)
                    var user = ""
                    if ctxStart < range.lowerBound {
                        let prevLines = (ctxStart..<range.lowerBound).map { SubtitleText.flatten(cues[$0].text) }
                        user += "Previous lines (for context only): \(prevLines.joined(separator: " / "))\n"
                    }
                    let upcoming = (range.upperBound..<min(n, range.upperBound + 2)).map { SubtitleText.flatten(cues[$0].text) }
                    if !upcoming.isEmpty {
                        user += "Following lines (for context only): \(upcoming.joined(separator: " / "))\n\n"
                    }
                    user += "Translate these lines:\n" + ids.map { "\($0): \(SubtitleText.flatten(cues[$0].text))" }.joined(separator: "\n")
                    let promptUser = user
                    group.addTask {
                        try Task.checkCancellation()
                        try await pauseGate()
                        var got = try await self.requestBatch(user: promptUser, ids: ids)
                        for id in ids where got[id] == nil {
                            try Task.checkCancellation()
                            let single = "Translate this single line. Output only the translation:\n\(cues[id].text)"
                            if let t = try? await self.client.chat(
                                model: self.options.model,
                                system: self.systemPrompt.replacingOccurrences(of: #"- Answer only with JSON: {"lines":[{"i":<id>,"t":"<translation>"}]}"#, with: "- Output only the translated line."),
                                user: single,
                                schema: nil,
                                temperature: 0.2
                            ), !t.isEmpty {
                                got[id] = t
                            }
                        }
                        return (range, got)
                    }
                    return true
                }

                for _ in 0..<concurrency {
                    if !(try enqueueNext()) { break }
                }
                while let (range, got) = try await group.next() {
                    for (k, v) in got { translations[k] = v }
                    doneThisRun += range.count
                    if let d = try? JSONEncoder().encode(translations) { try? d.write(to: progressFile) }
                    let done = translations.count
                    let elapsed = Date().timeIntervalSince(start)
                    let rate = Double(doneThisRun) / max(1, elapsed)
                    let eta = rate > 0 ? Double(n - done) / rate : 0
                    progress(Double(done) / Double(max(1, n)), L("[외부 AI 병렬 번역] \(done)/\(n) \(Fmt.eta(eta))"))
                    _ = try enqueueNext()
                }
            }
            return try finished(cues, translations)
        }

        var i = 0
        while i < n {
            try Task.checkCancellation()
            try await pauseGate()
            let end = min(n, i + batch)
            let ids = Array(i..<end).filter { translations[$0] == nil }
            if ids.isEmpty { i = end; continue }

            let ctxStart = max(0, i - 6)
            var context = ""
            for k in ctxStart..<i {
                context += "\(cues[k].text)  ⇒  \(translations[k] ?? "")\n"
            }
            var user = ""
            if !context.isEmpty { user += "Context (previous lines, already translated):\n\(context)\n" }
            let upcoming = (end..<min(n, end + 2)).map { cues[$0].text }
            if !upcoming.isEmpty { user += "Following lines (for context only): \(upcoming.joined(separator: " / "))\n\n" }
            user += "Translate these lines:\n" + ids.map { "\($0): \(SubtitleText.flatten(cues[$0].text))" }.joined(separator: "\n")

            var got = try await requestBatch(user: user, ids: ids)
            // Missing ids → retry them one at a time with plain output.
            for id in ids where got[id] == nil {
                try Task.checkCancellation()
                let single = "Context:\n\(context)\nTranslate this single line. Output only the translation:\n\(cues[id].text)"
                if let t = try? await client.chat(model: options.model, system: systemPrompt.replacingOccurrences(of: #"- Answer only with JSON: {"lines":[{"i":<id>,"t":"<translation>"}]}"#, with: "- Output only the translated line."),
                                                  user: single, schema: nil, temperature: 0.2), !t.isEmpty {
                    got[id] = t
                }
            }
            for (k, v) in got { translations[k] = v }
            doneThisRun += ids.count
            if let d = try? JSONEncoder().encode(translations) { try? d.write(to: progressFile) }

            let done = translations.count
            let elapsed = Date().timeIntervalSince(start)
            let rate = Double(doneThisRun) / max(1, elapsed)
            let eta = rate > 0 ? Double(n - done) / rate : 0
            let tag = L("외부 AI 번역")
            progress(Double(done) / Double(max(1, n)), "[\(tag)] \(done)/\(n) \(Fmt.eta(eta))")
            i = end
        }
        return try finished(cues, translations)
    }

    /// 외부 AI가 끝내 번역하지 않은 줄은 번역을 비워 둡니다(화면에는 원문이 나옴). 반 넘게 빠졌으면 실패로 봅니다.
    /// 빠진 줄이 있으면 진행 기록을 남겨, 다시 시도할 때 그 줄만 번역합니다.
    private func finished(_ cues: [Cue], _ translations: [Int: String]) throws -> [Cue] {
        let missing = cues.indices.filter { translations[$0] == nil }.count
        if missing == 0 { try? FileManager.default.removeItem(at: progressFile) }
        if missing * 2 > cues.count {
            throw ProcessError.failed(L("번역하지 못해 원문을 그대로 둔 줄이 \(missing)개 있습니다."))
        }
        return cues.enumerated().map { idx, c in
            var c = c
            c.translation = translations[idx]
            return c
        }
    }

    /// On-device offline multilingual translation powered by Apple's native Translation framework.
    /// Dynamically uses all installed language packs on this Mac, supports mixed-language subtitles,
    /// handles `"und"` / Simplified-vs-Traditional Chinese detection, and pivots via English if a direct pair is unsupported.
    private func translateOnDevice(
        _ cues: [Cue],
        progress: @escaping @Sendable (Double, String) -> Void,
        pauseGate: @escaping @Sendable () async throws -> Void
    ) async throws -> [Cue] {
        #if canImport(Translation)
        guard #available(macOS 26.0, *) else {
            throw TranslateError.onDeviceUnavailable(L("온디바이스 배치 번역은 macOS 26 이상이 필요합니다."))
        }
        guard !cues.isEmpty else { return cues }

        let avail = LanguageAvailability()
        let supported = await avail.supportedLanguages
        let tgtCode = options.target.isEmpty ? "ko" : options.target
        let tgtLang = OnDeviceTranslationHelper.resolveLocaleLanguage(for: tgtCode, in: supported)
        let tgtIdent = tgtLang.minimalIdentifier.lowercased()

        // 1) Resolve dominant source language (properly treating "auto" and "und" as auto-detect, and splitting zh -> zh vs zh-Hant)
        let rawSrc = options.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAutoSource = rawSrc.isEmpty || rawSrc == "auto" || rawSrc == "und"
        var dominantCode: String
        if isAutoSource {
            dominantCode = OnDeviceTranslationHelper.detectSourceCode(from: cues, fallback: "en")
        } else if rawSrc == "zh" {
            let detected = OnDeviceTranslationHelper.detectSourceCode(from: cues, fallback: "zh")
            dominantCode = (detected == "zh-Hant") ? "zh-Hant" : "zh"
        } else {
            dominantCode = options.source
        }

        // 2) Build a fast lookup of all language packs already installed on this Mac toward `tgtLang` (concurrent IPC)
        let installedByCode: [String: Locale.Language] = await withTaskGroup(of: (String, Locale.Language)?.self) { group in
            for lang in supported {
                let ident = lang.minimalIdentifier.lowercased()
                if ident == tgtIdent { continue }
                group.addTask {
                    guard await avail.status(from: lang, to: tgtLang) == .installed else { return nil }
                    let base = lang.languageCode?.identifier.lowercased() ?? ident
                    let key = (base == "zh") ? (ident.contains("tw") || ident.contains("hk") || lang.script == .hanTraditional ? "zh-Hant" : "zh") : base
                    return (key, lang)
                }
            }
            var map: [String: Locale.Language] = [:]
            for await pair in group {
                if let (k, l) = pair { map[k] = l }
            }
            return map
        }

        // 3) Assign per-cue source language (enables seamless mixed-language subtitles using installed Mac packs)
        var cueLangCodes = [String](repeating: dominantCode, count: cues.count)
        let tgtBase = tgtLang.languageCode?.identifier.lowercased() ?? tgtCode.lowercased()
        for (idx, cue) in cues.enumerated() {
            if let det = OnDeviceTranslationHelper.detectTextLanguage(cue.text) {
                let detBase = det.code.lowercased().split(separator: "-").first.map(String.init) ?? det.code.lowercased()
                let isConfident = det.scriptDistinct || (cue.text.count >= 12 && det.confidence >= 0.85)
                if isConfident {
                    if detBase == tgtBase && !(detBase == "zh" && det.code.lowercased() != tgtCode.lowercased()) {
                        cueLangCodes[idx] = tgtCode
                    } else if installedByCode[det.code] != nil {
                        cueLangCodes[idx] = det.code
                    }
                }
            }
        }

        // Check if every cue is already in target language
        if cueLangCodes.allSatisfy({ OnDeviceTranslationHelper.resolveLocaleLanguage(for: $0, in: supported).minimalIdentifier.lowercased() == tgtIdent }) {
            progress(1.0, L("원본과 번역 언어가 같아 원문을 유지합니다"))
            return cues.map { c in
                var copy = c
                copy.translation = c.text
                return copy
            }
        }

        // Load resume checkpoint
        var translations: [Int: String] = [:]
        if let d = try? Data(contentsOf: progressFile),
           let saved = try? JSONDecoder().decode([Int: String].self, from: d) {
            translations = saved
        }

        // Keep cues already in target language as-is
        for idx in cues.indices where translations[idx] == nil {
            let src = OnDeviceTranslationHelper.resolveLocaleLanguage(for: cueLangCodes[idx], in: supported)
            if src.minimalIdentifier.lowercased() == tgtIdent {
                translations[idx] = cues[idx].text
            }
        }

        // Helper: resolve direct session or 2-hop English pivot session
        let enLang = OnDeviceTranslationHelper.resolveLocaleLanguage(for: "en", in: supported)
        let enToTgtInstalled: Bool
        if enLang.minimalIdentifier.lowercased() != tgtIdent {
            enToTgtInstalled = (await avail.status(from: enLang, to: tgtLang) == .installed)
        } else {
            enToTgtInstalled = false
        }

        enum Route {
            case direct(Locale.Language)
            case pivotViaEnglish(Locale.Language)
        }

        func resolveRoute(for code: String) async throws -> Route {
            let src = OnDeviceTranslationHelper.resolveLocaleLanguage(for: code, in: supported)
            let directStatus = await avail.status(from: src, to: tgtLang)
            switch directStatus {
            case .installed:
                return .direct(src)
            case .supported:
                if enToTgtInstalled, await avail.status(from: src, to: enLang) == .installed {
                    return .pivotViaEnglish(src)
                }
                throw TranslateError.onDevicePackNeeded(code, tgtCode)
            case .unsupported:
                if enToTgtInstalled, await avail.status(from: src, to: enLang) == .installed {
                    return .pivotViaEnglish(src)
                }
                throw TranslateError.onDeviceUnavailable(L("\(languageName(code)) → \(languageName(tgtCode)) 언어쌍을 지원하지 않습니다."))
            @unknown default:
                throw TranslateError.onDeviceUnavailable(L("언어팩 상태를 확인할 수 없습니다."))
            }
        }

        // Group pending cue indices by source language code (preserving order)
        var langOrder: [String] = []
        var groupedIndices: [String: [Int]] = [:]
        for idx in cues.indices where translations[idx] == nil {
            let code = cueLangCodes[idx]
            if groupedIndices[code] == nil { langOrder.append(code) }
            groupedIndices[code, default: []].append(idx)
        }

        let n = cues.count
        // Reuse a single TranslationSession per language with larger XPC batches (80–100 lines) for 3–5x speedup.
        let batch = max(48, min(100, options.batchSize > 0 ? options.batchSize * 4 : 80))
        let start = Date()
        var doneThisRun = 0
        var unsavedCount = 0
        let isMultilingual = langOrder.count > 1

        for langCode in langOrder {
            guard let indices = groupedIndices[langCode], !indices.isEmpty else { continue }
            let route = try await resolveRoute(for: langCode)

            // Create session(s) ONCE per source language instead of re-instantiating per batch!
            let directSession: TranslationSession?
            let pivotHop1: TranslationSession?
            let pivotHop2: TranslationSession?
            switch route {
            case .direct(let srcLang):
                directSession = TranslationSession(installedSource: srcLang, target: tgtLang)
                pivotHop1 = nil
                pivotHop2 = nil
            case .pivotViaEnglish(let srcLang):
                directSession = nil
                pivotHop1 = TranslationSession(installedSource: srcLang, target: enLang)
                pivotHop2 = TranslationSession(installedSource: enLang, target: tgtLang)
            }

            // 용어집의 용어가 이 번역기에서 어떻게 번역되는지 미리 알아 둠 (번역문에서 그 표현을 찾아 바꾸기 위함)
            var rendered: [String: String] = [:]
            let terms = options.glossary.map(\.0).filter { term in
                !term.isEmpty && indices.contains { cues[$0].text.localizedCaseInsensitiveContains(term) }
            }
            if !terms.isEmpty, let first = directSession ?? pivotHop1 {
                func translated(_ texts: [String], by session: TranslationSession) async throws -> [String] {
                    try await session.translations(from: texts.map { TranslationSession.Request(sourceText: $0) }).map(\.targetText)
                }
                if var texts = try? await translated(terms, by: first) {
                    if let second = pivotHop2 { texts = (try? await translated(texts, by: second)) ?? [] }
                    for (term, text) in zip(terms, texts) { rendered[term] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }

            var pos = 0
            while pos < indices.count {
                try Task.checkCancellation()
                try await pauseGate()
                let end = min(indices.count, pos + batch)
                let batchIDs = Array(indices[pos..<end])

                let translatedTexts: [Int: String]
                if let session = directSession {
                    let requests = batchIDs.map { id in
                        TranslationSession.Request(
                            sourceText: SubtitleText.flatten(cues[id].text),
                            clientIdentifier: "\(id)"
                        )
                    }
                    let responses: [TranslationSession.Response]
                    do {
                        responses = try await session.translations(from: requests)
                    } catch TranslationError.notInstalled {
                        throw TranslateError.onDevicePackNeeded(langCode, tgtCode)
                    } catch let err as TranslationError {
                        throw TranslateError.onDeviceUnavailable(err.shownDescription)
                    }
                    var map: [Int: String] = [:]
                    map.reserveCapacity(responses.count)
                    for (k, resp) in responses.enumerated() {
                        let id = resp.clientIdentifier.flatMap(Int.init) ?? (k < batchIDs.count ? batchIDs[k] : -1)
                        if id >= 0 && id < n { map[id] = SubtitleText.applyGlossary(options.glossary, to: resp.targetText, source: cues[id].text, rendered: rendered) }
                    }
                    translatedTexts = map
                } else if let hop1 = pivotHop1, let hop2 = pivotHop2 {
                    let req1 = batchIDs.map { id in
                        TranslationSession.Request(
                            sourceText: SubtitleText.flatten(cues[id].text),
                            clientIdentifier: "\(id)"
                        )
                    }
                    let midResps = try await hop1.translations(from: req1)
                    let req2 = midResps.enumerated().map { k, r in
                        TranslationSession.Request(
                            sourceText: r.targetText,
                            clientIdentifier: r.clientIdentifier ?? (k < batchIDs.count ? "\(batchIDs[k])" : "\(k)")
                        )
                    }
                    let finalResps = try await hop2.translations(from: req2)
                    var map: [Int: String] = [:]
                    map.reserveCapacity(finalResps.count)
                    for (k, resp) in finalResps.enumerated() {
                        let id = resp.clientIdentifier.flatMap(Int.init) ?? (k < batchIDs.count ? batchIDs[k] : -1)
                        if id >= 0 && id < n { map[id] = SubtitleText.applyGlossary(options.glossary, to: resp.targetText, source: cues[id].text, rendered: rendered) }
                    }
                    translatedTexts = map
                } else {
                    translatedTexts = [:]
                }

                for (id, txt) in translatedTexts {
                    translations[id] = txt
                }
                doneThisRun += batchIDs.count
                unsavedCount += batchIDs.count
                if unsavedCount >= 240 || end >= indices.count {
                    unsavedCount = 0
                    if let d = try? JSONEncoder().encode(translations) { try? d.write(to: progressFile) }
                }

                let done = translations.count
                let elapsed = Date().timeIntervalSince(start)
                let rate = Double(doneThisRun) / max(0.2, elapsed)
                let eta = rate > 0 ? Double(n - done) / rate : 0
                let langTag = isMultilingual ? ", \(languageName(langCode))" : ""
                progress(Double(done) / Double(max(1, n)), L("[온디바이스 번역\(langTag)] \(done)/\(n) \(Fmt.eta(eta))"))
                pos = end
            }
        }

        try? FileManager.default.removeItem(at: progressFile)
        return cues.enumerated().map { idx, c in
            var copy = c
            copy.translation = translations[idx] ?? c.text
            return copy
        }
        #else
        throw TranslateError.onDeviceUnavailable(L("이 빌드 환경은 Translation 프레임워크를 지원하지 않습니다."))
        #endif
    }

    private func requestBatch(user: String, ids: [Int]) async throws -> [Int: String] {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let raw: String
            do {
                raw = try await client.chat(model: options.model, system: systemPrompt, user: user, schema: Self.schema,
                                            temperature: attempt == 0 ? 0.2 : 0.4)
            } catch let e as TranslateError {
                if case .bad = e, attempt == 0 { continue }
                throw e
            }
            if let parsed = parse(raw, ids: ids), !parsed.isEmpty { return parsed }
        }
        return [:]
    }

    private func parse(_ raw: String, ids: [Int]) -> [Int: String]? {
        var text = raw
        if let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}") { text = String(text[a...b]) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let lines = obj["lines"] as? [[String: Any]] else { return nil }
        var out: [Int: String] = [:]
        let allowed = Set(ids)
        for (pos, l) in lines.enumerated() {
            let t = ((l["t"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            var id = (l["i"] as? NSNumber)?.intValue ?? -1
            // Some small models renumber from 0/1 — fall back to position.
            if !allowed.contains(id), pos < ids.count { id = ids[pos] }
            if allowed.contains(id) { out[id] = t }
        }
        return out
    }
}
