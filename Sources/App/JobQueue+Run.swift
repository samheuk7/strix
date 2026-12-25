import Foundation
import AppKit
import Combine
import CryptoKit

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
        // While the translation still has to run, an open player keeps the provisional lines on screen.
        var waitsForTranslation = false
        defer {
            if !waitsForTranslation {
                Task { @MainActor in
                    NotificationCenter.default.post(name: .strixLiveSubtitleEnded, object: liveVideoID)
                }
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
        let engineLabel = L("음성 인식 · CPU")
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

        // A translation follows: the subtitle files are made once it is done, the original waits as a draft.
        if willTranslate, settings.allTargetLanguages.contains(where: { $0 != result.language }) {
            let draftPath = try SubtitleDraft.save(root: AppPaths.pendingSubtitles, jobID: job.id, lang: result.language,
                                                   cues: result.cues, sdhCues: result.sdhCues)
            tr.cleanup()
            waitsForTranslation = true
            return Stage2Handoff(
                jobID: job.id,
                video: video,
                cues: result.cues,
                sourcePath: draftPath,
                sourceLang: result.language
            )
        }

        let url = outputURL(for: video, suffix: result.language, ext: "srt")
        try SubtitleIO.render(result.cues, format: .srt, content: .original).write(to: url, atomically: true, encoding: .utf8)
        library.registerSubtitle(videoID: video.id, url: url, lang: result.language, kind: "generated",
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
        announceFinishedSubtitle(videoID: video.id, path: finishedPath)
        update(job.id) {
            $0.note = (result.warning == nil ? L("자막 생성 완료") : L("자막 확인 필요")) + " (\(languageName(result.language)), \(engineLabel))"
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

        // 1) 구간을 찾기만 하고, 자르는 것은 사용자가 작업 목록에서 확인한 뒤에
        guard job.cutsApproved == true else {
            let opts = AdCutOptions(
                useAI: settings.enableCloudAI && settings.useAIForAdCut && !settings.openAIModel.isEmpty,
                aiBaseURL: settings.openAIBaseURL,
                aiKey: settings.openAIKey,
                aiModel: settings.openAIModel,
                lowPriority: settings.whisperPriority.isLowPriority
            )
            let found = try await AdDetector.detect(
                videoPath: video.path,
                duration: video.duration,
                cues: cues,
                options: opts,
                onPID: onPID
            ) { frac, msg in
                report(frac, msg, nil)
            }
            flag.pid = 0
            update(job.id) {
                $0.cuts = found.map {
                    CutCandidate(start: $0.start, end: $0.end, reason: $0.kind == .commercialBreak ? "" : $0.reason, selected: $0.confidence >= 0.7)
                }
                $0.note = found.isEmpty ? L("광고 구간이 감지되지 않았습니다") : L("광고로 보이는 구간 \(found.count)개를 찾았습니다. 확인한 뒤 자르세요.")
            }
            return
        }

        // 2) 확인한 구간만 자름
        let ads = (job.cuts ?? []).filter(\.selected).map {
            AdSegment(start: $0.start, end: $0.end, kind: .sponsor, reason: $0.reason, confidence: 1)
        }
        guard !ads.isEmpty else { return }

        let srcURL = URL(fileURLWithPath: video.path)
        let base = srcURL.deletingPathExtension().lastPathComponent
        let ext = srcURL.pathExtension.isEmpty ? "mp4" : srcURL.pathExtension
        var outDir = srcURL.deletingLastPathComponent()
        if !FileManager.default.isWritableFile(atPath: outDir.path) {
            outDir = AppPaths.sub("adcut")
        }
        let outURL = outDir.appendingPathComponent("\(base).adcut.\(ext)")

        let kept = try await AdCutter.cutVideo(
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
            let remapped = TranscriptPostProcessor.finalizeCues(CutTimeline.remap(cues, keeping: kept))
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

    /// Runs the translation. A draft original (see `SubtitleDraft`) gets its subtitle file together with the first
    /// finished translation; if the translation fails or is cancelled, the original is still saved and shown.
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
        let fromDraft = SubtitleDraft(path: sourcePath, root: AppPaths.pendingSubtitles) != nil
        var shown = false
        do {
            let langs = try await translateIntoTargets(
                jobID: jobID, video: video, cues: cues, sourcePath: sourcePath, sourceLang: sourceLang,
                progressRange: progressRange, stagePrefix: stagePrefix, flag: flag, shown: &shown
            )
            if fromDraft, !shown { keepOriginal(jobID: jobID, draftPath: sourcePath, lang: sourceLang) }
            return langs
        } catch {
            // Quitting: the draft stays where it is and the translation resumes on the next launch.
            if fromDraft, !shown, !isShuttingDown { keepOriginal(jobID: jobID, draftPath: sourcePath, lang: sourceLang) }
            throw error
        }
    }

    /// Saves the draft next to the video and lists it. From here on the job translates that file, so a retry
    /// doesn't recognize the speech again. Does nothing when `path` isn't a draft (anymore).
    func publishDraft(jobID: UUID, video: Video, path: String, lang: String) throws {
        guard let draft = SubtitleDraft(path: path, root: AppPaths.pendingSubtitles) else { return }
        let hasSDH = draft.hasSDH
        let url = outputURL(for: video, suffix: lang, ext: "srt")
        let sdhURL = outputURL(for: video, suffix: "\(lang).sdh", ext: "srt")
        try draft.publish(to: url, sdhTo: sdhURL)
        let model = settings.preset.rawValue
        library.registerSubtitle(videoID: video.id, url: url, lang: lang, kind: "generated", model: model)
        if hasSDH {
            library.registerSubtitle(videoID: video.id, url: sdhURL, lang: lang, kind: "generated-sdh", model: model)
        }
        update(jobID) { $0.kind = .translate(subtitlePath: url.path, sourceLang: lang) }
        if activeStage2?.jobID == jobID { activeStage2?.sourcePath = url.path }
    }

    /// No translation to show: saves the original if it is still a draft, and shows it.
    func keepOriginal(jobID: UUID, draftPath: String, lang: String) {
        guard let job = jobs.first(where: { $0.id == jobID }), let video = library.video(job.videoID) else { return }
        do {
            try publishDraft(jobID: jobID, video: video, path: draftPath, lang: lang)
        } catch {
            // Couldn't be saved: the draft is still there, so a retry can go on from it.
            update(jobID) { $0.kind = .translate(subtitlePath: draftPath, sourceLang: lang) }
            return
        }
        guard case .translate(let path, _)? = jobs.first(where: { $0.id == jobID })?.kind else { return }
        let sdhPath = (path as NSString).deletingPathExtension + ".sdh.srt"
        let showSDH = settings.soundEventTags && library.subtitles(for: video.id).contains { $0.path == sdhPath }
        announceFinishedSubtitle(videoID: video.id, path: showSDH ? sdhPath : path)
    }

    /// Translates `cues` into every configured target language (multi-subtitle). On-device translation runs
    /// several languages concurrently according to the hardware profile; one failing language does not
    /// discard the others. Throws only if every language failed. Returns the languages that succeeded.
    /// `shown` becomes true once a finished translation is announced.
    private func translateIntoTargets(
        jobID: UUID,
        video: Video,
        cues: [Cue],
        sourcePath: String,
        sourceLang: String,
        progressRange: ClosedRange<Double>,
        stagePrefix: String,
        flag: SharedFlag,
        shown: inout Bool
    ) async throws -> [String] {
        let srcCode = sourceLang.isEmpty ? "auto" : sourceLang
        // Skip targets identical to the spoken language (zh vs zh-Hant stay distinct).
        let wanted = settings.allTargetLanguages.filter { $0.lowercased() != srcCode.lowercased() }
        let onlyMissing = jobs.first(where: { $0.id == jobID })?.onlyMissing == true
        let have = onlyMissing ? subtitleLanguages(of: library.subtitles(for: video.id)) : []
        let targets = wanted.filter { !have.contains(SubtitleDedup.normLang($0)) }
        guard !targets.isEmpty else {
            update(jobID) { $0.note = L("원본 언어와 번역 언어가 같아 번역을 건너뛰었습니다") }
            return []
        }
        let (cat, badge) = currentTranslationBadge()
        update(jobID) {
            $0.engineCategory = cat
            $0.engineBadge = targets.count > 1 ? L("\(badge) · \(targets.count)개 언어") : badge
        }
        // Saved progress belongs to the text, not the path: it survives moving a draft next to the video.
        let sourceKey = (try? Data(contentsOf: URL(fileURLWithPath: sourcePath)))
            .map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? sourcePath
        let report = reporter(jobID, flag: flag)
        let lo = progressRange.lowerBound
        let span = progressRange.upperBound - lo
        let makeBilingual = settings.makeBilingual
        let primary = targets.first!
        // The main language is already there: add the other ones without changing what the viewer sees.
        let addsOthersOnly = primary != wanted.first
        if addsOthersOnly { shown = true }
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
        var paths: [String: String] = [:]
        var failures: [(String, String)] = []
        var untranslated = 0
        try await withThrowingTaskGroup(of: (String, Result<[Cue], Error>).self) { group in
            var pending = targets[...]
            func launch() {
                guard let target = pending.popFirst(), let opts = optsByTarget[target] else { return }
                let multi = targets.count > 1
                group.addTask {
                    let translator = SubtitleTranslator(options: opts, sourceKey: sourceKey)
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
                    try publishDraft(jobID: jobID, video: video, path: sourcePath, lang: sourceLang)
                    let trURL = outputURL(for: video, suffix: target, ext: "srt", avoiding: sourcePath)
                    try SubtitleIO.render(translated, format: .srt, content: .translation).write(to: trURL, atomically: true, encoding: .utf8)
                    library.registerSubtitle(videoID: video.id, url: trURL, lang: target, kind: "translated", model: opts.model, cues: translated)
                    // Bilingual ASS only for the primary language to avoid flooding the folder.
                    if makeBilingual && target == primary && !addsOthersOnly {
                        let src = sourceLang.isEmpty ? "orig" : sourceLang
                        let biURL = outputURL(for: video, suffix: "\(target)+\(src)", ext: "ass", avoiding: sourcePath)
                        try SubtitleIO.render(translated, format: .ass, content: .bilingual, title: video.title)
                            .write(to: biURL, atomically: true, encoding: .utf8)
                        library.registerSubtitle(videoID: video.id, url: biURL, lang: target, kind: "bilingual", model: opts.model, cues: translated)
                    }
                    succeeded.append(target)
                    untranslated += translated.filter { $0.translation == nil }.count
                    paths[target] = trURL.path
                    if target == primary && !addsOthersOnly {
                        announceFinishedSubtitle(videoID: video.id, path: trURL.path)
                        shown = true
                    }
                case .failure(let error):
                    failures.append((target, error.shownDescription))
                }
                launch()
            }
        }

        if succeeded.isEmpty, let first = failures.first {
            throw ProcessError.failed(failures.count == 1 ? first.1 : failures.map { "\(languageName($0.0)): \($0.1)" }.joined(separator: "\n"))
        }
        let ok = succeeded.sorted { (targets.firstIndex(of: $0) ?? 0) < (targets.firstIndex(of: $1) ?? 0) }
        if !shown, let path = ok.first.flatMap({ paths[$0] }) {
            // The main language failed: show the first one that worked.
            announceFinishedSubtitle(videoID: video.id, path: path)
            shown = true
        } else if addsOthersOnly || ok.count > 1 {
            // Other languages next to the one shown: an open player only adds them to its menu.
            NotificationCenter.default.post(name: .strixSubtitleReady, object: video.id, userInfo: ["listOnly": true])
        }
        let names = ok.map(languageName).joined(separator: ", ")
        let failNote = failures.isEmpty ? "" : L(" · 실패: ") + failures.map { languageName($0.0) }.joined(separator: ", ")
        update(jobID) {
            $0.note = L("\(cat.title) 완료 (\(names) · \(badge))\(failNote)")
            if untranslated > 0 {
                let warning = L("번역하지 못해 원문을 그대로 둔 줄이 \(untranslated)개 있습니다.")
                $0.error = $0.error.map { $0 + "\n" + warning } ?? warning
            }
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
    func announceFinishedSubtitle(videoID: Int64, path: String) {
        UserDefaults.standard.set(path, forKey: PlayerModel.pickKey(videoID))
        NotificationCenter.default.post(name: .strixSubtitleReady, object: videoID, userInfo: ["path": path])
    }

    /// "Movie.mkv" → "Movie.ko.srt" next to the video (or in Application Support if not writable).
    func outputURL(for video: Video, suffix: String, ext: String, avoiding: String? = nil) -> URL {
        let base = URL(fileURLWithPath: video.path).deletingPathExtension().lastPathComponent
        var dir = URL(fileURLWithPath: video.folder)
        if !settings.saveSidecar || !FileManager.default.isWritableFile(atPath: dir.path) {
            dir = AppPaths.subtitles.appendingPathComponent("\(video.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // 외부 자막과 사용자가 직접 고친 자막은 덮어쓰지 않고 새 이름으로 저장
        let ours = library.replaceableSubtitles(of: video.id)
        func usable(_ url: URL) -> Bool {
            url.path != avoiding && (!FileManager.default.fileExists(atPath: url.path) || ours.contains(url.path))
        }
        var url = dir.appendingPathComponent("\(base).\(suffix).\(ext)")
        var number = 1
        while !usable(url) {
            url = dir.appendingPathComponent("\(base).\(suffix).strix\(number > 1 ? String(number) : "").\(ext)")
            number += 1
        }
        return url
    }
}
