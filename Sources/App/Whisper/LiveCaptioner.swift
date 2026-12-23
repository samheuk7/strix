import Foundation
#if canImport(Translation)
import Translation
#endif

/// Real-time subtitles for a video that has none: recognizes short chunks just ahead of the playhead,
/// so lines appear in sync with the picture, and starts again from the new spot after a seek.
///
/// It runs whisper-cli in its own process with a fast model, so it never waits behind a long
/// subtitle job using the in-process engine. The finished subtitle file replaces these lines.
@MainActor
final class LiveCaptioner {
    private let video: Video
    private let settings: AppSettings
    private let onCue: (Cue) -> Void
    private let onProblem: (String) -> Void

    private var loop: Task<Void, Never>?
    private var playhead = 0.0
    private var covered: [LiveSubtitle.Span] = []
    private var language: String
    /// Captions are shown translated into the target language (e.g. Korean) right now.
    private(set) var isTranslating = false
    private var translationSource = ""
    private var translationSession: AnyObject?
    private var pendingLanguage: String?

    /// Recognized lines so far (with those loaded from the cache), saved after every piece.
    private var made: [Cue] = []
    private let cacheVariant: String
    /// Prefetch mode: stop once this point is covered (nil = follow the playhead until stopped).
    private var stopAt: Double?

    /// The spoken language in use ("auto" while not decided yet).
    var spokenLanguage: String { language }
    /// The user picked the language for this video: never guessed or changed.
    private var languageFixed = false

    init(video: Video, settings: AppSettings, cached: LiveCueCache.Entry? = nil, prefetchSeconds: Double? = nil,
         onCue: @escaping (Cue) -> Void, onProblem: @escaping (String) -> Void) {
        self.video = video
        self.settings = settings
        self.onCue = onCue
        self.onProblem = onProblem
        self.cacheVariant = LiveCueCache.variant(settings)
        let lang = settings.sourceLanguage
        self.language = lang.isEmpty ? "auto" : lang
        if let cached {
            covered = cached.spans
            made = cached.cues
            if language == "auto", let lang = cached.language, !lang.isEmpty { language = lang }
        }
        if let prefetchSeconds { stopAt = -prefetchSeconds }   // made absolute at the first update
        if let forced = Self.forcedLanguage(videoID: video.id) {
            language = forced
            languageFixed = true
        }
    }

    // MARK: Language picked by the user for one video

    nonisolated private static func forcedKey(_ id: Int64) -> String { "strix.liveLanguage.\(id)" }

    /// The language the user set for this video's real-time captions (nil = detect automatically).
    nonisolated static func forcedLanguage(videoID: Int64) -> String? {
        guard let code = UserDefaults.standard.string(forKey: forcedKey(videoID)), !code.isEmpty, code != "auto" else { return nil }
        return code.hasPrefix("zh") ? "zh" : code   // whisper has one code for Chinese
    }

    nonisolated static func setForcedLanguage(_ code: String?, videoID: Int64) {
        if let code, code != "auto" { UserDefaults.standard.set(code, forKey: forcedKey(videoID)) }
        else { UserDefaults.standard.removeObject(forKey: forcedKey(videoID)) }
    }

    /// True when the stretch under `position` has been recognized.
    func covers(_ position: Double) -> Bool {
        LiveSubtitle.isCovered(max(0, position), by: covered)
    }

    /// While playing, pieces start ahead of the playhead by the measured processing time.
    private var playing = false
    /// Seconds of processing per second of audio, measured on finished pieces (includes model load).
    private var costPerSecond: Double?
    private var fixedCost = 1.0

    func update(playhead: Double, playing: Bool) {
        let jumped = abs(playhead - self.playhead) > 4
        self.playhead = playhead
        self.playing = playing
        if let s = stopAt, s < 0 { stopAt = playhead - s }
        // A seek to a part not done yet: drop the piece being recognized for the old spot and start here now,
        // instead of finishing it first (it would only come back after the new spot is already playing).
        if jumped, loop != nil, stopAt == nil, !covers(playhead) {
            LiveLog.write(String(format: "seek → %.1f: restart", playhead))
            loop?.cancel()
            loop = nil
        }
        if loop == nil { loop = Task { [weak self] in await self?.run() } }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private var targetLanguage: String {
        settings.liveTarget
    }

    private func needsTranslation(from source: String, to target: String) -> Bool {
        let s = SubtitleDedup.normLang(source), t = SubtitleDedup.normLang(target)
        return !s.isEmpty && s != t
    }

    /// Translates one chunk's lines with Apple's on-device translation (macOS 26+). Sound tags stay as they
    /// are. If the language pack isn't installed, says so once and keeps the original lines.
    private func translate(_ cues: [Cue], from source: String, to target: String) async -> [Cue] {
        #if canImport(Translation)
        guard #available(macOS 26.0, *) else { return cues }
        if translationSource != source {
            translationSource = source
            translationSession = nil
            isTranslating = false
            let availability = LanguageAvailability()
            let supported = await availability.supportedLanguages
            let from = OnDeviceTranslationHelper.resolveLocaleLanguage(for: source, in: supported)
            let to = OnDeviceTranslationHelper.resolveLocaleLanguage(for: target, in: supported)
            if await availability.status(from: from, to: to) == .installed {
                translationSession = TranslationSession(installedSource: from, target: to)
            } else {
                onProblem(L("\(languageName(source)) → \(languageName(target)) 번역 언어팩이 없어 원문으로 보여 줍니다. 설정 > 번역에서 다운로드할 수 있습니다."))
            }
        }
        guard !cues.isEmpty, let session = translationSession as? TranslationSession else { return cues }

        var out = cues
        var requests: [TranslationSession.Request] = []
        var tagPrefix: [Int: String] = [:]
        for (i, cue) in cues.enumerated() where !SoundTags.isTagOnly(cue.text) {
            let speech = SoundTags.strip(cue.text)
            guard !speech.isEmpty else { continue }
            let tags = cue.text.matches(of: #/\[[^\]\n]*\]/#).map { String($0.output) }
            if !tags.isEmpty { tagPrefix[i] = tags.joined(separator: " ") + " " }
            requests.append(TranslationSession.Request(sourceText: SubtitleText.flatten(speech), clientIdentifier: "\(i)"))
        }
        guard !requests.isEmpty else { return cues }
        do {
            for response in try await session.translations(from: requests) {
                guard let i = response.clientIdentifier.flatMap(Int.init), i < out.count else { continue }
                out[i].text = (tagPrefix[i] ?? "") + response.targetText
                // Both: the translation on top, the original line under it.
                if settings.liveShowOriginal {
                    out[i].text += "\n" + SubtitleText.flatten(SoundTags.strip(cues[i].text))
                }
            }
            isTranslating = true
        } catch {
            onProblem(L("실시간 번역 실패: \(error.localizedDescription). 원문으로 보여 줍니다."))
            translationSession = nil
        }
        return out
        #else
        return cues
        #endif
    }

    private func run() async {
        // ffmpeg comes with the codec pack; without it macOS reads the audio (MP4, MOV, M4V…).
        let ffmpeg = Tools.ffmpeg
        // In-process engine with its own resident model: loads once, then each piece starts at once.
        // whisper-cli (reloads the model every piece) is the fallback.
        let tuning = Self.tuning
        let backend: WhisperBackend
        if Tools.libwhisper != nil {
            backend = LibWhisperBackend(useGPU: tuning.useGPU, allowCPUFallback: true, session: .live)
            // Keep the live model loaded for a while, so the next video starts without loading it again.
            await WhisperSession.live.setIdleEvict(seconds: 300)
        } else if let cli = Tools.whisper {
            backend = WhisperCLIBackend(executable: cli, usesMetal: tuning.useGPU)
        } else {
            onProblem(L("실시간 자막에 쓸 음성 인식 엔진이 없습니다."))
            return
        }
        let modelLanguage = language == "auto" ? "" : language
        guard var model = Self.model(families: tuning.families, language: modelLanguage)
                ?? WhisperCatalog.pick(preset: .fast, language: modelLanguage, profile: settings.hardwareProfile) else {
            onProblem(L("실시간 자막에 쓸 음성 인식 모델이 없습니다. 설정 > 음성 인식에서 모델을 다운로드하세요."))
            return
        }
        // Load the model before the first piece, so loading isn't counted as recognition time.
        if backend is LibWhisperBackend {
            await WhisperSession.live.prewarm(modelPath: model.url.path, useGPU: tuning.useGPU)
        }
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("strix-live-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // The video's own subtitle job is held while it plays, so captions can use the cores picked for this Mac.
        let threads = tuning.threads
        let soundTags = settings.soundEventTags
        let filter = settings.filterHallucinations
        let track = max(0, settings.audioTrack)
        var failures = 0
        var pieceCount = 0
        // The spoken language is decided once from a longer stretch (a few seconds of one piece is easily
        // mistaken: Japanese heard as English comes out as "(speaking in foreign language)").
        if language == "auto", !languageFixed {
            await detectLanguage(ffmpeg: ffmpeg, backend: backend, model: model, threads: threads,
                                 track: max(0, settings.audioTrack), workDir: workDir)
        }
        // Get the translation pack check and session ready before the first piece.
        if settings.liveTranslateToTarget, language != "auto", needsTranslation(from: language, to: targetLanguage) {
            _ = await translate([], from: language, to: targetLanguage)
        }

        LiveLog.write("start \(video.title) mode=\(stopAt == nil ? "player" : "prefetch") backend=\(backend.kind) "
                      + "model=\(model.url.lastPathComponent) threads=\(threads) gpu=\(tuning.useGPU) cached=\(covered.count)")
        while !Task.isCancelled {
            if let stop = stopAt, stop >= 0 {
                let next = LiveSubtitle.nextPiece(playhead: playhead, covered: covered, duration: video.duration,
                                                  firstLength: tuning.firstLength)
                if next == nil || next!.start >= stop { break }   // prefetch done
            }
            // A line that comes back a moment late still shows for the rest of its time, so start a little
            // short of the full processing time rather than leave a gap.
            let lead = playing ? max(0, expectedSeconds(for: tuning.firstLength) - 0.8) : 0
            guard var range = LiveSubtitle.nextPiece(playhead: playhead, covered: covered, duration: video.duration,
                                                     lead: min(lead, 15), firstLength: tuning.firstLength) else {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            // Read up to 1.5 s past the planned end, so the piece can end in a pause instead of mid-sentence
            // (never into a part that's already done).
            let nominal = range.end - range.start
            let nextDone = covered.map(\.start).filter { $0 >= range.end - 0.05 }.min() ?? video.duration
            let extra = max(0, min(1.5, min(video.duration, nextDone) - range.end))
            pieceCount += 1
            let index = pieceCount
            let wav = workDir.appendingPathComponent("piece-\(index).wav")
            let began = Date()
            let startPlayhead = playhead
            do {
                try await AudioExtractor.extractRange(videoPath: video.path, start: range.start, length: nominal + extra,
                                                      audioTrack: track, ffmpeg: ffmpeg, highpass: true, to: wav)
                try Task.checkCancellation()
                let tAudio = Date()
                let audio = try MappedAudio(wavURL: wav)
                let energies = LiveSubtitle.frameEnergies(audio.readFloatSamples(start: 0, end: audio.duration))
                let threshold = LiveSubtitle.speechThreshold(energies)
                let pieceLength = extra > 0.2
                    ? LiveSubtitle.quietestCut(energies: energies, from: max(nominal * 0.5, nominal - 1.2),
                                               to: min(audio.duration, nominal + extra))
                    : min(audio.duration, nominal)
                range.end = range.start + pieceLength
                var config = DecodeConfig(language: language, threads: threads, beam: 1, maxContext: 0, noContext: true,
                                          suppressNonSpeech: !soundTags)
                // Encode only this piece's length instead of whisper's padded 30 s window.
                config.audioContext = LiveSubtitle.audioContext(forSeconds: pieceLength)
                let (segments, detected) = try await backend.transcribe(
                    window: SpeechWindow(index: index, start: 0, end: pieceLength, resetContext: true),
                    audio: audio, model: model, config: config, workDir: workDir,
                    onPID: nil, onSegment: nil, onProgress: { _ in }
                )
                try Task.checkCancellation()
                let tRecognized = Date()
                // Still unsure: lock in a language only after two pieces of 3 s or more agree.
                if !languageFixed, language == "auto", !detected.isEmpty, detected != "auto", range.end - range.start >= 3 {
                    if detected == pendingLanguage { language = detected } else { pendingLanguage = detected }
                }
                // Whisper writes "(speaking in foreign language)" when it is told the wrong language: forget it,
                // drop the line, and detect again.
                if !languageFixed, Self.isWrongLanguageMarker(segments.map(\.text).joined(separator: " ")) {
                    LiveLog.write("wrong language \(language) → detect again")
                    language = "auto"
                    pendingLanguage = nil
                    translationSource = ""
                    translationSession = nil
                }
                let kept = segments.filter { !Self.isWrongLanguageMarker($0.text) }
                // The language of this piece: the locked one, or what whisper heard in it while still unsure.
                let spoken = language != "auto" ? language : (detected == "auto" ? "" : detected)
                let target = targetLanguage
                let translating = settings.liveTranslateToTarget && !spoken.isEmpty && needsTranslation(from: spoken, to: target)
                let tagLanguage = translating ? target : (spoken.isEmpty ? (Locale.preferredLanguages.first ?? "en") : spoken)
                var cues: [Cue] = []
                // Long lines are split at sentence ends / pauses; word times replace whole-second line times.
                let lines = kept.flatMap { LiveSubtitle.split($0) }
                var previousEnd = 0.0
                for var seg in lines {
                    if let w = LiveSubtitle.wordBounds(seg) { seg.start = w.start; seg.end = w.end }
                    // Show the line while it is actually spoken, not from the start of the piece.
                    let timed = LiveSubtitle.tighten(start: seg.start, end: min(seg.end, pieceLength + 0.3),
                                                     energies: energies, threshold: threshold,
                                                     earliest: max(previousEnd, seg.start - 1.0))
                    previousEnd = timed.end
                    var shifted = seg
                    shifted.start = range.start + timed.start
                    shifted.end = range.start + timed.end
                    LiveLog.write(String(format: "  whisper %.2f→%.2f  sound %.2f→%.2f", range.start + seg.start,
                                         range.start + seg.end, shifted.start, shifted.end))
                    if let cue = LiveSubtitle.cue(from: shifted, language: tagLanguage,
                                                  soundTags: soundTags, filterHallucinations: filter) {
                        cues.append(cue)
                    }
                }
                if translating { cues = await translate(cues, from: spoken, to: target) }
                try Task.checkCancellation()
                let ms = { (a: Date, b: Date) in Int(b.timeIntervalSince(a) * 1000) }
                LiveLog.write(String(format: "piece %.1f–%.1f lead=%.1f playhead %.1f→%.1f ", range.start, range.end,
                                     lead, startPlayhead, playhead)
                              + "ffmpeg=\(ms(began, tAudio))ms recognize=\(ms(tAudio, tRecognized))ms "
                              + "translate=\(ms(tRecognized, Date()))ms segments=\(segments.count) cues=\(cues.count) lang=\(language)")
                for cue in cues {
                    LiveLog.write(String(format: "  line %.2f→%.2f arrived at %.2f%@ %@",
                                         cue.start, cue.end, playhead,
                                         playhead > cue.start ? String(format: " LATE %.1fs", playhead - cue.start) : "",
                                         String(cue.text.prefix(24)).replacingOccurrences(of: "\n", with: " / ")))
                }
                cues.forEach(onCue)
                for cue in cues { LiveSubtitle.insert(cue, into: &made) }
                failures = 0
                measure(seconds: Date().timeIntervalSince(began), audio: range.end - range.start)
                // Too slow to keep up with playback: switch to a smaller model if one is installed.
                if let rate = costPerSecond, rate > 0.6, let faster = fasterModel(than: model, language: modelLanguage) {
                    model = faster
                    costPerSecond = nil
                    onProblem(L("실시간 자막이 재생을 못 따라가서 더 빠른 모델(\(faster.family))로 바꿨습니다."))
                }
            } catch is CancellationError {
                break
            } catch {
                LiveLog.write(String(format: "piece %.1f–%.1f failed: ", range.start, range.end) + error.localizedDescription)
                failures += 1
                if failures == 3 { onProblem(L("실시간 자막을 만들지 못했습니다: \(error.localizedDescription)")) }
                if failures >= 3 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
            try? FileManager.default.removeItem(at: wav)
            covered.append(range)   // a failed piece is skipped rather than retried forever
            LiveCueCache.save(.init(path: video.path, spans: covered, cues: made,
                                    language: language == "auto" ? nil : language),
                              videoID: video.id, variant: cacheVariant)
        }
    }

    /// Expected wall time to recognize `audio` seconds, from earlier pieces (a cautious guess before any).
    private func expectedSeconds(for audio: Double) -> Double {
        // Before any piece is measured: a resident model with a short encoder window is quick.
        guard let rate = costPerSecond else { return Self.tuning.useGPU ? 0.8 : 1.5 }
        return fixedCost + rate * audio
    }

    private func measure(seconds: Double, audio: Double) {
        guard audio > 0.5 else { return }
        let rate = seconds / audio
        costPerSecond = costPerSecond.map { $0 * 0.6 + rate * 0.4 } ?? rate
        fixedCost = min(fixedCost, max(0.3, seconds - rate * audio * 0.8))
    }

    private func fasterModel(than current: WhisperModel, language: String) -> WhisperModel? {
        let order = ["tiny", "base", "small", "medium", "turbo"]
        guard let here = order.firstIndex(of: current.family), here > 0 else { return nil }
        let models = WhisperCatalog.allModels().filter { !$0.englishOnly || language == "en" }
        for fam in order[..<here].reversed() {
            if let m = models.first(where: { $0.family == fam }) { return m }
        }
        return nil
    }

    static func isWrongLanguageMarker(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("foreign language") || t.contains("外国語") || t.contains("외국어")
    }

    /// Decides the spoken language before the first piece:
    /// 1. the audio track's language tag in the file (e.g. "jpn"), when there is one;
    /// 2. otherwise whisper's guess on three 10 s stretches spread over the video (not the opening, which is
    ///    often music or a logo), voted together like the full subtitle job does.
    private func detectLanguage(ffmpeg: String?, backend: WhisperBackend, model: WhisperModel, threads: Int,
                                track: Int, workDir: URL) async {
        let began = Date()
        if let info = await MediaProbe.probe(video.path), track < info.audioLanguages.count,
           let code = Self.whisperCode(fromTag: info.audioLanguages[track]) {
            LiveLog.write("language \(code) from the file's audio tag")
            language = code
            return
        }
        let d = video.duration
        guard d >= 3 else { return }
        let starts: [Double] = d < 40 ? [0] : [0.2, 0.45, 0.7].map { max(0, min(d - 10, d * $0)) }
        var votes: [String: Double] = [:]
        var total = 0.0
        for (i, start) in starts.enumerated() {
            if Task.isCancelled { return }
            let length = min(10, d - start)
            let wav = workDir.appendingPathComponent("lang-\(i).wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            guard (try? await AudioExtractor.extractRange(videoPath: video.path, start: start, length: length,
                                                          audioTrack: track, ffmpeg: ffmpeg, highpass: false, to: wav)) != nil,
                  let audio = try? MappedAudio(wavURL: wav),
                  let probs = try? await backend.detectLanguage(audio: audio, start: 0, end: audio.duration, model: model,
                                                               threads: threads, priority: .normal, workDir: workDir, onPID: nil),
                  !probs.isEmpty else { continue }
            total += 1
            for (lang, p) in probs { votes[lang, default: 0] += Double(p) }
            // One stretch that is nearly certain is enough.
            if i == 0, let top = probs.max(by: { $0.value < $1.value }), top.value >= 0.95 { break }
        }
        guard total > 0, let best = votes.max(by: { $0.value < $1.value }) else { return }
        let confidence = best.value / total
        LiveLog.write(String(format: "language %@ %.2f from %d stretches (%dms)", best.key, confidence, Int(total),
                             Int(Date().timeIntervalSince(began) * 1000)))
        if confidence >= 0.6, language == "auto" { language = best.key }
    }

    /// "jpn" / "ja" / "eng" … → whisper's two-letter code; nil for "und" and unknown tags.
    static func whisperCode(fromTag tag: String) -> String? {
        let t = tag.lowercased().trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t != "und", t != "unk", t != "mis", t != "mul", t != "zxx" else { return nil }
        let special = ["chi": "zh", "zho": "zh", "cmn": "zh", "yue": "zh", "jpn": "ja", "kor": "ko", "eng": "en"]
        if let s = special[t] { return s }
        if t.count == 2 { return t }
        if let code = Locale.Language(identifier: t).languageCode?.identifier(.alpha2) { return code }
        return nil
    }

    /// This Mac's settings for real-time captions (worked out once).
    static let tuning: LiveSubtitle.Tuning = {
        #if arch(arm64)
        let appleSilicon = true
        #else
        let appleSilicon = false
        #endif
        func sysctlInt(_ name: String) -> Int? {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 && value > 0 ? Int(value) : nil
        }
        let physical = sysctlInt("hw.physicalcpu") ?? max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
        let performance = sysctlInt("hw.perflevel0.physicalcpu") ?? physical
        return LiveSubtitle.tuning(appleSilicon: appleSilicon,
                                   gpuFamilyApple7: WhisperSession.preferredFlashAttention(useGPU: true),
                                   performanceCores: performance, physicalCores: physical)
    }()

    /// The first installed model of the given families (multilingual unless the language is English).
    fileprivate static func model(families: [String], language: String) -> WhisperModel? {
        let models = WhisperCatalog.allModels().filter { !$0.englishOnly || language == "en" }
        for fam in families {
            let candidates = models.filter { $0.family == fam }
            if let m = candidates.first(where: { $0.quant == .q5_1 || $0.quant == .q5_0 }) ?? candidates.first { return m }
        }
        return nil
    }
}

extension LiveCaptioner {
    /// Loads the real-time caption model in the background (app launch, a video selected), so the first
    /// piece after pressing play doesn't wait for it. Kept for 5 minutes when unused.
    static func prewarm(settings: AppSettings) {
        guard Tools.libwhisper != nil, settings.autoTranscribeOnPlay else { return }
        let lang = settings.sourceLanguage == "auto" ? "" : settings.sourceLanguage
        guard let model = model(families: tuning.families, language: lang)
                ?? WhisperCatalog.pick(preset: .fast, language: lang, profile: settings.hardwareProfile) else { return }
        let gpu = tuning.useGPU
        Task.detached(priority: .utility) {
            await WhisperSession.live.setIdleEvict(seconds: 300)
            await WhisperSession.live.prewarm(modelPath: model.url.path, useGPU: gpu)
        }
    }
}

/// Starts real-time captions for the video selected in the library before it is played, so its first
/// lines are ready (cached on disk) the moment playback starts. Also loads the live model early.
@MainActor
final class LivePrefetcher {
    static let shared = LivePrefetcher()
    private var captioner: LiveCaptioner?
    private var videoID: Int64?
    private var pending: Task<Void, Never>?

    /// Seconds recognized ahead of where playback will start.
    static let seconds = 14.0

    func selectionChanged(_ ids: Set<Int64>, library: LibraryStore, settings: AppSettings, playing: Bool) {
        pending?.cancel()
        guard !playing, settings.autoTranscribeOnPlay, ids.count == 1, let id = ids.first, id != videoID else {
            if ids.count != 1 || playing { cancel() }
            return
        }
        pending = Task { [weak self] in
            // A short pause, so scrolling through the list doesn't start work for every row.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, let video = library.video(id) else { return }
            self.start(video, library: library, settings: settings)
        }
    }

    private func start(_ video: Video, library: LibraryStore, settings: AppSettings) {
        cancel()
        guard !video.missing, !video.hasSubtitles, video.duration > 0,
              library.subtitles(for: video.id).isEmpty else { return }
        LiveCaptioner.prewarm(settings: settings)
        let resume = PlayerModel.startPosition(for: video)
        let cached = LiveCueCache.load(video, variant: LiveCueCache.variant(settings))
        if let cached, LiveSubtitle.isCovered(resume + 1, by: cached.spans) { return }
        let c = LiveCaptioner(video: video, settings: settings, cached: cached, prefetchSeconds: Self.seconds,
                              onCue: { _ in }, onProblem: { _ in })
        captioner = c
        videoID = video.id
        c.update(playhead: resume, playing: false)
    }

    /// The player takes over (it continues from the cache), or the selection moved on.
    func cancel() {
        pending?.cancel()
        captioner?.stop()
        captioner = nil
        videoID = nil
    }
}

/// Timing of real-time captions, for finding out where a delay comes from: ~/Library/Logs/Strix/live.log
/// Off unless turned on: defaults write io.github.samheuk7.strix liveCaptionLog -bool true
enum LiveLog {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "liveCaptionLog") }

    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Strix", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("live.log")
    }()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func write(_ line: @autoclosure () -> String) {
        guard enabled else { return }
        let line = line()
        let text = "\(formatter.string(from: Date())) \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
