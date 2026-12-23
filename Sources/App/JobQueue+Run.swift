import Foundation
import AppKit
import Combine

// 작업 실행: 자막 생성(1단계), 광고 자르기, 번역(2단계), 결과 파일 저장

/// 자막 생성(1단계)이 끝나 번역(2단계)으로 넘길 자료
struct Stage2Handoff: Sendable {
    var jobID: UUID
    var video: Video
    var cues: [Cue]
    var sourcePath: String
    var sourceLang: String
}

extension JobQueue {
    func makeTranscribeOptions(videoID: Int64? = nil) -> TranscribeOptions {
        var prompt = settings.initialPrompt
        let names = settings.glossaryPairs.map(\.0)
        if !names.isEmpty { prompt += (prompt.isEmpty ? "" : " ") + names.prefix(30).joined(separator: ", ") }
        return TranscribeOptions(
            preset: settings.preset,
            modelPath: settings.modelOverride,
            // A language the user set for this video beats the general setting (no guessing, no mix-ups).
            language: videoID.flatMap { LiveCaptioner.forcedLanguage(videoID: $0) } ?? settings.sourceLanguage,
            threads: settings.threads,
            beam: settings.preset.beam,
            smartVAD: settings.useSmartVAD,
            filterHallucinations: settings.filterHallucinations,
            prompt: prompt,
            audioTrack: settings.audioTrack,
            dialogueBoost: settings.dialogueBoost,
            lineLength: settings.lineLength,
            useGPU: settings.whisperGPUMode.usesGPU,
            gpuMode: settings.whisperGPUMode,
            gpuDeviceIndex: settings.whisperGPUDeviceIndex,
            useNeuralVAD: settings.useNeuralVAD,
            useResidentEngine: settings.useResidentEngine,
            hardwareProfile: settings.hardwareProfile,
            priority: settings.whisperPriority,
            soundTags: settings.soundEventTags
        )
    }

    /// Runs Stage 1 (Whisper ASR) on Lane 1 and returns a `Stage2Handoff` if translation should run next on Lane 2.
    func runTranscribeStage1(_ job: Job, _ video: Video, translateAfter: Bool, flag: SharedFlag) async throws -> Stage2Handoff? {
        var opts = makeTranscribeOptions(videoID: video.id)
        opts.threads = threadsForParallelJobs(opts.threads)
        let tr = Transcriber(video: video, options: opts)
        // Provisional subtitles for an open player; the finished file replaces them.
        let liveVideoID = video.id
        let liveLanguage = opts.language == "auto" ? (Locale.preferredLanguages.first ?? "en") : opts.language
        let liveSoundTags = opts.soundTags, liveFilter = opts.filterHallucinations
        tr.onSegment = { seg in
            guard let cue = LiveSubtitle.cue(from: seg, language: liveLanguage,
                                             soundTags: liveSoundTags, filterHallucinations: liveFilter) else { return }
            Task { @MainActor in
                NotificationCenter.default.post(name: .strixLiveSubtitle, object: liveVideoID, userInfo: ["cue": cue])
            }
        }
        defer {
            Task { @MainActor in
                NotificationCenter.default.post(name: .strixLiveSubtitleEnded, object: liveVideoID)
            }
        }
        tr.onPID = { pid in
            flag.pid = pid
            if flag.value { signalProcess(pid, pause: true) }
        }
        tr.pauseGate = {
            while flag.value {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        let report = reporter(job.id, flag: flag)
        let engineLabel = L("음성 인식 · \(settings.whisperGPUMode.displayLabel)")
        update(job.id) {
            $0.engineCategory = .transcribe
            $0.engineBadge = engineLabel
        }
        let willTranslate = translateAfter && settings.enableTranslation
        let prefix = willTranslate ? L("[1/2 자막 생성] ") : L("[자막 생성] ")
        let result = try await tr.run { p in
            let scaled = willTranslate ? (p.fraction * 0.78) : p.fraction
            report(scaled, prefix + p.message, p.eta)
        }
        flag.pid = 0
        // Saved, but probably incomplete: say so on the job instead of a plain "완료".
        update(job.id) { $0.error = result.warning }

        let url = outputURL(for: video, suffix: result.language, ext: "srt")
        try SubtitleIO.render(result.cues, format: .srt, content: .original).write(to: url, atomically: true, encoding: .utf8)
        let sub = library.registerSubtitle(videoID: video.id, url: url, lang: result.language, kind: "generated",
                                           model: settings.preset.rawValue, cues: result.cues)
        // SDH twin next to it: "Movie.ko.sdh.srt" (the name Plex, Jellyfin and Emby read as hearing-impaired).
        var finishedPath = url.path
        if let sdh = result.sdhCues, !sdh.isEmpty {
            let sdhURL = outputURL(for: video, suffix: "\(result.language).sdh", ext: "srt")
            try SubtitleIO.render(sdh, format: .srt, content: .original).write(to: sdhURL, atomically: true, encoding: .utf8)
            library.registerSubtitle(videoID: video.id, url: sdhURL, lang: result.language, kind: "generated-sdh",
                                     model: settings.preset.rawValue, cues: sdh)
            if settings.soundEventTags { finishedPath = sdhURL.path }
        }
        tr.cleanup()
        // With a translation to follow, a player showing translated real-time captions waits for it.
        announceFinishedSubtitle(videoID: video.id, path: finishedPath, translationPending: willTranslate)

        if willTranslate, let sub, settings.allTargetLanguages.contains(where: { $0 != result.language }) {
            return Stage2Handoff(
                jobID: job.id,
                video: video,
                cues: result.cues,
                sourcePath: sub.path,
                sourceLang: result.language
            )
        }
        update(job.id) {
            $0.note = (result.warning == nil ? L("자막 생성 완료") : L("자막 확인 필요")) + " (\(languageName(result.language)) · \(result.backend.usesGPU ? engineLabel : L("음성 인식 · CPU")))"
        }
        if settings.enableAdCut, settings.autoCutAdsAfterTranscribe {
            enqueueCutAds([video.id])
        }
        return nil
    }

    func runCutAds(_ job: Job, _ video: Video, flag: SharedFlag) async throws {
        let subs = library.subtitles(for: video.id)
        let preferredSub = subs.first(where: { $0.kind == "generated" }) ?? subs.first
        let cues = preferredSub.flatMap { try? SubtitleIO.load(URL(fileURLWithPath: $0.path)) } ?? []
        let report = reporter(job.id, flag: flag)
        let onPID: @Sendable (Int32) -> Void = { pid in
            flag.pid = pid
            if flag.value { signalProcess(pid, pause: true) }
        }

        let opts = AdCutOptions(
            useAI: settings.enableCloudAI && settings.useAIForAdCut && !settings.openAIModel.isEmpty,
            aiBaseURL: settings.openAIBaseURL,
            aiKey: settings.openAIKey,
            aiModel: settings.openAIModel,
            lowPriority: settings.whisperPriority.isLowPriority
        )
        let ads = try await AdDetector.detect(
            videoPath: video.path,
            duration: video.duration,
            cues: cues,
            options: opts,
            onPID: onPID
        ) { frac, msg in
            report(frac, msg, nil)
        }
        flag.pid = 0

        guard !ads.isEmpty else {
            update(job.id) { $0.note = L("광고 구간이 감지되지 않았습니다") }
            return
        }

        let srcURL = URL(fileURLWithPath: video.path)
        let base = srcURL.deletingPathExtension().lastPathComponent
        let ext = srcURL.pathExtension.isEmpty ? "mp4" : srcURL.pathExtension
        var outDir = srcURL.deletingLastPathComponent()
        if !FileManager.default.isWritableFile(atPath: outDir.path) {
            outDir = AppPaths.sub("adcut")
        }
        let outURL = outDir.appendingPathComponent("\(base).adcut.\(ext)")

        try await AdCutter.cutVideo(
            videoPath: video.path,
            duration: video.duration,
            ads: ads,
            outputURL: outURL,
            lowPriority: settings.whisperPriority.isLowPriority,
            onPID: onPID
        ) { frac, msg in
            report(frac, msg, nil)
        }
        flag.pid = 0

        // Also save synchronized subtitle next to the cut video if subtitles existed.
        if let sub = preferredSub, !cues.isEmpty {
            let remapped = AdCutter.remapCues(cues, removing: ads)
            let langSuffix = sub.lang.isEmpty ? "sub" : sub.lang
            let subOut = outDir.appendingPathComponent("\(base).adcut.\(langSuffix).srt")
            try? SubtitleIO.render(remapped, format: .srt, content: .original).write(to: subOut, atomically: true, encoding: .utf8)
        }

        let cutSec = ads.reduce(0.0) { $0 + $1.duration }
        update(job.id) { $0.note = L("광고 \(ads.count)구간(\(Fmt.time(cutSec))) 제거됨 → \(outURL.lastPathComponent)") }
        await library.registerSingleFile(outURL, rootID: video.rootID)
    }

    func runTranslate(_ job: Job, _ video: Video, path: String, sourceLang: String, flag: SharedFlag) async throws {
        let url = URL(fileURLWithPath: path)
        let cues = try SubtitleIO.load(url)
        guard !cues.isEmpty else { throw ProcessError.failed(L("자막이 비어 있습니다")) }
        _ = try await executeTranslationStage(
            jobID: job.id,
            video: video,
            cues: cues,
            sourcePath: path,
            sourceLang: sourceLang,
            progressRange: 0.0...1.0,
            stagePrefix: "",
            flag: flag
        )
    }

    /// Translates `cues` into every configured target language (multi-subtitle). On-device translation runs
    /// several languages concurrently according to the hardware profile; one failing language does not
    /// discard the others. Throws only if every language failed. Returns the languages that succeeded.
    @discardableResult
    func executeTranslationStage(
        jobID: UUID,
        video: Video,
        cues: [Cue],
        sourcePath: String,
        sourceLang: String,
        progressRange: ClosedRange<Double>,
        stagePrefix: String,
        flag: SharedFlag
    ) async throws -> [String] {
        let srcCode = sourceLang.isEmpty ? "auto" : sourceLang
        // Skip targets identical to the spoken language (zh vs zh-Hant stay distinct).
        let targets = settings.allTargetLanguages.filter { $0.lowercased() != srcCode.lowercased() }
        guard !targets.isEmpty else {
            update(jobID) { $0.note = L("원본 언어와 번역 언어가 같아 번역을 건너뛰었습니다") }
            return []
        }
        let (cat, badge) = currentTranslationBadge()
        update(jobID) {
            $0.engineCategory = cat
            $0.engineBadge = targets.count > 1 ? L("\(badge) · \(targets.count)개 언어") : badge
        }
        let url = URL(fileURLWithPath: sourcePath)
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        let report = reporter(jobID, flag: flag)
        let lo = progressRange.lowerBound
        let span = progressRange.upperBound - lo
        let makeBilingual = settings.makeBilingual
        let primary = targets.first!
        let optsByTarget = Dictionary(uniqueKeysWithValues: targets.map { ($0, settings.translateOptions(source: srcCode, target: $0)) })
        let concurrency = max(1, min(targets.count, settings.multiTranslateConcurrency))

        // Per-language progress, aggregated into a single job progress bar.
        final class Progress: @unchecked Sendable {
            let lock = NSLock()
            var fractions: [String: Double] = [:]
            func set(_ k: String, _ v: Double, total: Int) -> Double {
                lock.lock(); defer { lock.unlock() }
                fractions[k] = v
                return fractions.values.reduce(0, +) / Double(max(1, total))
            }
        }
        let agg = Progress()
        let pauseGate: @Sendable () async throws -> Void = {
            while flag.value {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        var succeeded: [String] = []
        var failures: [(String, String)] = []
        try await withThrowingTaskGroup(of: (String, Result<[Cue], Error>).self) { group in
            var pending = targets[...]
            func launch() {
                guard let target = pending.popFirst(), let opts = optsByTarget[target] else { return }
                let multi = targets.count > 1
                group.addTask {
                    let translator = SubtitleTranslator(options: opts, sourceKey: "\(sourcePath)|\(mtime)")
                    do {
                        let out = try await translator.translate(cues, progress: { p, msg in
                            let total = agg.set(target, min(1.0, max(0.0, p)), total: targets.count)
                            let label = multi ? "[\(languageName(target))] " : ""
                            report(lo + span * total, flag.value ? L("일시정지됨 (재생 중)") : (stagePrefix + label + msg), nil)
                        }, pauseGate: pauseGate)
                        return (target, .success(out))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (target, .failure(error))
                    }
                }
            }
            for _ in 0..<concurrency { launch() }
            while let (target, result) = try await group.next() {
                switch result {
                case .success(let translated):
                    let opts = optsByTarget[target]!
                    let trURL = outputURL(for: video, suffix: target, ext: "srt", avoiding: sourcePath)
                    try SubtitleIO.render(translated, format: .srt, content: .translation).write(to: trURL, atomically: true, encoding: .utf8)
                    library.registerSubtitle(videoID: video.id, url: trURL, lang: target, kind: "translated", model: opts.model, cues: translated)
                    // Bilingual ASS only for the primary language to avoid flooding the folder.
                    if makeBilingual && target == primary {
                        let src = sourceLang.isEmpty ? "orig" : sourceLang
                        let biURL = outputURL(for: video, suffix: "\(target)+\(src)", ext: "ass", avoiding: sourcePath)
                        try SubtitleIO.render(translated, format: .ass, content: .bilingual, title: video.title)
                            .write(to: biURL, atomically: true, encoding: .utf8)
                        library.registerSubtitle(videoID: video.id, url: biURL, lang: target, kind: "bilingual", model: opts.model, cues: translated)
                    }
                    succeeded.append(target)
                    if target == primary {
                        announceFinishedSubtitle(videoID: video.id, path: trURL.path)
                    } else {
                        NotificationCenter.default.post(name: .strixSubtitleReady, object: video.id)
                    }
                case .failure(let error):
                    failures.append((target, error.localizedDescription))
                }
                launch()
            }
        }

        if succeeded.isEmpty, let first = failures.first {
            throw ProcessError.failed(failures.count == 1 ? first.1 : failures.map { "\(languageName($0.0)): \($0.1)" }.joined(separator: "\n"))
        }
        let ok = succeeded.sorted { (targets.firstIndex(of: $0) ?? 0) < (targets.firstIndex(of: $1) ?? 0) }
        let names = ok.map(languageName).joined(separator: "·")
        let failNote = failures.isEmpty ? "" : L(" · 실패: ") + failures.map { languageName($0.0) }.joined(separator: "·")
        update(jobID) {
            $0.note = L("\(cat.title) 완료 (\(names) · \(badge))\(failNote)")
            if !failures.isEmpty {
                // Keep a warning from the recognition stage above the translation errors.
                let failed = failures.map { "\(languageName($0.0)): \($0.1)" }.joined(separator: "\n")
                $0.error = $0.error.map { $0 + "\n" + failed } ?? failed
            }
        }
        return ok
    }

    /// A finished subtitle becomes the one shown: right away in an open player, and on the next open
    /// otherwise (it replaces the remembered pick, which would keep an older subtitle on screen).
    func announceFinishedSubtitle(videoID: Int64, path: String, translationPending: Bool = false) {
        UserDefaults.standard.set(path, forKey: PlayerModel.pickKey(videoID))
        NotificationCenter.default.post(name: .strixSubtitleReady, object: videoID,
                                        userInfo: ["path": path, "translationPending": translationPending])
    }

    /// "Movie.mkv" → "Movie.ko.srt" next to the video (or in Application Support if not writable).
    func outputURL(for video: Video, suffix: String, ext: String, avoiding: String? = nil) -> URL {
        let base = URL(fileURLWithPath: video.path).deletingPathExtension().lastPathComponent
        var dir = URL(fileURLWithPath: video.folder)
        if !settings.saveSidecar || !FileManager.default.isWritableFile(atPath: dir.path) {
            dir = AppPaths.subtitles.appendingPathComponent("\(video.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var url = dir.appendingPathComponent("\(base).\(suffix).\(ext)")
        let ours = Set(library.subtitles(for: video.id).filter { $0.kind != "sidecar" }.map(\.path))
        if url.path == avoiding || (FileManager.default.fileExists(atPath: url.path) && !ours.contains(url.path)) {
            url = dir.appendingPathComponent("\(base).\(suffix).strix.\(ext)")
        }
        return url
    }
}
