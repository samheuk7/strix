import Foundation
import AppKit

@MainActor
final class PlayerModel: ObservableObject {
    let token = UUID()
    @Published private(set) var video: Video
    private(set) var engine: PlayerEngine
    let library: LibraryStore
    let jobs: JobQueue
    let settings: AppSettings

    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var paused = true
    @Published var rate = 1.0 { didSet { engine.setRate(rate) } }
    @Published var volume = 100.0 { didSet { engine.setVolume(volume) } }
    @Published var muted = false { didSet { engine.setMuted(muted) } }
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published var tracks: [TrackInfo] = []
    @Published var bookmarks: [Bookmark] = []
    @Published var status: String?
    @Published var errorMessage: String?

    // Subtitles (rendered by Strix so they can be edited live and shown bilingually)
    @Published var subtitleFiles: [SubtitleFile] = []
    @Published var primary: SubtitleFile? {
        didSet {
            guard oldValue != primary else { return }
            // 고치던 자막은 다른 자막으로 바뀌기 전에 저장 (자막이 새로 만들어져 저절로 바뀔 때도)
            if cuesDirty, let oldValue { save(oldValue) }
            loadPrimary()
            // A subtitle file on screen replaces real-time captions.
            if primary != nil, liveCaptioner != nil { endLive() }
            if !autoSelecting { rememberPick(primary, key: "subPick") }
        }
    }
    @Published var secondary: SubtitleFile? {
        didSet {
            guard oldValue != secondary else { return }
            loadSecondary()
            if !autoSelecting { rememberPick(secondary, key: "subPick2") }
        }
    }
    /// True while Strix picks subtitles itself, so only the user's manual choices are remembered.
    private var autoSelecting = false
    private var didAutoPickTrack = false
    @Published var primaryCues: [Cue] = []
    @Published var secondaryCues: [Cue] = []
    /// 싱크 보정. 자막 파일마다 기억해 두었다가 다음에 볼 때 그대로 적용합니다.
    @Published var subtitleDelay = 0.0 { didSet { if oldValue != subtitleDelay { rememberDelay() } } }
    @Published var showSubtitles = true
    @Published private(set) var currentIndex: Int?
    // Provisional subtitles while this video's subtitle is being made (shown only when no file is selected).
    @Published private(set) var liveActive = false
    @Published private(set) var liveCues: [Cue] = []
    @Published private(set) var liveIndex: Int?
    @Published private(set) var liveCoveredUntil = 0.0
    @Published private(set) var currentSecondary: String = ""
    @Published var cuesDirty = false
    private var history = CueHistory()
    @Published private(set) var canUndoEdit = false
    @Published private(set) var canRestoreOriginal = false
    /// 스타일이 들어 있는 ASS/SSA 자막은 고친 줄만 바꿔 저장합니다.
    private var assDocument: ASSDocument?
    @Published private(set) var nextVideoCandidate: Video?
    @Published private(set) var autoNextCountdown: Int?
    @Published private(set) var isSummarizing = false

    private var started = false
    /// 이번에 실제로 본 시간(초). 잠깐 열어 본 것은 재생 횟수로 세지 않습니다.
    private var watched = 0.0
    private var countedPlay = false
    private var displayAwake: NSObjectProtocol?
    private var lastSave = Date.distantPast
    private var compatTask: Task<Void, Never>?
    private var autoNextTask: Task<Void, Never>?
    private var lastEOF = false
    private var triedCompat = false

    init(video: Video, start: Double?, library: LibraryStore, jobs: JobQueue, settings: AppSettings) {
        self.video = video
        self.library = library
        self.jobs = jobs
        self.settings = settings
        engine = PlayerFactory.make()
        bind()
        reloadSubtitles(selectDefault: true)
        bookmarks = library.bookmarks(for: video.id)
        let resume = start ?? Self.startPosition(for: video)
        engine.load(video.url, start: resume)
        if PerfTest.active { PerfTest.player = self }
    }

    /// Where playback of a video starts when opened without an explicit position.
    nonisolated static func startPosition(for video: Video) -> Double {
        video.resumePos > 5 && video.progress < 0.95 ? video.resumePos - 2 : 0
    }

    var engineName: String { engine.name }
    var engineDiagnostics: String { engine.diagnostics }

    private func bind() {
        engine.onUpdate = { [weak self] s in self?.apply(s) }
        engine.onFailure = { [weak self] msg in self?.handleFailure(msg) }
        engine.onTracksChanged = { [weak self] in
            guard let self else { return }
            self.tracks = self.engine.tracks()
            self.autoPickEmbeddedTrackIfNeeded()
        }
    }

    /// 재생하는 동안 화면이 꺼지거나 화면 보호기가 켜지지 않게 합니다.
    private func keepDisplayAwake(_ on: Bool) {
        if on, displayAwake == nil {
            displayAwake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Video playback")
        } else if !on, let token = displayAwake {
            ProcessInfo.processInfo.endActivity(token)
            displayAwake = nil
        }
    }

    private func countPlay(from old: Double, to new: Double) {
        guard !countedPlay, new > old, new - old < 5 else { return }
        watched += new - old
        guard watched >= (duration > 0 ? min(30, duration * 0.3) : 30) else { return }
        countedPlay = true
        library.recordPlayback(video.id, position: position, duration: duration, started: true)
    }

    private func apply(_ s: PlayerState) {
        if !s.paused, !paused { countPlay(from: position, to: s.position) }
        position = s.position
        liveCaptioner?.update(playhead: position - subtitleDelay, playing: !s.paused)
        if let screenReader {
            screenReader.spokenLanguage = screenTextHint
            screenReader.update(position: position, playing: !s.paused)
        }
        if s.duration > 0 { duration = s.duration }
        if paused != s.paused {
            paused = s.paused
            keepDisplayAwake(!s.paused)
            jobs.setPlaying(token, !s.paused, videoID: video.id)
            if !s.paused && !started {
                started = true
                LiveLog.write(String(format: "play %@ at %.1f live=%@ cachedCues=%d", video.title, position,
                                     liveCaptioner != nil ? "on" : "off", liveCues.count))
                library.recordPlayback(video.id, position: position, duration: duration, started: false)
            }
        }
        if let a = loopA, let b = loopB, b > a, position >= b { engine.seek(a, exact: true) }
        if s.eof && !lastEOF && loopA == nil && settings.autoPlayNext {
            triggerAutoNextIfAvailable()
        } else if !s.eof && lastEOF {
            cancelAutoNext()
        }
        lastEOF = s.eof
        updateCurrentCue()
        if Date().timeIntervalSince(lastSave) > 15 && started {
            lastSave = Date()
            library.recordPlayback(video.id, position: position, duration: duration, started: false)
        }
    }

    private func triggerAutoNextIfAvailable() {
        guard autoNextTask == nil, let next = library.nextVideoInFolder(after: video) else { return }
        nextVideoCandidate = next
        autoNextCountdown = 5
        autoNextTask = Task { @MainActor [weak self] in
            for sec in stride(from: 5, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                self.autoNextCountdown = sec
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            self.playNextNow()
        }
    }

    func cancelAutoNext() {
        autoNextTask?.cancel()
        autoNextTask = nil
        autoNextCountdown = nil
        nextVideoCandidate = nil
    }

    func playNextNow() {
        guard let next = nextVideoCandidate ?? library.nextVideoInFolder(after: video) else { return }
        cancelAutoNext()
        if started || position > 5 {
            library.recordPlayback(video.id, position: duration, duration: duration, started: false)
        }
        // 앞 영상의 재생 오류와 호환 모드 상태를 다음 영상으로 넘기지 않음
        compatTask?.cancel()
        compatTask = nil
        triedCompat = false
        needsCodecPack = false
        errorMessage = nil
        watched = 0
        countedPlay = false
        endLive()
        let readingScreen = screenTextOn
        stopScreenText()
        trackBeforeLive = nil
        tracks = []
        // 고치던 자막은 여기서 저장됨 (영상이 바뀌기 전이어야 함)
        autoSelecting = true
        primary = nil
        secondary = nil
        autoSelecting = false
        video = next
        position = 0
        duration = next.duration
        started = false
        lastEOF = false
        loopA = nil
        loopB = nil
        subtitleDelay = 0
        didAutoPickTrack = false
        reloadSubtitles(selectDefault: true)
        bookmarks = library.bookmarks(for: next.id)
        engine.load(next.url, start: Self.startPosition(for: next))
        if readingScreen { toggleScreenText() }
        flashStatus(L("다음 영상: \(next.title)"))
    }

    func flashStatus(_ msg: String, seconds: Double = 2.2) {
        status = msg
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if self?.status == msg { self?.status = nil }
        }
    }

    // MARK: Compatibility mode (AVFoundation only): remux/transcode unsupported containers once, cache result.

    /// The file needs the all-format codec pack (macOS can't play it and there's nothing to convert it with).
    @Published private(set) var needsCodecPack = false

    private func handleFailure(_ msg: String) {
        guard engine is AVEngine, !triedCompat, Tools.ffmpeg != nil else {
            if engine is AVEngine, !PlayerFactory.mpvAvailable {
                needsCodecPack = true
                errorMessage = L("macOS 기본 플레이어로는 재생할 수 없는 형식입니다. 범용 코덱을 다운로드하면 MKV·AVI·WMV·FLV 등 거의 모든 영상을 재생할 수 있습니다.")
            } else {
                errorMessage = msg
            }
            return
        }
        triedCompat = true
        startCompat()
    }

    private func startCompat() {
        guard let ff = Tools.ffmpeg else { return }
        let out = AppPaths.sub("compat").appendingPathComponent("\(video.id).mp4")
        if FileManager.default.fileExists(atPath: out.path) { engine.load(out, start: video.resumePos); return }
        let v = video
        let copyable = ["h264", "hevc", "h265"].contains(v.vcodec.lowercased())
        status = copyable ? L("호환 모드 준비 중 (리먹싱)…") : L("호환 모드 준비 중 (VideoToolbox 변환)…")
        let tmp = out.deletingPathExtension().appendingPathExtension("part.mp4")
        var args = ["-hide_banner", "-nostdin", "-y", "-i", v.path, "-map", "0:v:0", "-map", "0:a?", "-sn"]
        args += copyable ? ["-c:v", "copy", "-tag:v", v.vcodec.lowercased() == "h264" ? "avc1" : "hvc1"]
                         : ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", "6M"]
        args += ["-c:a", "aac_at", "-b:a", "192k", "-movflags", "+faststart", tmp.path]
        let dur = max(1, v.duration)
        compatTask = Task { [weak self] in
            let res = try? await runProcess(ff, args, onLine: { line in
                guard let done = ffmpegProgress(line, duration: dur) else { return }
                let pct = Int(done * 100)
                Task { @MainActor in self?.status = L("호환 모드 준비 중… \(pct)%") }
            })
            guard let self, !Task.isCancelled else { return }
            if res?.status == 0 {
                try? FileManager.default.moveItem(at: tmp, to: out)
                self.status = nil
                self.engine.load(out, start: self.video.resumePos)
            } else {
                self.status = nil
                self.needsCodecPack = !PlayerFactory.mpvAvailable
                self.errorMessage = self.needsCodecPack
                    ? L("macOS 기본 플레이어로는 재생할 수 없는 형식입니다. 범용 코덱을 다운로드하면 거의 모든 영상을 재생할 수 있습니다.")
                    : L("이 파일은 재생할 수 없습니다.")
            }
        }
    }

    // MARK: Transport

    func togglePause() { engine.setPaused(!paused) }
    func play() { engine.setPaused(false) }
    func pause() { engine.setPaused(true) }
    func seek(to t: Double, exact: Bool = true) {
        let target = min(max(0, t), max(0, duration - 0.5))
        position = target
        engine.seek(target, exact: exact)
        updateCurrentCue()
    }
    func seek(by d: Double) { seek(to: position + d, exact: abs(d) < 30) }

    /// Stop: pause and go back to 0:00.
    func stopPlayback() {
        loopA = nil
        loopB = nil
        pause()
        seek(to: 0)
    }

    /// To the last moment of the video (seek keeps half a second before the end).
    func jumpToEnd() {
        loopA = nil
        loopB = nil
        seek(to: duration)
    }

    // MARK: Text in the picture

    /// Text found in the picture and its translation (shown over the video while on).
    @Published private(set) var screenTexts: [ScreenTextItem] = []
    @Published private(set) var screenTextOn = false
    /// Shape of the picture the text was found in, to place the translations over it.
    private(set) var screenPicture = CGSize.zero
    private var screenReader: ScreenTextReader?

    /// Reads and translates text that appears in the picture (into the real-time caption language).
    func toggleScreenText() {
        if screenTextOn { stopScreenText(); return }
        screenTextOn = true
        let reader = ScreenTextReader(videoPath: video.path, settings: settings, onItems: { [weak self] items, picture in
            self?.screenPicture = picture
            self?.screenTexts = items
        }, onProblem: { [weak self] message in
            self?.flashStatus(message, seconds: 4)
        })
        screenReader = reader
        reader.spokenLanguage = screenTextHint
        reader.update(position: position, playing: !paused)
        if OnDeviceTranslationHelper.supportsDirectSession {
            flashStatus(L("화면 글자 번역 켬 · \(languageName(settings.liveTarget))"))
        } else {
            flashStatus(L("온디바이스 배치 번역은 macOS 26 이상이 필요합니다."), seconds: 4)
        }
    }

    /// The language spoken in the video, which tells the reader which letters to expect: from real-time
    /// captions, the user's pick, the subtitle made from the sound, or the setting ("auto" = unknown).
    private var screenTextHint: String {
        let heard = subtitleFiles.first { $0.kind == "generated" || $0.kind == "generated-sdh" }?.lang
        for code in [liveCaptioner?.spokenLanguage, LiveCaptioner.forcedLanguage(videoID: video.id), heard, settings.sourceLanguage] {
            let lang = SubtitleDedup.normLang(code ?? "")
            if !lang.isEmpty { return lang.hasPrefix("zh") ? "zh" : lang }
        }
        return "auto"
    }

    func stopScreenText() {
        screenReader?.stop()
        screenReader = nil
        screenTextOn = false
        screenTexts = []
    }

    /// Back to 0:00 and keep (or start) playing.
    func restartFromBeginning() {
        loopA = nil
        loopB = nil
        seek(to: 0)
        if paused { play() }
    }
    func stepFrame(_ forward: Bool) { engine.stepFrame(forward: forward) }
    func changeRate(by d: Double) { rate = (min(4, max(0.25, rate + d)) * 100).rounded() / 100 }

    func toggleLoopPoint() {
        if loopA == nil { loopA = position }
        else if loopB == nil, position > (loopA ?? 0) { loopB = position }
        else { loopA = nil; loopB = nil }
    }

    func selectTrack(_ t: TrackInfo?) {
        // An embedded subtitle picked while real-time captions are on replaces them.
        if let t, t.type == "sub", liveCaptioner != nil { endLive() }
        if let t { engine.selectTrack(type: t.type, id: t.id) } else { engine.selectTrack(type: "sub", id: nil) }
    }

    func close() {
        stopRealtimeCaptions()
        stopScreenText()
        cancelAutoNext()
        compatTask?.cancel()
        if started || position > 5 {
            library.recordPlayback(video.id, position: position, duration: duration, started: false)
        }
        keepDisplayAwake(false)
        jobs.setPlaying(token, false)
        if cuesDirty { saveCues() }
        engine.destroy()
    }

    // MARK: Lossless A-B Clip Export & Frame Snapshot

    func exportABClip() {
        guard let a = loopA, let b = loopB, b > a + 0.2 else {
            flashStatus(L("먼저 L 키로 A–B 구간을 지정하세요"))
            return
        }
        guard let ff = Tools.ffmpeg else {
            flashStatus(L("클립 저장에는 ffmpeg이 필요합니다"))
            return
        }
        let srcURL = URL(fileURLWithPath: video.path)
        let base = srcURL.deletingPathExtension().lastPathComponent
        let ext = srcURL.pathExtension.isEmpty ? "mp4" : srcURL.pathExtension
        let tTag = "\(Fmt.time(a).replacingOccurrences(of: ":", with: "-"))_\(Fmt.time(b).replacingOccurrences(of: ":", with: "-"))"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(base)_clip_\(tTag).\(ext)"
        panel.directoryURL = URL(fileURLWithPath: video.folder)
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let srcPath = video.path
        status = L("무손실 클립 저장 중…")
        Task { @MainActor [weak self] in
            let args = [
                "-hide_banner", "-nostdin", "-y",
                "-ss", String(format: "%.3f", a),
                "-to", String(format: "%.3f", b),
                "-i", srcPath,
                "-c", "copy",
                "-avoid_negative_ts", "make_zero",
                outURL.path,
            ]
            let res = try? await runProcess(ff, args)
            if res?.status == 0 {
                self?.flashStatus(L("클립 저장됨: \(outURL.lastPathComponent)"), seconds: 3.0)
                NSWorkspace.shared.activateFileViewerSelecting([outURL])
            } else {
                self?.flashStatus(L("클립 저장 실패 (코덱 복사 불가 형식)"))
            }
        }
    }

    func captureSnapshot() {
        guard let ff = Tools.ffmpeg else {
            flashStatus(L("스냅샷 저장에는 ffmpeg이 필요합니다"))
            return
        }
        let t = position
        let srcURL = URL(fileURLWithPath: video.path)
        let base = srcURL.deletingPathExtension().lastPathComponent
        let tTag = Fmt.time(t).replacingOccurrences(of: ":", with: "-")
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: video.folder)
        let outURL = desktop.appendingPathComponent("\(base)_\(tTag).png")
        let srcPath = video.path
        status = L("스냅샷 저장 중…")
        Task { @MainActor [weak self] in
            let args = [
                "-hide_banner", "-nostdin", "-y", "-loglevel", "error",
                "-ss", String(format: "%.3f", t),
                "-i", srcPath,
                "-frames:v", "1",
                outURL.path,
            ]
            let res = try? await runProcess(ff, args)
            if res?.status == 0 {
                self?.flashStatus(L("스냅샷 저장됨 (데스크탑): \(outURL.lastPathComponent)"), seconds: 2.8)
            } else {
                self?.flashStatus(L("스냅샷 저장 실패"))
            }
        }
    }

    // MARK: Subtitle Cue Power Edits (Merge / Split / Delete / Single-Cue Retranslate)

    func mergeWithNext(cueID: UUID) {
        guard let idx = primaryCues.firstIndex(where: { $0.id == cueID }), idx + 1 < primaryCues.count else { return }
        let next = primaryCues.remove(at: idx + 1)
        primaryCues[idx].end = max(primaryCues[idx].end, next.end)
        let sep = primaryCues[idx].text.hasSuffix("\n") ? "" : " "
        primaryCues[idx].text = (primaryCues[idx].text + sep + next.text).trimmingCharacters(in: .whitespacesAndNewlines)
        noteEdit()
    }

    func splitCue(cueID: UUID) {
        guard let idx = primaryCues.firstIndex(where: { $0.id == cueID }) else { return }
        let c = primaryCues[idx]
        guard c.end - c.start >= 0.4 else { return }
        let playT = position - subtitleDelay
        let splitTime = (playT > c.start + 0.15 && playT < c.end - 0.15) ? playT : (c.start + c.end) / 2.0
        let txt = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let midIdx = txt.index(txt.startIndex, offsetBy: txt.count / 2)
        let splitPos: String.Index
        if let spaceAfter = txt[midIdx...].firstIndex(of: " ") {
            splitPos = spaceAfter
        } else if let spaceBefore = txt[..<midIdx].lastIndex(of: " ") {
            splitPos = spaceBefore
        } else {
            splitPos = midIdx
        }
        let left = String(txt[..<splitPos]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(txt[splitPos...]).trimmingCharacters(in: .whitespacesAndNewlines)
        primaryCues[idx].end = splitTime
        primaryCues[idx].text = left.isEmpty ? txt : left
        let newCue = Cue(start: splitTime, end: c.end, text: right.isEmpty ? txt : right)
        primaryCues.insert(newCue, at: idx + 1)
        noteEdit()
    }

    func deleteCue(cueID: UUID) {
        guard let idx = primaryCues.firstIndex(where: { $0.id == cueID }) else { return }
        primaryCues.remove(at: idx)
        noteEdit()
    }

    func retranslateCue(cueID: UUID) {
        guard let idx = primaryCues.firstIndex(where: { $0.id == cueID }) else { return }
        let cue = primaryCues[idx]
        // Prefer the original source line from secondaryCues if available
        let sourceText: String
        if let secIdx = Self.cueIndex(secondaryCues, at: cue.start + 0.05) {
            sourceText = secondaryCues[secIdx].text
        } else {
            sourceText = cue.text
        }
        let srcLang = secondary?.lang ?? primary?.lang ?? "auto"
        let opts = settings.translateOptions(source: srcLang.isEmpty ? "auto" : srcLang, batchSize: 1)
        status = L("선택 줄 재번역 중…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let translator = SubtitleTranslator(options: opts, sourceKey: "single-\(cueID.uuidString)")
            do {
                let res = try await translator.translate([Cue(start: cue.start, end: cue.end, text: sourceText)]) { _, _ in }
                if let translated = res.first?.translation, !translated.isEmpty,
                   let curIdx = self.primaryCues.firstIndex(where: { $0.id == cueID }) {
                    self.primaryCues[curIdx].text = translated
                    self.noteEdit()
                    self.flashStatus(L("선택 줄 재번역 완료"))
                } else {
                    self.flashStatus(L("재번역 결과가 비어 있습니다"))
                }
            } catch {
                self.flashStatus(L("재번역 실패: \(error.shownDescription)"), seconds: 3.0)
            }
        }
    }

    // MARK: AI Summary & Auto-Chapters

    func generateSummaryAndChapters() {
        guard !isSummarizing else { return }
        let cues = primaryCues.isEmpty ? secondaryCues : primaryCues
        guard !cues.isEmpty else {
            flashStatus(L("자막이 있어야 AI 요약·챕터를 생성할 수 있습니다"))
            return
        }
        isSummarizing = true
        status = L("AI 요약 · 챕터 생성 중…")
        let vid = video.id
        let dur = duration > 0 ? duration : video.duration
        let existingNote = video.note
        let targetLang = settings.targetLanguage
        let useCloud = settings.enableCloudAI
        let openAIURL = settings.openAIBaseURL
        let openAIKey = settings.openAIKey
        let openAIModel = settings.openAIModel

        Task { @MainActor [weak self] in
            defer { self?.isSummarizing = false }
            do {
                let res = try await VideoSummarizer.generate(
                    cues: cues,
                    duration: dur,
                    targetLanguage: targetLang,
                    useCloudAI: useCloud,
                    openAIBaseURL: openAIURL,
                    openAIKey: openAIKey,
                    openAIModel: openAIModel
                )
                guard let self else { return }
                if !res.summary.isEmpty {
                    let merged = existingNote.isEmpty ? res.summary : "\(res.summary)\n\n\(existingNote)"
                    self.library.setNote(vid, merged)
                }
                for ch in res.chapters {
                    _ = await self.library.addBookmark(vid, time: ch.time, title: ch.title)
                }
                self.bookmarks = self.library.bookmarks(for: vid)
                self.flashStatus(L("AI 요약 + 챕터 \(res.chapters.count)개 생성 완료"), seconds: 3.0)
            } catch {
                self?.flashStatus(L("AI 요약 실패: \(error.shownDescription)"), seconds: 3.5)
            }
        }
    }

    // MARK: Bookmarks

    func addBookmark() {
        let t = position
        Task {
            _ = await library.addBookmark(video.id, time: t)
            bookmarks = library.bookmarks(for: video.id)
            let shown = L("북마크 추가: \(Fmt.time(t))")
            status = shown
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if status == shown { status = nil }
        }
    }

    func deleteBookmark(_ b: Bookmark) {
        library.deleteBookmark(b.id)
        bookmarks = library.bookmarks(for: video.id)
    }

    func setCoverHere() {
        let t = position
        Task { await library.setCover(video.id, at: t); status = L("썸네일을 현재 장면으로 변경했습니다") }
    }

    // MARK: Subtitles

    /// - useRemembered: false when a freshly generated subtitle arrives, so the new file is shown automatically.
    func reloadSubtitles(selectDefault: Bool = false, useRemembered: Bool = true) {
        if selectDefault { registerUnknownSidecars() }
        subtitleFiles = library.subtitles(for: video.id)
        autoSelecting = true
        defer { autoSelecting = false }
        if let p = primary, !subtitleFiles.contains(p) { primary = nil }
        if let s = secondary, !subtitleFiles.contains(s) { secondary = nil }
        // While the user watches real-time captions, no file takes their place by itself.
        guard selectDefault || (primary == nil && liveCaptioner == nil) else { return }

        // 1) The subtitle the user picked last time for this video wins.
        let remembered = UserDefaults.standard.string(forKey: Self.pickKey(video.id))
        let remembered2 = UserDefaults.standard.string(forKey: "subPick2.\(video.id)")
        if useRemembered, let r = remembered, let hit = subtitleFiles.first(where: { $0.path == r }) {
            primary = hit
            secondary = remembered2.flatMap { r2 in subtitleFiles.first { $0.path == r2 } }
            return
        }

        // 2) Auto: rank every file by measured quality (coverage, clean lines, line count). Files that cover
        //    almost nothing (failed runs) are only used when nothing else exists.
        let ranked = SubtitleDedup.ranked(subtitleFiles.filter { $0.kind != "bilingual" }, duration: video.duration)
        // Same language in both forms: SDH first when the user makes SDH subtitles, plain first otherwise.
        let preferSDH = settings.soundEventTags
        func isSDH(_ c: SubtitleCandidate) -> Bool { c.sub.kind == "generated-sdh" || SubtitleIO.isSDH(fileName: c.sub.fileName) }
        let checked = ranked.filter { SubtitleDedup.problem($0) == nil }
        let usable = checked.filter { isSDH($0) == preferSDH } + checked.filter { isSDH($0) != preferSDH }
        var pickC: SubtitleCandidate?
        for lang in settings.allTargetLanguages {
            let code = SubtitleDedup.normLang(lang)
            if let c = usable.first(where: { $0.lang == code }) { pickC = c; break }
        }
        pickC = pickC ?? usable.first(where: { $0.sub.kind == "generated" || $0.sub.kind == "generated-sdh" }) ?? usable.first ?? ranked.first
        var pick = pickC?.sub
        if pick == nil {
            pick = SubtitleDedup.ranked(subtitleFiles.filter { $0.kind == "bilingual" }, duration: video.duration).first?.sub
        }
        primary = pick

        // Show the original (speech language) underneath a translation when a usable one exists.
        let spoken = Set(ranked.filter { $0.sub.kind == "generated" }.map(\.lang))
        if let p = pickC, p.sub.kind != "bilingual",
           let o = usable.first(where: { $0.lang != p.lang && (spoken.isEmpty || spoken.contains($0.lang)) }) {
            secondary = o.sub
        } else {
            secondary = nil
        }
        if pick != nil, !showSubtitles { showSubtitles = true }
    }

    /// Subtitles in other languages were added: list them without changing what is on screen.
    func refreshSubtitleList() {
        subtitleFiles = library.subtitles(for: video.id)
        autoSelecting = true
        defer { autoSelecting = false }
        // The file on screen was written again: read its new text.
        if let p = primary, let same = subtitleFiles.first(where: { $0.path == p.path }) { primary = same }
        if let s = secondary, let same = subtitleFiles.first(where: { $0.path == s.path }) { secondary = same }
    }

    /// UserDefaults key of the subtitle the user last picked for a video (also set when a subtitle finishes).
    nonisolated static func pickKey(_ videoID: Int64) -> String { "subPick.\(videoID)" }

    /// A subtitle just finished for this video: show the finished file instead of whatever was on screen,
    /// and turn off an embedded subtitle track so two sets of subtitles don't overlap.
    func applyFinishedSubtitle(path: String) {
        defer { LiveCueCache.remove(videoID: video.id) }
        endLive()
        subtitleFiles = library.subtitles(for: video.id)
        guard let sub = subtitleFiles.first(where: { $0.path == path }) else {
            reloadSubtitles(selectDefault: true, useRemembered: false)
            return
        }
        primary = sub
        if let s = secondary, s == sub || s.lang == sub.lang { secondary = nil }
        if tracks.contains(where: { $0.type == "sub" && $0.selected }) { selectTrack(nil) }
        if !showSubtitles { showSubtitles = true }
    }

    /// Subtitle files placed next to the video after the last scan ("Movie.ko.srt") are registered on open.
    private func registerUnknownSidecars() {
        let known = Set(library.subtitles(for: video.id).map(\.path))
        for url in SubtitleIO.sidecars(for: video.path) where !known.contains(url.path) {
            library.registerSubtitle(videoID: video.id, url: url,
                                     lang: SubtitleIO.guessLanguage(fromFileName: url.lastPathComponent), kind: "sidecar")
        }
    }

    private func rememberPick(_ sub: SubtitleFile?, key: String) {
        let k = "\(key).\(video.id)"
        if let sub { UserDefaults.standard.set(sub.path, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// No subtitle files at all → turn on the video's embedded subtitle track (MKV etc.), target language first.
    private func autoPickEmbeddedTrackIfNeeded() {
        guard !didAutoPickTrack, liveCaptioner == nil, primary == nil, subtitleFiles.isEmpty else { return }
        let subs = tracks.filter { $0.type == "sub" }
        guard !subs.isEmpty else { return }
        didAutoPickTrack = true
        guard !subs.contains(where: \.selected) else { return }
        func norm(_ code: String) -> String {
            let g = SubtitleIO.guessLanguage(fromFileName: "x.\(code.lowercased()).srt")
            return (g.isEmpty ? code : g).lowercased()
        }
        let targets = settings.allTargetLanguages.map(norm)
        let pick = subs.first { targets.contains(norm($0.lang)) } ?? subs.first
        if let pick { selectTrack(pick) }
    }

    private func loadPrimary() {
        assDocument = nil
        primaryCues = []
        if let p = primary {
            let url = URL(fileURLWithPath: p.path)
            if ["ass", "ssa"].contains(url.pathExtension.lowercased()), let data = try? Data(contentsOf: url) {
                let doc = ASSDocument(SubtitleIO.decode(data))
                assDocument = doc
                primaryCues = doc.cues
            } else {
                primaryCues = (try? SubtitleIO.load(url)) ?? []
            }
            subtitleDelay = savedDelays[p.fileName] ?? 0
        }
        cuesDirty = false
        history = CueHistory(primaryCues, delay: subtitleDelay)
        canUndoEdit = false
        canRestoreOriginal = primary.map { library.hasOriginal($0) } ?? false
        updateCurrentCue()
    }

    private var savedDelays: [String: Double] {
        UserDefaults.standard.dictionary(forKey: "subDelay.\(video.id)") as? [String: Double] ?? [:]
    }

    private func rememberDelay() {
        guard let name = primary?.fileName else { return }
        var delays = savedDelays
        delays[name] = subtitleDelay == 0 ? nil : subtitleDelay
        if delays.isEmpty { UserDefaults.standard.removeObject(forKey: "subDelay.\(video.id)") }
        else { UserDefaults.standard.set(delays, forKey: "subDelay.\(video.id)") }
    }

    // MARK: 자막 고치기

    /// 자막을 고친 뒤에 부릅니다. 원본을 보관하고 실행 취소할 수 있게 기록합니다.
    /// - key: 같은 값이 이어지면 한 번에 되돌립니다 (한 줄을 입력하는 동안).
    func noteEdit(_ key: String = "") {
        guard history.record(primaryCues, delay: subtitleDelay, key: key) else { return }
        if !cuesDirty, let primary { library.beginEditing(primary) }
        cuesDirty = true
        canUndoEdit = history.canUndo
        canRestoreOriginal = primary.map { library.hasOriginal($0) } ?? false
        updateCurrentCue()
    }

    func undoEdit() {
        guard let step = history.undo() else { return }
        primaryCues = step.cues
        if subtitleDelay != step.delay { subtitleDelay = step.delay }
        cuesDirty = true
        canUndoEdit = history.canUndo
        updateCurrentCue()
    }

    /// 직접 고친 내용을 버리고 처음 자막으로 되돌립니다.
    func restoreOriginal() {
        guard let p = primary, library.hasOriginal(p) else { return }
        let alert = NSAlert()
        alert.messageText = L("원본으로 되돌리기")
        alert.informativeText = L("직접 고친 내용이 모두 사라집니다.")
        alert.addButton(withTitle: L("원본으로 되돌리기"))
        alert.addButton(withTitle: L("취소"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try library.restoreOriginal(p)
            loadPrimary()
        } catch {
            errorMessage = L("자막 저장 실패: \(error.shownDescription)")
        }
    }

    private func loadSecondary() {
        secondaryCues = secondary.flatMap { try? SubtitleIO.load(URL(fileURLWithPath: $0.path)) } ?? []
        updateCurrentCue()
    }

    var currentText: String {
        guard showSubtitles else { return "" }
        if isShowingLive {
            guard let i = liveIndex, i < liveCues.count else { return "" }
            return liveCues[i].text
        }
        guard let i = currentIndex, i < primaryCues.count else { return "" }
        return primaryCues[i].text
    }

    /// Provisional subtitles are on screen (no subtitle file selected yet).
    var isShowingLive: Bool { liveActive && primary == nil }

    /// Playback is past the part recognized so far.
    var liveIsBehind: Bool {
        guard isShowingLive else { return false }
        if let liveCaptioner { return !liveCaptioner.covers(position - subtitleDelay) }
        return position - subtitleDelay > liveCoveredUntil + 3
    }

    /// Real-time captions that follow the playhead. They only run while the user has them turned on.
    private var liveCaptioner: LiveCaptioner?
    /// The embedded subtitle track that was on before real-time captions took over.
    private var trackBeforeLive: TrackInfo?

    /// Language picked for this video's real-time captions ("auto" = detected).
    var liveLanguageChoice: String {
        UserDefaults.standard.string(forKey: "strix.liveLanguage.\(video.id)") ?? "auto"
    }
    /// The language real-time captions are using now (for the menu).
    var liveSpokenLanguage: String { liveCaptioner?.spokenLanguage ?? "auto" }

    /// How real-time captions are shown: original, translated into `target`, and/or with the original under it.
    /// Lines already made that way come back from the cache; otherwise they're made again from here.
    func setLiveDisplay(translate: Bool, target: String? = nil, showOriginal: Bool? = nil) {
        settings.liveTranslateToTarget = translate
        if let target { settings.liveTargetLanguage = target }
        if let showOriginal { settings.liveShowOriginal = showOriginal }
        guard liveCaptioner != nil else { return }
        endLive()
        startRealtimeCaptions()
        let targetName = languageName(settings.liveTarget)
        let shown = translate
            ? (settings.liveShowOriginal ? L("실시간 자막: \(targetName) 번역 + 원어") : L("실시간 자막: \(targetName) 번역"))
            : L("실시간 자막: 원어")
        status = shown
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self?.status == shown { self?.status = nil }
        }
    }

    /// The user corrects the spoken language: throw away lines made with the wrong one and start again here.
    func setLiveLanguage(_ code: String) {
        LiveCaptioner.setForcedLanguage(code, videoID: video.id)
        LiveCueCache.remove(videoID: video.id)
        let wasRunning = liveCaptioner != nil
        endLive()
        objectWillChange.send()
        guard wasRunning else { return }
        startRealtimeCaptions()
        let shown = code == "auto" ? L("실시간 자막 언어를 다시 자동으로 찾습니다") : L("실시간 자막을 \(languageName(code))로 다시 만듭니다")
        status = shown
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self?.status == shown { self?.status = nil }
        }
    }
    var isRealtimeCaptioning: Bool { liveCaptioner != nil }

    /// The user turns real-time captions on or off. They are only shown while watching: no subtitle file
    /// is made, and turning them off brings back the subtitle that would be shown otherwise.
    func setRealtimeCaptions(_ on: Bool) {
        guard on != isRealtimeCaptioning else { return }
        if on {
            if cuesDirty { saveCues() }
            autoSelecting = true
            primary = nil
            secondary = nil
            autoSelecting = false
            trackBeforeLive = tracks.first { $0.type == "sub" && $0.selected }
            if trackBeforeLive != nil { selectTrack(nil) }
            showSubtitles = true
            startRealtimeCaptions()
        } else {
            endLive()
            reloadSubtitles(selectDefault: true)
            if primary == nil {
                if let track = trackBeforeLive { selectTrack(track) } else { autoPickEmbeddedTrackIfNeeded() }
            }
            trackBeforeLive = nil
        }
    }

    func startRealtimeCaptions() {
        guard liveCaptioner == nil else { return }
        // Continue from the lines saved the last time this video was watched with them.
        let cached = LiveCueCache.load(video, variant: LiveCueCache.variant(settings))
        for cue in cached?.cues ?? [] { addLiveCue(cue) }
        let captioner = LiveCaptioner(video: video, settings: settings, cached: cached, onCue: { [weak self] cue in
            self?.addLiveCue(cue)
        }, onProblem: { [weak self] message in
            self?.status = message
        })
        liveCaptioner = captioner
        liveActive = true
        jobs.setRealtimeCaptioning(video.id, true)
        captioner.update(playhead: position - subtitleDelay, playing: !paused)
    }

    private func stopRealtimeCaptions() {
        guard let captioner = liveCaptioner else { return }
        captioner.stop()
        liveCaptioner = nil
        jobs.setRealtimeCaptioning(video.id, false)
    }

    /// Lines from the background subtitle job; ignored while real-time captions follow the playhead.
    func addJobLiveCue(_ cue: Cue) {
        guard liveCaptioner == nil else { return }
        addLiveCue(cue)
    }

    func addLiveCue(_ cue: Cue) {
        if !liveActive {
            liveActive = true
            // An embedded subtitle track picked while no file existed would overlap the provisional ones.
            if primary == nil, tracks.contains(where: { $0.type == "sub" && $0.selected }) { selectTrack(nil) }
        }
        LiveSubtitle.insert(cue, into: &liveCues)
        liveCoveredUntil = max(liveCoveredUntil, cue.end)
        updateCurrentCue()
    }

    /// The background subtitle job stopped. Real-time captions keep going (they end when the file arrives).
    func jobLiveEnded() {
        guard liveCaptioner == nil else { return }
        endLive()
    }

    func endLive() {
        stopRealtimeCaptions()
        guard liveActive || !liveCues.isEmpty else { return }
        liveActive = false
        liveCues = []
        liveIndex = nil
        liveCoveredUntil = 0
    }

    private func updateCurrentCue() {
        let t = position - subtitleDelay
        let idx = Self.cueIndex(primaryCues, at: t)
        if idx != currentIndex { currentIndex = idx }
        if liveActive {
            let li = Self.cueIndex(liveCues, at: t)
            if li != liveIndex { liveIndex = li }
        }
        let s = showSubtitles ? (Self.cueIndex(secondaryCues, at: t).map { secondaryCues[$0].text } ?? "") : ""
        if s != currentSecondary { currentSecondary = s }
    }

    /// Binary search for the cue active at time t.
    static func cueIndex(_ cues: [Cue], at t: Double) -> Int? {
        var lo = 0, hi = cues.count - 1, found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard let f = found else { return nil }
        // Overlapping cues: walk back a little to find one that still covers t.
        var k = f
        while k >= 0 && k >= f - 3 {
            if cues[k].end > t { return k }
            k -= 1
        }
        return nil
    }

    func jump(to cue: Cue) { seek(to: cue.start + subtitleDelay + 0.01) }

    /// Makes the current delay permanent (rewrites cue times).
    func applyDelay() {
        guard subtitleDelay != 0 else { return }
        for i in primaryCues.indices { primaryCues[i].start += subtitleDelay; primaryCues[i].end += subtitleDelay }
        subtitleDelay = 0
        noteEdit()
    }

    /// Sets the delay so the selected cue starts right now (quick manual sync).
    func syncSelectedCue(_ cue: Cue) {
        subtitleDelay = position - cue.start
        updateCurrentCue()
    }

    func saveCues() {
        if let primary { save(primary) }
    }

    /// `primaryCues`를 이 자막 파일에 저장합니다.
    private func save(_ p: SubtitleFile) {
        let url = URL(fileURLWithPath: p.path)
        // 그사이 지운 자막을 되살리지 않음
        guard FileManager.default.fileExists(atPath: p.path) else { cuesDirty = false; return }
        let text: String
        if let assDocument {
            text = assDocument.updated(with: primaryCues)
        } else {
            text = SubtitleIO.render(primaryCues.sorted { $0.start < $1.start }, format: SubtitleFormat(fileExtension: url.pathExtension) ?? .srt,
                                     content: .original, title: video.title)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            library.reindex(p, cues: primaryCues)
            cuesDirty = false
            flashStatus(L("자막 저장됨"))
        } catch {
            errorMessage = L("자막 저장 실패: \(error.shownDescription)")
        }
    }

    func export(format: SubtitleFormat, bilingual: Bool) {
        let panel = NSSavePanel()
        let base = URL(fileURLWithPath: video.path).deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(base).\(primary?.lang ?? "sub").\(format.rawValue)"
        panel.directoryURL = URL(fileURLWithPath: video.folder)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var cues = primaryCues
        if bilingual {
            for i in cues.indices {
                if let j = Self.cueIndex(secondaryCues, at: cues[i].start + 0.05) { cues[i].translation = cues[i].text; cues[i].text = secondaryCues[j].text }
            }
        }
        let text: String
        if format == .ass, !bilingual, let assDocument {
            text = assDocument.updated(with: cues)
        } else {
            text = SubtitleIO.render(cues, format: format, content: bilingual ? .bilingual : .original, title: video.title)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = L("자막 저장 실패: \(error.shownDescription)")
        }
    }
}
