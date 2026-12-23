import Foundation

/// Top-level Whisper transcription orchestrator:
///   AudioExtractor -> SpeechSegmenter (2-Tier VAD) -> LanguageDetector -> ModelSelection
///   -> WhisperBackend (LibWhisper in-process or CLI fallback) + CheckpointStore
///   -> TranscriptPostProcessor + SubtitleLayout.
final class Transcriber: @unchecked Sendable {
    let video: Video
    let options: TranscribeOptions
    let checkpoint: CheckpointStore
    var onPID: (@Sendable (Int32) -> Void)?
    var pauseGate: (@Sendable () async throws -> Void)?
    var onSegment: (@Sendable (RawSegment) -> Void)?

    init(video: Video, options: TranscribeOptions) {
        self.video = video
        self.options = options
        let scope = "\(options.smartVAD ? "vad" : "raw")-\(options.dialogueBoost ? "boost" : "std")"
        self.checkpoint = CheckpointStore(video: video, audioTrack: options.audioTrack, scopeKey: scope)
    }

    func cleanup() {
        checkpoint.cleanup()
    }

    /// Background prefetch for the next queued video: extracts 16 kHz WAV and computes the VAD window plan
    /// into the content-addressed `CheckpointStore` while the current video finishes GPU decoding.
    static func prefetchAudioAndPlan(video: Video, options: TranscribeOptions) async {
        let scope = "\(options.smartVAD ? "vad" : "raw")-\(options.dialogueBoost ? "boost" : "std")"
        let cp = CheckpointStore(video: video, audioTrack: options.audioTrack, scopeKey: scope)
        if Task.isCancelled { return }
        if cp.loadPlan() != nil && FileManager.default.fileExists(atPath: cp.audioWavURL.path) { return }
        guard let audio = try? await AudioExtractor.extract(
            videoPath: video.path,
            duration: video.duration,
            audioTrack: options.audioTrack,
            dialogueBoost: options.dialogueBoost,
            priority: .background,
            to: cp.audioWavURL,
            onPID: nil,
            onProgress: { _ in }
        ) else { return }
        if Task.isCancelled { return }
        if cp.loadPlan() == nil {
            let profile = options.hardwareProfile
            let vadModel = (options.smartVAD && options.useNeuralVAD) ? WhisperCatalog.bestVADModel : nil
            let plan = SpeechSegmenter.segment(
                audio: audio,
                smartVAD: options.smartVAD,
                vadModel: vadModel,
                threads: max(2, min(4, options.threads)),
                maxWindow: profile.maxWindowSeconds,
                softSplit: profile.softSplitSeconds
            )
            cp.savePlan(plan)
        }
    }

    func run(progress: @escaping @Sendable (TranscribeProgress) -> Void) async throws -> TranscribeResult {
        let profile = options.hardwareProfile
        await WhisperSession.shared.setIdleEvict(seconds: profile.residentIdleEvictSeconds)
        await WhisperSession.shared.setCacheCapacity(profile.residentModelCapacity)

        // 0) Fail-fast preflight check BEFORE spending time on audio extraction / VAD
        if options.modelPath.isEmpty {
            guard WhisperCatalog.hasAnyModel else { throw TranscribeError.noModel }
        } else if !FileManager.default.fileExists(atPath: options.modelPath) {
            throw TranscribeError.noModel
        }

        let effectiveGPUMode: WhisperGPUMode = (options.gpuMode == .cpuOnly && options.useGPU) ? .assisted : options.gpuMode
        var backend = try WhisperBackendFactory.resolve(
            gpuMode: effectiveGPUMode,
            gpuDeviceIndex: options.gpuDeviceIndex,
            useResidentEngine: options.useResidentEngine
        )

        // 1) Extract 16 kHz mono WAV once (memory-mapped thereafter)
        progress(TranscribeProgress(fraction: 0.01, message: L("오디오 추출 중")))
        let audio = try await AudioExtractor.extract(
            videoPath: video.path,
            duration: video.duration,
            audioTrack: options.audioTrack,
            dialogueBoost: options.dialogueBoost,
            priority: options.priority,
            to: checkpoint.audioWavURL,
            onPID: onPID
        ) { frac in
            progress(TranscribeProgress(fraction: 0.05 * frac, message: L("오디오 추출 중")))
        }
        try Task.checkCancellation()

        // 2) Segment speech windows (Tier 1: opt-in neural VAD, Tier 2: built-in vDSP local-adaptive VAD)
        progress(TranscribeProgress(fraction: 0.06, message: L("음성 구간 분석 중")))
        let vadModel = (options.smartVAD && options.useNeuralVAD) ? WhisperCatalog.bestVADModel : nil
        let plan: SpeechSegmenter.Plan
        if let cachedPlan = checkpoint.loadPlan() {
            plan = cachedPlan
        } else {
            plan = SpeechSegmenter.segment(
                audio: audio,
                smartVAD: options.smartVAD,
                vadModel: vadModel,
                threads: options.threads,
                maxWindow: profile.maxWindowSeconds,
                softSplit: profile.softSplitSeconds
            )
            checkpoint.savePlan(plan)
        }

        // 3) Pre-pass language identification BEFORE final model lock (so auto + ja routes to Kotoba)
        var resolvedLang = whisperLanguageCode(options.language)
        if resolvedLang == "auto" {
            if let cachedLang = checkpoint.loadDetectedLanguage() {
                resolvedLang = cachedLang.language
            } else {
                let explicitModel = options.modelPath.isEmpty ? nil : WhisperCatalog.allModels().first { $0.url.path == options.modelPath }
                if let probeModel = WhisperCatalog.pickForLanguageID(preferred: explicitModel, preset: options.preset) {
                    progress(TranscribeProgress(fraction: 0.07, message: L("언어 감지 중")))
                    try await pauseGate?()
                    let detected = await LanguageDetector.detect(
                        audio: audio,
                        windows: plan.windows,
                        backend: backend,
                        probeModel: probeModel,
                        threads: options.threads,
                        priority: options.priority,
                        workDir: checkpoint.dir,
                        onPID: onPID
                    )
                    checkpoint.saveDetectedLanguage(detected)
                    resolvedLang = detected.language
                }
            }
        }

        // 4) Select final Whisper model using the resolved language and hardware profile ceiling
        guard let model = WhisperCatalog.pick(preset: options.preset, language: resolvedLang, override: options.modelPath, profile: profile),
              FileManager.default.fileExists(atPath: model.url.path) else {
            throw TranscribeError.noModel
        }

        var configHash = options.cacheKey(resolvedModelPath: model.url.path, resolvedLanguage: resolvedLang, usesGPU: backend.kind.usesGPU)
        let totalSpeech = max(1.0, plan.totalSpeech)
        let useInternalVAD = options.smartVAD && !plan.usedSileroVAD && vadModel != nil

        // 5) Transcribe each contiguous SpeechWindow (resumable via CheckpointStore)
        var allSegments: [RawSegment] = []
        var finalLang = resolvedLang == "auto" ? "" : resolvedLang
        var doneSpeech = 0.0
        var processedThisRun = 0.0
        var brokenSpeech = 0.0
        var passStart = Date()
        var next = 0

        while next < plan.windows.count {
            let idx = next
            let window = plan.windows[idx]
            next += 1
            let runStart = passStart
            try Task.checkCancellation()
            try await pauseGate?()

            if let cached = checkpoint.loadWindow(window.index, configHash: configHash) {
                allSegments += cached.segments
                // Resumed windows still reach the player's provisional subtitles.
                if let onSegment { cached.segments.forEach(onSegment) }
                if finalLang.isEmpty && !cached.language.isEmpty { finalLang = cached.language }
                doneSpeech += window.duration
                continue
            }

            let baseSpeech = doneSpeech
            let processedBefore = processedThisRun
            let winDur = window.duration
            let totalWindows = plan.windows.count

            let decodeCfg = DecodeConfig(
                language: finalLang.isEmpty ? resolvedLang : finalLang,
                threads: options.threads,
                beam: options.beam,
                maxContext: window.resetContext ? 0 : 64,
                noContext: window.resetContext,
                prompt: options.prompt,
                carryInitialPrompt: !options.prompt.isEmpty,
                suppressNonSpeech: !options.soundTags,
                noSpeechThold: 0.60,
                entropyThold: 2.40,
                logprobThold: -1.00,
                vadModelPath: useInternalVAD ? vadModel?.url.path : nil,
                priority: options.priority
            )

            final class LivePreviewState: @unchecked Sendable {
                private let lock = NSLock()
                private var _line = ""
                var line: String {
                    get { lock.lock(); defer { lock.unlock() }; return _line }
                    set { lock.lock(); _line = newValue; lock.unlock() }
                }
            }
            let preview = LivePreviewState()
            let externalOnSegment = onSegment

            progress(TranscribeProgress(
                fraction: 0.08 + 0.89 * (baseSpeech / totalSpeech),
                message: L("음성 인식 중 (\(idx + 1)/\(totalWindows) · \(model.family))"),
                eta: nil
            ))

            var (segments, segLang) = try await backend.transcribe(
                window: window,
                audio: audio,
                model: model,
                config: decodeCfg,
                workDir: checkpoint.dir,
                onPID: onPID,
                onSegment: { seg in
                    if !TranscriptQuality.isBrokenLine(seg.text) { externalOnSegment?(seg) }
                    let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        preview.line = String(trimmed.prefix(34))
                    }
                }
            ) { winFrac in
                let done = baseSpeech + winDur * winFrac
                let elapsed = Date().timeIntervalSince(runStart)
                let rate = (processedBefore + winDur * winFrac) / max(1.0, elapsed)
                let eta = rate > 0.05 ? max(0, (totalSpeech - done) / rate) : nil
                let speedStr = rate >= 0.2 ? String(format: L(" · %.1f배속"), rate) : ""
                let snippet = preview.line.isEmpty ? "" : " · 「\(preview.line)」"
                progress(TranscribeProgress(
                    fraction: 0.08 + 0.89 * min(1.0, done / totalSpeech),
                    message: L("음성 인식 (\(idx + 1)/\(totalWindows)\(speedStr))\(snippet)"),
                    eta: eta
                ))
            }

            // 5a) Broken output (see TranscriptQuality). From the GPU: start over on the CPU, because earlier
            // windows may be damaged too. From the CPU: reload the model and decode this window once more.
            var stillBroken = false
            if TranscriptQuality.isBroken(segments.map(\.text)) {
                if backend.kind.usesGPU,
                   let cpu = try? WhisperBackendFactory.resolve(gpuMode: .cpuOnly, useResidentEngine: options.useResidentEngine) {
                    progress(TranscribeProgress(fraction: 0.08, message: L("GPU 인식 결과가 깨져 CPU로 다시 인식합니다")))
                    backend = cpu
                    configHash = options.cacheKey(resolvedModelPath: model.url.path, resolvedLanguage: resolvedLang, usesGPU: false)
                    allSegments = []
                    finalLang = resolvedLang == "auto" ? "" : resolvedLang
                    doneSpeech = 0
                    processedThisRun = 0
                    passStart = Date()
                    next = 0
                    continue
                }
                progress(TranscribeProgress(
                    fraction: 0.08 + 0.89 * min(1.0, baseSpeech / totalSpeech),
                    message: L("인식 결과가 깨진 구간을 다시 인식 중 (\(idx + 1)/\(totalWindows))")
                ))
                await WhisperSession.shared.evict()
                var retryCfg = decodeCfg
                retryCfg.beam = 5
                retryCfg.noContext = true
                retryCfg.maxContext = 0
                let (again, againLang) = try await backend.transcribe(
                    window: window, audio: audio, model: model, config: retryCfg, workDir: checkpoint.dir,
                    onPID: onPID, onSegment: nil, onProgress: { _ in }
                )
                if !again.isEmpty,
                   TranscriptQuality.brokenShare(again.map(\.text)) < TranscriptQuality.brokenShare(segments.map(\.text)) {
                    segments = again
                    segLang = againLang
                }
                stillBroken = TranscriptQuality.isBroken(segments.map(\.text))
            }

            if finalLang.isEmpty && !segLang.isEmpty { finalLang = segLang }

            // 5b) Pass 2 — Adaptive vDSP + Beam-5 precision re-decode ONLY for genuinely low-confidence segments
            var refinedSegments = segments
            var maxPass2 = profile.pass2MaxCandidates(for: options.preset)
            #if arch(x86_64)
            // Intel CPU에서는 beam 5 재인식이 비쌈 (측정: 3분 분량에 96초, 전체의 28%).
            // 균형 프리셋은 구간마다 가장 확신이 낮은 1줄만 다시 다듬음 (고품질 이상은 그대로).
            if options.preset == .balanced && !backend.kind.usesGPU { maxPass2 = min(maxPass2, 1) }
            #endif
            let probThold = profile.pass2ProbThreshold(for: options.preset)
            if maxPass2 > 0,
               options.beam == 1,
               let libBackend = backend as? LibWhisperBackend {
                refinedSegments = await refineLowConfidenceSegments(
                    segments: segments,
                    audio: audio,
                    backend: libBackend,
                    model: model,
                    baseConfig: decodeCfg,
                    resolvedLanguage: finalLang.isEmpty ? resolvedLang : finalLang,
                    probThreshold: probThold,
                    maxCandidates: maxPass2
                ) { detail in
                    progress(TranscribeProgress(
                        fraction: 0.08 + 0.89 * min(1.0, (baseSpeech + winDur) / totalSpeech),
                        message: L("정밀 보정 중 (\(idx + 1)/\(totalWindows) · \(detail))"),
                        eta: nil
                    ))
                }
            }

            if stillBroken {
                // Not cached, so trying the job again decodes this window again. Only its readable lines are kept.
                brokenSpeech += winDur
                allSegments += refinedSegments.filter { !TranscriptQuality.isBrokenLine($0.text) }
                doneSpeech += winDur
                processedThisRun += winDur
                continue
            }

            try checkpoint.saveWindow(
                CheckpointStore.WindowCache(windowIndex: window.index, segments: refinedSegments, language: segLang.isEmpty ? finalLang : segLang),
                configHash: configHash
            )
            allSegments += refinedSegments
            doneSpeech += winDur
            processedThisRun += winDur
        }

        let brokenShare = min(1, brokenSpeech / totalSpeech)
        guard brokenShare <= TranscriptQuality.maxBrokenSpeechShare else { throw TranscribeError.brokenOutput }

        // 6) Post-process (multi-signal hallucination gate + O(n) loop collapse + NaturalLanguage subtitle layout)
        progress(TranscribeProgress(fraction: 0.98, message: L("자막 정리 · 문장 재구성 중")))
        let langOut = finalLang.isEmpty ? "und" : finalLang
        let cues = TranscriptPostProcessor.process(
            allSegments,
            language: langOut,
            filterHallucinations: options.filterHallucinations,
            lineLength: options.lineLength,
            keepSoundTags: options.soundTags
        )
        guard !cues.isEmpty else { throw TranscribeError.noSpeech }

        // One recognition, two subtitles: the SDH one as decoded, the plain one with the tags taken out.
        return TranscribeResult(
            cues: options.soundTags ? SoundTags.plainCues(from: cues) : cues,
            language: langOut,
            modelFamily: model.family,
            backend: backend.kind,
            sdhCues: options.soundTags ? cues : nil,
            warning: TranscriptQuality.warning(cues: cues, duration: video.duration, brokenSpeechShare: brokenShare)
        )
    }

    /// Pass 2 Adaptive Precision Re-Decode:
    /// Targets only low-confidence segments (`avgProb < 0.66`), enhances their PCM in-memory via macOS Accelerate (`AudioDSP`),
    /// and re-decodes with `beam = 5` + preceding confirmed context. Replaces the original only if confidence strictly improves.
    private func refineLowConfidenceSegments(
        segments: [RawSegment],
        audio: MappedAudio,
        backend: LibWhisperBackend,
        model: WhisperModel,
        baseConfig: DecodeConfig,
        resolvedLanguage: String,
        probThreshold: Double,
        maxCandidates: Int,
        onStatus: @escaping @Sendable (String) -> Void
    ) async -> [RawSegment] {
        guard !segments.isEmpty else { return segments }
        let candidateIndices = segments.indices
            .filter { i in
                let s = segments[i]
                let dur = s.end - s.start
                return dur >= 1.2 && dur <= 26.0 && s.avgProb < probThreshold && s.noSpeechProb < 0.75 && !s.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { segments[$0].avgProb < segments[$1].avgProb }
            .prefix(maxCandidates)

        guard !candidateIndices.isEmpty else { return segments }

        var out = segments
        for (step, segIdx) in candidateIndices.enumerated() {
            if Task.isCancelled { break }
            let orig = out[segIdx]
            let padStart = max(0, orig.start - 0.35)
            let padEnd = min(audio.duration, orig.end + 0.35)
            guard padEnd - padStart >= 1.0 else { continue }

            onStatus("vDSP + Beam5 \(step + 1)/\(candidateIndices.count)")

            let rawSamples = audio.readFloatSamples(start: padStart, end: padEnd)
            guard !rawSamples.isEmpty else { continue }
            let boosted = AudioDSP.enhanceDialogue(rawSamples)

            // Carry previous confirmed line as local context prompt for continuity
            var localPrompt = baseConfig.prompt
            if segIdx > 0 {
                let prevText = out[segIdx - 1].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !prevText.isEmpty {
                    localPrompt = localPrompt.isEmpty ? prevText : "\(localPrompt) \(prevText)"
                }
            }

            var pass2Cfg = baseConfig
            pass2Cfg.language = resolvedLanguage
            pass2Cfg.beam = 5
            pass2Cfg.prompt = localPrompt
            pass2Cfg.carryInitialPrompt = !localPrompt.isEmpty
            pass2Cfg.vadModelPath = nil

            let subWindow = SpeechWindow(index: segIdx, start: padStart, end: padEnd, resetContext: true)
            guard let (newSegs, _) = try? await backend.transcribeSamples(
                samples: boosted,
                window: subWindow,
                model: model,
                config: pass2Cfg
            ), !newSegs.isEmpty else { continue }

            let combinedText = newSegs.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !combinedText.isEmpty else { continue }

            let newAvgProb = newSegs.reduce(0.0) { $0 + $1.avgProb } / Double(newSegs.count)
            let newNoSpeech = newSegs.reduce(0.0) { $0 + $1.noSpeechProb } / Double(newSegs.count)

            // Accept Pass 2 only when confidence genuinely improves and speech likelihood does not degrade
            if newAvgProb > orig.avgProb + 0.04 && newNoSpeech <= orig.noSpeechProb + 0.10 {
                let mergedTokens = newSegs.flatMap(\.tokens)
                out[segIdx] = RawSegment(
                    start: orig.start,
                    end: orig.end,
                    text: combinedText,
                    tokens: mergedTokens,
                    avgProb: newAvgProb,
                    noSpeechProb: newNoSpeech
                )
            }
        }
        return out
    }
}
