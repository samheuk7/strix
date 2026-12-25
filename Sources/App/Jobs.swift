import Foundation
import AppKit
import Combine

@MainActor
final class JobQueue: ObservableObject {
    @Published private(set) var jobs: [Job] = []
    /// 앱을 다시 열어도 멈춘 상태를 유지합니다.
    @Published var userPaused = UserDefaults.standard.bool(forKey: "jobs.userPaused") {
        didSet {
            if !PerfTest.requested { UserDefaults.standard.set(userPaused, forKey: "jobs.userPaused") }
            applyPause()
        }
    }
    @Published private(set) var playingCount = 0
    @Published private(set) var isDualLaneActive = false
    @Published var sleepAfterBatch = false {
        didSet { if !sleepAfterBatch { cancelPendingSleep() } }
    }
    @Published private(set) var sleepCountdown: Int?

    private var sleepTask: Task<Void, Never>?

    let library: LibraryStore
    let settings: AppSettings

    // Lane 1: Whisper ASR (libwhisper) — 사양·메모리에 따라 여러 개를 동시에 돌릴 수 있습니다.
    struct WhisperLane {
        var task: Task<Void, Never>
        let flag: SharedFlag
    }
    var whisperLanes: [UUID: WhisperLane] = [:]
    /// 지금 동시에 돌고 있는 자막 생성 수 / 이 Mac에서 허용하는 최대 수 (UI 표시용)
    @Published private(set) var whisperRunningCount = 0
    @Published private(set) var whisperConcurrencyLimit = 1
    /// 동시 개수를 줄인 이유 (화면 표시용, 줄이지 않았으면 nil)
    @Published private(set) var concurrencyNote: String?
    private var lastSentParallel = 0
    private var lastFailure: (message: String, at: Date)?

    // Lane 2: Translation (Apple On-Device / Cloud AI) & AdCut
    private var postTask: Task<Void, Never>?
    private var postID: UUID?
    private let postFlag = SharedFlag()
    private var stage2Queue: [Stage2Handoff] = []
    var activeStage2: Stage2Handoff?
    /// Quitting: cancelled tasks must not touch files or the saved job list anymore.
    private(set) var isShuttingDown = false

    // Background audio+VAD prefetch for the next queued Whisper job
    private var prefetchTask: Task<Void, Never>?
    private var prefetchedVideoID: Int64?

    private var playing: Set<UUID> = []
    /// Videos on screen right now (player token → video id). Their own subtitle jobs keep running
    /// even with "pause jobs while playing", since that subtitle is what the viewer is waiting for.
    private var playingVideos: [UUID: Int64] = [:]
    /// Videos showing real-time captions. Their own job is held while they play, so the captions
    /// (which must keep up with playback) get the CPU; it continues when playback pauses or stops.
    private var realtimeVideos: Set<Int64> = []

    /// Playing videos whose subtitle job may keep running during playback.
    private var exemptVideoIDs: Set<Int64> { viewedVideoIDs.subtracting(realtimeVideos) }
    private var viewedVideoIDs: Set<Int64> { Set(playingVideos.values) }

    func setRealtimeCaptioning(_ videoID: Int64, _ on: Bool) {
        if on { realtimeVideos.insert(videoID) } else { realtimeVideos.remove(videoID) }
        applyPause()
    }

    private var settingsObservers: Set<AnyCancellable> = []

    init(library: LibraryStore, settings: AppSettings) {
        self.library = library
        self.settings = settings
        restore()
        pump()
        // 설정 화면에서 동시 자막 생성 개수를 바꾸면 바로 반영
        settings.$whisperConcurrency
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.pump() }
            }
            .store(in: &settingsObservers)
        // 두 번째 작업부터는 메모리·발열 여유가 생길 때 시작하므로, 주기적으로 · 발열 상태가 바뀔 때 다시 확인합니다.
        Timer.publish(every: 20, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { @MainActor in self?.recheckConcurrency() }
            }
            .store(in: &settingsObservers)
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.recheckConcurrency() }
            }
            .store(in: &settingsObservers)
    }

    /// 자막 생성 자리가 남아 있고 대기 중인 자막 생성이 있으면 다시 시작을 시도합니다.
    private func recheckConcurrency() {
        guard !isPaused else { return }
        let waiting = jobs.contains { j in
            guard j.state == .queued else { return false }
            if case .transcribe = j.kind { return true }
            return false
        }
        if waiting || concurrencyNote != nil { pump() }
    }

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }
    var failedCount: Int { jobs.filter { $0.state == .failed || $0.state == .cancelled }.count }
    var queuedCount: Int { jobs.filter { $0.state == .queued }.count }
    var isPaused: Bool { userPaused || (settings.pauseJobsWhilePlaying && playingCount > 0) }

    /// Combined estimated remaining seconds for active jobs that currently report ETA.
    var totalActiveETA: Double? {
        let etas = jobs.filter { $0.state == .running }.compactMap(\.eta).filter { $0 > 0 }
        guard !etas.isEmpty else { return nil }
        return etas.max()
    }

    /// Display ordering: running/paused pinned at top, queued next in execution order, finished below (most recent first).
    nonisolated static func displayOrder(_ list: [Job]) -> [Job] { JobOrdering.displayOrder(list) }

    // MARK: Playback coupling

    func setPlaying(_ token: UUID, _ isPlaying: Bool, videoID: Int64? = nil) {
        if isPlaying { playing.insert(token) } else { playing.remove(token) }
        if isPlaying, let videoID { playingVideos[token] = videoID } else { playingVideos[token] = nil }
        playingCount = playing.count
        applyPause()
    }

    /// Whether a running job should be held: the user paused everything, or a video is playing and this
    /// job isn't for that video.
    private func shouldPause(jobID: UUID?) -> Bool {
        if userPaused { return true }
        // Real-time captions need the CPU: the playing video's own job waits, whatever the setting says.
        // Its translation is the last, light step before the finished subtitle replaces the captions: it goes on.
        if let jobID, jobID == postID, let job = jobs.first(where: { $0.id == jobID }),
           job.kind != .cutAds, viewedVideoIDs.contains(job.videoID) { return false }
        if let jobID, let job = jobs.first(where: { $0.id == jobID }),
           realtimeVideos.contains(job.videoID), viewedVideoIDs.contains(job.videoID) { return true }
        guard settings.pauseJobsWhilePlaying, playingCount > 0 else { return false }
        if let jobID, let job = jobs.first(where: { $0.id == jobID }),
           exemptVideoIDs.contains(job.videoID) { return false }
        return true
    }

    private func applyPause() {
        var anyResumed = false
        let lanes: [(UUID?, SharedFlag)] = whisperLanes.map { ($0.key, $0.value.flag) } + [(postID, postFlag)]
        for (jobID, flag) in lanes {
            let pause = shouldPause(jobID: jobID)
            guard flag.value != pause else { continue }
            flag.value = pause
            signalProcess(flag.pid, pause: pause)
            if !pause { anyResumed = true }
            if let jobID, let i = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[i].state = pause ? .paused : .running
            }
        }
        if anyResumed || !isPaused || !viewedVideoIDs.isEmpty { pump() }
    }

    // MARK: Enqueue

    func enqueueTranscribe(_ ids: [Int64], translateAfter: Bool? = nil) {
        let t = settings.enableTranslation && (translateAfter ?? settings.autoTranslateAfterTranscribe)
        let engineLabel = L("음성 인식 · CPU")
        let badge = t ? "\(engineLabel) → \(settings.translationProvider.shortBadge) (\(settings.targetLanguagesLabel))" : engineLabel
        for id in ids {
            guard let v = library.video(id) else { continue }
            if jobs.contains(where: { $0.videoID == id && $0.state.isActive && $0.kind == .transcribe(translateAfter: t) }) { continue }
            if t, jobs.contains(where: { $0.videoID == id && isWaitingDraft($0) }) { continue }
            jobs.append(Job(
                videoID: id,
                title: v.title,
                kind: .transcribe(translateAfter: t),
                engineCategory: .transcribe,
                engineBadge: badge
            ))
        }
        persist()
        pump()
    }

    /// Speech already recognized, translation still to do (a job restored after quitting).
    private func isWaitingDraft(_ job: Job) -> Bool {
        guard job.state.isActive, case .translate(let path, _) = job.kind else { return false }
        return SubtitleDraft(path: path, root: AppPaths.pendingSubtitles) != nil
    }

    /// Cancels jobs. One whose speech was already recognized still gets its original saved as a normal subtitle.
    private func markCancelled(_ ids: Set<UUID>) {
        var drafts: [(UUID, String, String)] = []
        for h in stage2Queue where ids.contains(h.jobID) { drafts.append((h.jobID, h.sourcePath, h.sourceLang)) }
        // Being translated right now: saved here, because clearing the list or quitting before the translation
        // has stopped would otherwise lose the recognized text.
        if let h = activeStage2, ids.contains(h.jobID), SubtitleDraft(path: h.sourcePath, root: AppPaths.pendingSubtitles) != nil {
            drafts.append((h.jobID, h.sourcePath, h.sourceLang))
        }
        for job in jobs where ids.contains(job.id) && isWaitingDraft(job) {
            if case .translate(let path, let lang) = job.kind { drafts.append((job.id, path, lang)) }
        }
        stage2Queue.removeAll { ids.contains($0.jobID) }
        for i in jobs.indices where ids.contains(jobs[i].id) {
            jobs[i].state = .cancelled
            jobs[i].message = ""
            jobs[i].eta = nil
        }
        // Last: showing the original in an open player can start the next jobs right away.
        for (id, path, lang) in drafts { keepOriginal(jobID: id, draftPath: path, lang: lang) }
    }

    func enqueueTranslate(_ sub: SubtitleFile) {
        guard let v = library.video(sub.videoID) else { return }
        let (cat, badge) = currentTranslationBadge()
        jobs.append(Job(
            videoID: sub.videoID,
            title: v.title,
            kind: .translate(subtitlePath: sub.path, sourceLang: sub.lang),
            engineCategory: cat,
            engineBadge: badge
        ))
        persist(); pump()
    }

    /// Translates subtitles the videos already have, without recognizing the speech again. Videos with nothing
    /// to translate, or with a translation already waiting, are left out. Returns how many jobs were added.
    @discardableResult
    func enqueueTranslateExisting(_ ids: [Int64]) -> Int {
        guard settings.enableTranslation else { return 0 }
        let (cat, badge) = currentTranslationBadge()
        var added = 0
        for id in ids {
            guard let v = library.video(id), let sub = translationSource(for: id) else { continue }
            let busy = jobs.contains { j in
                guard j.videoID == id, j.state.isActive else { return false }
                switch j.kind {
                case .translate: return true
                case .transcribe(let translateAfter): return translateAfter
                case .cutAds: return false
                }
            }
            if busy { continue }
            jobs.append(Job(
                videoID: id,
                title: v.title,
                kind: .translate(subtitlePath: sub.path, sourceLang: sub.lang),
                engineCategory: cat,
                engineBadge: badge,
                onlyMissing: true
            ))
            added += 1
        }
        if added > 0 { persist(); pump() }
        return added
    }

    /// The original subtitle to translate: made from the sound first, then a file from elsewhere (plain before SDH).
    /// nil when there is none or every translation language already has a subtitle.
    private func translationSource(for videoID: Int64) -> SubtitleFile? {
        let subs = library.subtitles(for: videoID)
        let have = subtitleLanguages(of: subs)
        guard settings.allTargetLanguages.contains(where: { !have.contains(SubtitleDedup.normLang($0)) }) else { return nil }
        if let made = subs.last(where: { $0.kind == "generated" }) { return made }
        let files = subs.filter { $0.kind == "sidecar" }
        if let plain = files.first(where: { !SubtitleIO.isSDH(fileName: $0.fileName) }) ?? files.first { return plain }
        return subs.last(where: { $0.kind == "generated-sdh" })
    }

    /// Languages a video has its own subtitle in (a two-language file doesn't count).
    func subtitleLanguages(of subs: [SubtitleFile]) -> Set<String> {
        Set(subs.filter { $0.kind != "bilingual" }.map { s in
            let lang = SubtitleDedup.normLang(s.lang)
            guard lang.isEmpty else { return lang }
            // "Movie.srt" doesn't say its language: look at the text.
            let cues = (try? SubtitleIO.load(URL(fileURLWithPath: s.path))) ?? []
            return SubtitleDedup.normLang(OnDeviceTranslationHelper.detectSourceCode(from: cues, fallback: ""))
        })
    }

    func currentTranslationBadge() -> (JobEngineCategory, String) {
        switch settings.translationProvider {
        case .onDevice:
            return (.onDeviceTranslate, L("Apple 온디바이스"))
        case .openai:
            let model = settings.openAIModel.isEmpty ? "API" : settings.openAIModel
            return (.aiTranslate, L("외부 AI · \(model)"))
        }
    }

    func enqueueCutAds(_ ids: [Int64]) {
        for id in ids {
            guard let v = library.video(id) else { continue }
            if jobs.contains(where: { $0.videoID == id && $0.state.isActive && $0.kind == .cutAds }) { continue }
            jobs.append(Job(videoID: id, title: v.title, kind: .cutAds))
        }
        persist(); pump()
    }

    func cancel(_ id: UUID) {
        guard jobs.contains(where: { $0.id == id }) else { return }
        if let lane = whisperLanes[id] {
            if lane.flag.value { signalProcess(lane.flag.pid, pause: false) }
            lane.task.cancel()
        }
        if postID == id {
            if postFlag.value { signalProcess(postFlag.pid, pause: false) }
            postTask?.cancel()
        }
        markCancelled([id])
        persist()
        pump()
    }

    /// 이 영상들의 끝나지 않은 작업을 모두 취소합니다.
    func cancelJobs(ofVideos ids: Set<Int64>) {
        for job in jobs where job.state.isActive && ids.contains(job.videoID) { cancel(job.id) }
    }

    /// 확인 창에서 고른 구간을 기억합니다 (아직 자르지 않음).
    func saveCuts(_ id: UUID, _ cuts: [CutCandidate]) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].needsCutReview, jobs[i].cuts != cuts else { return }
        jobs[i].cuts = cuts
        persist()
    }

    /// 사용자가 확인한 광고 구간을 자르기 시작합니다.
    func approveCuts(_ id: UUID, _ cuts: [CutCandidate]) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].needsCutReview else { return }
        jobs[i].cuts = cuts
        jobs[i].cutsApproved = true
        jobs[i].note = nil
        retry(id)
    }

    func retry(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = .queued; jobs[i].error = nil; jobs[i].progress = 0; jobs[i].message = ""; jobs[i].eta = nil
        persist(); pump()
    }

    func retryAllFailed() {
        var changed = false
        for i in jobs.indices where jobs[i].state == .failed || jobs[i].state == .cancelled {
            jobs[i].state = .queued
            jobs[i].error = nil
            jobs[i].progress = 0
            jobs[i].message = ""
            jobs[i].eta = nil
            changed = true
        }
        if changed { persist(); pump() }
    }

    func cancelAllQueued() {
        // Jobs waiting for their translation are "running" but nothing works on them yet.
        let ids = Set(jobs.filter { $0.state == .queued }.map(\.id) + stage2Queue.map(\.jobID))
        markCancelled(ids)
        if !ids.isEmpty { persist(); updateDualLaneState() }
    }

    func moveToFront(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state == .queued else { return }
        let j = jobs.remove(at: i)
        let firstQueued = jobs.firstIndex(where: { $0.state == .queued }) ?? jobs.count
        jobs.insert(j, at: firstQueued)
        persist()
        schedulePrefetch()
    }

    func shutdown() {
        cancelPendingSleep()
        BatchPowerController.shared.setJobsActive(false)
        prefetchTask?.cancel()
        prefetchTask = nil
        for flag in whisperLanes.values.map(\.flag) + [postFlag] {
            if flag.pid > 0 {
                signalProcess(flag.pid, pause: false)
                kill(flag.pid, SIGTERM)
                flag.pid = 0
            }
        }
        for lane in whisperLanes.values { lane.task.cancel() }
        postTask?.cancel()
        persist()
        isShuttingDown = true
    }

    func cancelPendingSleep() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepCountdown = nil
    }

    private func handleJobCompletion(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        let elapsedSec = job.startedAt.map { max(1, Date().timeIntervalSince1970 - $0) }
        let elapsedTag = elapsedSec.map { ", \(L("소요")) \(Fmt.time($0))" } ?? ""
        if let baseNote = job.note, !baseNote.contains(", \(L("소요")) ") {
            update(jobID) { $0.note = baseNote + elapsedTag; $0.message = baseNote + elapsedTag }
        }
        if settings.notifyOnJobComplete {
            let finalNote = jobs.first(where: { $0.id == jobID })?.note ?? L("작업 완료")
            CompletionNotifier.shared.notifyJobCompleted(videoID: job.videoID, title: job.title, subtitle: finalNote)
        }
    }

    /// 취소한 작업이 멈췄을 때. 그사이 '다시 시도'를 눌렀으면 대기 상태를 그대로 둡니다.
    private func finishCancelled(_ id: UUID) {
        update(id) {
            if $0.state != .queued { $0.state = .cancelled }
            $0.eta = nil
        }
    }

    private func finishFailed(_ id: UUID, _ error: Error) {
        let message = error.shownDescription
        update(id) { $0.state = .failed; $0.error = message; $0.eta = nil }
        guard settings.notifyOnJobComplete, !isShuttingDown, let job = jobs.first(where: { $0.id == id }) else { return }
        // 같은 이유로 잇따라 실패하면 (모델 없음, 서버 끊김 등) 한 번만 알림
        if let last = lastFailure, last.message == message, Date().timeIntervalSince(last.at) < 600 { return }
        lastFailure = (message, Date())
        CompletionNotifier.shared.notifyJobCompleted(videoID: nil, title: job.title, subtitle: "\(JobState.failed.label): \(message)")
    }

    private func checkBatchSleepTrigger() {
        let anyRunningOrQueued = (!whisperLanes.isEmpty || postTask != nil || !stage2Queue.isEmpty || queuedCount > 0)
        BatchPowerController.shared.setJobsActive(settings.preventSleepDuringJobs && anyRunningOrQueued && !isPaused)
        if !anyRunningOrQueued && sleepAfterBatch && sleepTask == nil {
            sleepAfterBatch = false
            sleepCountdown = 10
            sleepTask = Task { @MainActor [weak self] in
                for sec in stride(from: 10, through: 1, by: -1) {
                    guard let self, !Task.isCancelled else { return }
                    self.sleepCountdown = sec
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard let self, !Task.isCancelled else { return }
                self.sleepCountdown = nil
                self.sleepTask = nil
                BatchPowerController.shared.sleepMacNow()
            }
        }
    }

    func clearFinished() {
        jobs.removeAll { !$0.state.isActive && !$0.needsCutReview }
        persist()
    }

    // MARK: Dual-Lane Pipelined Execution

    private func updateDualLaneState() {
        let dual = (whisperLanes.count + (postTask != nil ? 1 : 0)) >= 2
        if isDualLaneActive != dual { isDualLaneActive = dual }
        if whisperRunningCount != whisperLanes.count { whisperRunningCount = whisperLanes.count }
        let running = (!whisperLanes.isEmpty || postTask != nil) && !isPaused
        BatchPowerController.shared.setJobsActive(settings.preventSleepDuringJobs && running)
    }

    func pump() {
        updateDualLaneState()
        if userPaused { return }
        // While a video plays with "pause jobs while playing", only that video's subtitle job may start.
        let onlyPlaying = isPaused
        let playingIDs = exemptVideoIDs
        let viewedIDs = viewedVideoIDs
        if onlyPlaying && viewedIDs.isEmpty { return }
        let dualLane = settings.hardwareProfile.enableDualLanePipeline

        // Lane 2 (Post-processing: Stage-2 translation handoffs, standalone translations, AdCut)
        // While a video plays, only its own translation may start.
        if postTask == nil && (dualLane || whisperLanes.isEmpty) {
            if let next = stage2Queue.firstIndex(where: { !onlyPlaying || viewedIDs.contains($0.video.id) }) {
                startStage2(stage2Queue.remove(at: next))
            } else if let idx = jobs.firstIndex(where: { j in
                guard j.state == .queued else { return false }
                switch j.kind {
                case .translate: return !onlyPlaying || viewedIDs.contains(j.videoID)
                case .cutAds: return !onlyPlaying
                case .transcribe: return false
                }
            }) {
                startPostJob(at: idx)
            }
        }

        // Lane 1 (Whisper ASR): 허용 개수만큼 동시에 시작합니다. 두 번째부터는 메모리·발열 여유가 있을 때만.
        let limit = dualLane ? targetWhisperConcurrency() : 1
        if whisperConcurrencyLimit != limit { whisperConcurrencyLimit = limit }
        if lastSentParallel != limit {
            lastSentParallel = limit
            Task { await WhisperSession.shared.setMaxParallel(limit) }
        }
        var note = Self.limitReason(settings: settings, dualLane: dualLane)
        // Other jobs are held (stopped, not running) while a video plays, so its own job may take one extra lane.
        let laneCap = limit + (onlyPlaying ? 1 : 0)
        while whisperLanes.count < laneCap && (dualLane || onlyPlaying || postTask == nil) {
            if !whisperLanes.isEmpty, !onlyPlaying, let why = Self.headroomBlocker() {
                note = why
                break
            }
            guard let idx = jobs.firstIndex(where: { j in
                guard j.state == .queued, whisperLanes[j.id] == nil else { return false }
                if onlyPlaying && !playingIDs.contains(j.videoID) { return false }
                if case .transcribe = j.kind { return true }
                return false
            }) else { break }
            startWhisperJob(at: idx)
        }

        if concurrencyNote != note { concurrencyNote = note }
        updateDualLaneState()
        schedulePrefetch()
        checkBatchSleepTrigger()
    }

    private func startWhisperJob(at index: Int) {
        let job = jobs[index]
        guard case .transcribe(let translateAfter) = job.kind else { return }
        jobs[index].state = .running
        jobs[index].message = L("준비 중")
        jobs[index].startedAt = Date().timeIntervalSince1970
        let flag = SharedFlag()
        flag.value = userPaused || (isPaused && !exemptVideoIDs.contains(job.videoID))
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                guard let video = self.library.video(job.videoID) else {
                    throw ProcessError.failed(L("라이브러리에서 영상을 찾을 수 없습니다"))
                }
                if let handoff = try await self.runTranscribeStage1(job, video, translateAfter: translateAfter, flag: flag) {
                    if Task.isCancelled {
                        // 인식이 끝나는 순간 취소됨: 번역은 하지 않고 원문만 저장
                        self.keepOriginal(jobID: job.id, draftPath: handoff.sourcePath, lang: handoff.sourceLang)
                        throw CancellationError()
                    }
                    self.stage2Queue.append(handoff)
                    self.update(job.id) {
                        $0.progress = max($0.progress, 0.78)
                        $0.message = L("[2/2] 번역 대기 중…")
                        $0.eta = nil
                    }
                } else {
                    self.update(job.id) {
                        $0.state = .done
                        $0.progress = 1
                        $0.message = $0.note ?? L("완료")
                        $0.eta = nil
                        $0.finishedAt = Date().timeIntervalSince1970
                    }
                    self.handleJobCompletion(jobID: job.id)
                }
            } catch is CancellationError {
                self.finishCancelled(job.id)
            } catch {
                if Task.isCancelled {
                    self.finishCancelled(job.id)
                } else {
                    self.finishFailed(job.id, error)
                }
            }
            flag.pid = 0
            self.whisperLanes[job.id] = nil
            self.persist()   // also after a handoff: from here on only the translation has to resume
            self.pump()
        }
        whisperLanes[job.id] = WhisperLane(task: task, flag: flag)
        updateDualLaneState()
    }

    private func startStage2(_ handoff: Stage2Handoff) {
        postID = handoff.jobID
        activeStage2 = handoff
        postFlag.value = shouldPause(jobID: handoff.jobID)
        update(handoff.jobID) { $0.state = .running }
        postTask = Task { [weak self] in
            guard let self else { return }
            do {
                let langs = try await self.executeTranslationStage(
                    jobID: handoff.jobID,
                    video: handoff.video,
                    cues: handoff.cues,
                    sourcePath: handoff.sourcePath,
                    sourceLang: handoff.sourceLang,
                    progressRange: 0.78...1.0,
                    stagePrefix: "[2/2] ",
                    flag: self.postFlag
                )
                self.update(handoff.jobID) {
                    let trNote = $0.note ?? ""
                    $0.note = langs.isEmpty ? L("자막 생성 완료 (\(languageName(handoff.sourceLang)))")
                        : L("자막 생성(\(languageName(handoff.sourceLang))) + \(trNote)")
                    $0.state = .done
                    $0.progress = 1
                    $0.message = $0.note ?? L("완료")
                    $0.eta = nil
                    $0.finishedAt = Date().timeIntervalSince1970
                }
                self.handleJobCompletion(jobID: handoff.jobID)
                if self.settings.enableAdCut, self.settings.autoCutAdsAfterTranscribe {
                    self.enqueueCutAds([handoff.video.id])
                }
            } catch is CancellationError {
                self.finishCancelled(handoff.jobID)
            } catch {
                if Task.isCancelled {
                    self.finishCancelled(handoff.jobID)
                } else {
                    self.finishFailed(handoff.jobID, error)
                }
            }
            self.postFlag.pid = 0
            self.postTask = nil
            self.postID = nil
            self.activeStage2 = nil
            self.persist()
            self.pump()
        }
    }

    private func startPostJob(at index: Int) {
        let job = jobs[index]
        jobs[index].state = .running
        jobs[index].message = L("준비 중")
        jobs[index].startedAt = Date().timeIntervalSince1970
        postID = job.id
        postFlag.value = shouldPause(jobID: job.id)
        postTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let video = self.library.video(job.videoID) else {
                    throw ProcessError.failed(L("라이브러리에서 영상을 찾을 수 없습니다"))
                }
                switch job.kind {
                case .translate(let path, let src):
                    try await self.runTranslate(job, video, path: path, sourceLang: src, flag: self.postFlag)
                case .cutAds:
                    try await self.runCutAds(job, video, flag: self.postFlag)
                case .transcribe:
                    break
                }
                self.update(job.id) {
                    $0.state = .done
                    $0.progress = 1
                    $0.message = $0.note ?? L("완료")
                    $0.eta = nil
                    $0.finishedAt = Date().timeIntervalSince1970
                }
                self.handleJobCompletion(jobID: job.id)
            } catch is CancellationError {
                self.finishCancelled(job.id)
            } catch {
                if Task.isCancelled {
                    self.finishCancelled(job.id)
                } else {
                    self.finishFailed(job.id, error)
                }
            }
            self.postFlag.pid = 0
            self.postTask = nil
            self.postID = nil
            self.persist()
            self.pump()
        }
    }

    /// Prefetches 16 kHz audio + VAD plan for the next queued Whisper job while the current job runs.
    private func schedulePrefetch() {
        guard settings.hardwareProfile.enableDualLanePipeline, !whisperLanes.isEmpty else { return }
        guard let nextJob = jobs.first(where: { j in
            guard j.state == .queued, whisperLanes[j.id] == nil else { return false }
            if case .transcribe = j.kind { return true }
            return false
        }), let nextVideo = library.video(nextJob.videoID) else { return }
        guard prefetchedVideoID != nextVideo.id else { return }
        prefetchedVideoID = nextVideo.id
        prefetchTask?.cancel()
        let opts = makeTranscribeOptions(videoID: nextVideo.id)
        prefetchTask = Task.detached(priority: .utility) {
            await Transcriber.prefetchAudioAndPlan(video: nextVideo, options: opts)
        }
    }

    func update(_ id: UUID, _ f: (inout Job) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        f(&jobs[i])
    }

    func reporter(_ id: UUID, flag: SharedFlag) -> @Sendable (Double, String, Double?) -> Void {
        final class Throttle: @unchecked Sendable {
            let lock = NSLock()
            var lastTime: CFAbsoluteTime = 0
            var lastMsg = ""
        }
        let throttle = Throttle()
        return { [weak self] p, msg, eta in
            let now = CFAbsoluteTimeGetCurrent()
            throttle.lock.lock()
            let shouldEmit = (p >= 0.999) || (now - throttle.lastTime >= 0.10) || (msg != throttle.lastMsg && now - throttle.lastTime >= 0.04)
            if shouldEmit {
                throttle.lastTime = now
                throttle.lastMsg = msg
            }
            throttle.lock.unlock()
            guard shouldEmit else { return }
            Task { @MainActor in
                self?.update(id) { j in
                    guard j.state == .running || j.state == .paused else { return }
                    j.progress = p; j.message = msg; j.eta = eta
                    j.state = flag.value ? .paused : .running
                }
            }
        }
    }

    // MARK: Persistence (unfinished jobs survive restarts; transcription resumes from cached chunks)

    /// 폴더 편집으로 자막 파일의 위치가 바뀌면, 끝난 번역 작업을 다시 시도할 때 새 위치에서 읽도록 고칩니다.
    func relocateSubtitlePaths(_ moves: [PathMove]) {
        for i in jobs.indices {
            if case .translate(let path, let lang) = jobs[i].kind, let new = FolderOps.relocated(path, by: moves) {
                jobs[i].kind = .translate(subtitlePath: new, sourceLang: lang)
            }
        }
    }

    private func persist() {
        guard !isShuttingDown else { return }
        var stage2ByID: [UUID: Stage2Handoff] = [:]
        for h in stage2Queue { stage2ByID[h.jobID] = h }
        if let h = activeStage2 { stage2ByID[h.jobID] = h }
        // 끝나지 않은 작업은 모두, 실패했거나 확인을 기다리는 작업은 최근 200개까지 남김
        let settled = Set(jobs.filter { $0.survivesRestart && !$0.state.isActive }.suffix(200).map(\.id))
        let keep = jobs.filter { $0.state.isActive || settled.contains($0.id) }.map { j -> Job in
            var copy = j
            guard j.state.isActive else { return copy }
            if let h = stage2ByID[j.id] {
                copy.kind = .translate(subtitlePath: h.sourcePath, sourceLang: h.sourceLang)
            }
            copy.state = .queued
            copy.eta = nil
            return copy
        }
        if let d = try? JSONEncoder().encode(keep) { UserDefaults.standard.set(d, forKey: "pendingJobs") }
    }

    private func restore() {
        guard let d = UserDefaults.standard.data(forKey: "pendingJobs"),
              let list = try? JSONDecoder().decode([Job].self, from: d) else { return }
        // 이전 버전이 저장한 문구에는 마침표와 가운뎃점이 남아 있음
        func clean(_ text: String) -> String { PlainMarks.withoutStops(text.replacingOccurrences(of: " · ", with: ", ")) }
        jobs = list.filter { library.video($0.videoID) != nil }.map { job in
            var job = job
            job.message = clean(job.message)
            job.note = job.note.map(clean)
            job.error = job.error.map(clean)
            return job
        }
    }
}
