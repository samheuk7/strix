import SwiftUI
import AppKit

// MARK: - Transcript search: find a spoken line across the whole library and jump to it

struct TranscriptSearchView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject private var playerHost: AppModel
    @State private var query = ""
    @State private var hits: [TranscriptHit] = []
    @State private var searched = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "text.magnifyingglass")
                TextField(L("영상 속 대사를 검색 (원문·번역 모두)"), text: $query)
                    .textFieldStyle(.plain).font(.title3)
                    .onSubmit(run)
                if !query.isEmpty {
                    Button { query = ""; hits = []; searched = false } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("검색어 지우기"))
                    Button(L("검색"), action: run).keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
            .background(.bar)
            .task(id: query) {
                let q = query.trimmingCharacters(in: .whitespaces)
                if q.isEmpty {
                    hits = []
                    searched = false
                    return
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                run()
            }
            Divider()
            if hits.isEmpty {
                ContentUnavailableView(searched ? L("일치하는 대사가 없습니다") : L("대사 검색"),
                                       systemImage: "quote.bubble",
                                       description: Text(searched ? L("자막이 있는 영상만 검색됩니다. ‘자막 없음’에서 AI 자막을 만들어 보세요.")
                                                         : L("AI로 만든 자막과 기존 자막 파일의 모든 대사를 검색합니다.\n결과를 누르면 그 장면부터 재생합니다.")))
            } else {
                List {
                    ForEach(grouped, id: \.0) { vid, items in
                        if let v = library.video(vid) {
                            Section {
                                ForEach(items) { h in
                                    Button {
                                        playerHost.play(vid, start: max(0, h.start - 1.5))
                                    } label: {
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(Fmt.time(h.start)).monospacedDigit().foregroundStyle(Color.accentColor).frame(width: 64, alignment: .leading)
                                            highlighted(h.text)
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            } header: {
                                HStack {
                                    AsyncThumb(url: AppPaths.thumb(v.id), version: v.thumbVer).frame(width: 64, height: 36).clipped().cornerRadius(3)
                                        .blur(radius: settings.blurThumbnails ? 8 : 0)
                                    Text(v.title).font(.headline).lineLimit(1)
                                    Text(L("\(items.count)곳")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(L("대사 검색"))
        .navigationSubtitle(hits.isEmpty ? "" : L("\(hits.count)건"))
    }

    private var grouped: [(Int64, [TranscriptHit])] {
        var order: [Int64] = []
        var dict: [Int64: [TranscriptHit]] = [:]
        for h in hits {
            if dict[h.videoID] == nil { order.append(h.videoID) }
            dict[h.videoID, default: []].append(h)
        }
        return order.map { ($0, dict[$0]!.sorted { $0.start < $1.start }) }
    }

    private func run() {
        hits = library.searchTranscripts(query)
        searched = true
    }

    private func highlighted(_ text: String) -> Text {
        guard let r = text.range(of: query, options: .caseInsensitive) else { return Text(text) }
        return Text(text[..<r.lowerBound]) + Text(text[r]).bold().foregroundColor(.accentColor) + Text(text[r.upperBound...])
    }
}

// MARK: - Duplicates

struct DuplicatesView: View {
    @State private var mode = 0

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $mode) {
                Text(L("영상 중복")).tag(0)
                Text(L("자막 중복")).tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
            .padding(8)
            Divider()
            if mode == 0 { VideoDuplicatesView() } else { SubtitleDuplicatesView() }
        }
    }
}

struct VideoDuplicatesView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var settings: AppSettings
    @State private var confirm: [Video]?

    var body: some View {
        let groups = library.duplicateGroups()
        Group {
            if groups.isEmpty {
                ContentUnavailableView(L("중복 파일이 없습니다"), systemImage: "checkmark.seal",
                                       description: Text(L("파일 내용 지문(크기 + 3구간 해시)으로 같은 영상을 찾습니다.")))
            } else {
                List {
                    ForEach(groups, id: \.first!.id) { g in
                        Section {
                            ForEach(Array(g.enumerated()), id: \.element.id) { idx, v in
                                HStack {
                                    AsyncThumb(url: AppPaths.thumb(v.id), version: v.thumbVer).frame(width: 96, height: 54).clipped().cornerRadius(4)
                                        .blur(radius: settings.blurThumbnails ? 8 : 0)
                                    VStack(alignment: .leading) {
                                        Text(v.title).lineLimit(1)
                                        Text(v.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        Text(L("\(v.resolutionLabel) · \(Fmt.bytes(v.size)) · 태그 \(v.tagIDs.count) · 자막 \(v.subtitleCount)")).font(.caption2)
                                    }
                                    Spacer()
                                    if idx == 0 { Text(L("남길 파일")).font(.caption.bold()).foregroundStyle(.green) }
                                    Button("Finder") { library.revealInFinder([v.id]) }
                                }
                            }
                        } header: {
                            HStack {
                                Text(L("\(g.count)개 동일"))
                                Spacer()
                                Button(L("첫 번째만 남기고 휴지통으로")) { confirm = g }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(L("중복 파일"))
        .alert(L("중복 파일을 휴지통으로 옮길까요?"), isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button(L("휴지통으로 이동"), role: .destructive) {
                if let g = confirm {
                    // 지우는 영상의 태그·별점·메모·북마크는 남기는 영상으로 합쳐집니다.
                    app.trash(Set(g.dropFirst().map(\.id)), mergingInto: g[0].id)
                }
                confirm = nil
            }
            Button(L("취소"), role: .cancel) { confirm = nil }
        } message: {
            Text(L("휴지통에서 되돌릴 수 있습니다. 지우는 파일의 태그·별점·메모·북마크는 남기는 파일로 옮깁니다."))
        }
    }
}

/// Finds subtitles of the same language for the same video, keeps the best one, trashes the rest.
struct SubtitleDuplicatesView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var groups: [SubtitleDupGroup] = []
    @State private var analyzing = false
    @State private var confirmAll = false
    @State private var confirmGroup: SubtitleDupGroup?
    @State private var lastResult: String?

    private var removableCount: Int { groups.reduce(0) { $0 + $1.removable.count } }

    var body: some View {
        Group {
            if analyzing {
                ProgressView(L("자막 파일을 비교하는 중…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                ContentUnavailableView(L("중복 자막이 없습니다"), systemImage: "checkmark.seal",
                                       description: Text(lastResult ?? L("같은 영상에 같은 언어 자막이 여러 개 있으면 여기에 표시됩니다.")))
            } else {
                List {
                    Section {
                        HStack {
                            Text(L("영상 \(Set(groups.map(\.videoID)).count)개 · 정리할 자막 \(removableCount)개"))
                                .font(.callout.bold())
                            Spacer()
                            Button(L("모두 정리 (\(removableCount)개 휴지통으로)")) { confirmAll = true }
                                .buttonStyle(.borderedProminent)
                        }
                        Text(L("같은 영상·같은 언어 자막 중 표시 구간이 넓고, 빈 줄·반복 줄이 적고, 대사가 많은 파일을 남깁니다. 다른 파일을 남기려면 그 줄을 누르세요."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach($groups) { $g in
                        Section {
                            ForEach(g.items) { c in
                                row(c, keep: c.id == g.keepID)
                                    .contentShape(Rectangle())
                                    .onTapGesture { g.keepID = c.id }
                            }
                        } header: {
                            HStack {
                                Text("\(g.videoTitle), \(label(g.key))").lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button(L("이 영상만 정리")) { confirmGroup = g }
                            }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button { Task { await analyze() } } label: { Label(L("다시 검사"), systemImage: "arrow.clockwise") }
                    .disabled(analyzing)
            }
            .padding(8)
            .background(.bar)
        }
        .task { await analyze() }
        .alert(L("중복 자막 \(removableCount)개를 휴지통으로 옮길까요?"), isPresented: $confirmAll) {
            Button(L("휴지통으로 이동"), role: .destructive) { trash(groups) }
            Button(L("취소"), role: .cancel) {}
        } message: {
            Text(L("영상마다 ‘남길 자막’ 하나만 남깁니다. 영상 옆의 외부 자막 파일도 포함되며, 휴지통에서 되돌릴 수 있습니다."))
        }
        .alert(L("이 영상의 중복 자막을 휴지통으로 옮길까요?"), isPresented: Binding(get: { confirmGroup != nil }, set: { if !$0 { confirmGroup = nil } })) {
            Button(L("휴지통으로 이동"), role: .destructive) {
                if let g = confirmGroup, let cur = groups.first(where: { $0.id == g.id }) { trash([cur]) }
                confirmGroup = nil
            }
            Button(L("취소"), role: .cancel) { confirmGroup = nil }
        } message: {
            Text(L("휴지통에서 되돌릴 수 있습니다."))
        }
    }

    @ViewBuilder private func row(_ c: SubtitleCandidate, keep: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: keep ? "checkmark.circle.fill" : "trash")
                .foregroundStyle(keep ? .green : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(c.sub.fileName).lineLimit(1).truncationMode(.middle)
                    Text(c.sub.kindLabel).font(.caption2).foregroundStyle(.secondary)
                }
                Text(c.reasons.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(keep ? L("남길 자막") : L("삭제")).font(.caption.bold()).foregroundStyle(keep ? .green : .red)
            Text(L("\(Int(c.score))점")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.sub.path)]) }
                .buttonStyle(.link).font(.caption)
        }
    }

    private func label(_ key: String) -> String {
        if key.hasSuffix("+bilingual") { return L("\(languageName(String(key.dropLast("+bilingual".count)))) 이중 자막") }
        return key == "?" ? L("언어 미상") : languageName(key)
    }

    private func analyze() async {
        analyzing = true
        let snap = library.subtitleSnapshot()
        groups = await Task.detached(priority: .userInitiated) { SubtitleDedup.analyze(snap) }.value
        analyzing = false
    }

    private func trash(_ list: [SubtitleDupGroup]) {
        let subs = list.flatMap { $0.removable.map(\.sub) }
        library.trashSubtitles(subs)
        let videos = Set(subs.map(\.videoID))
        for v in videos { NotificationCenter.default.post(name: .strixSubtitleReady, object: v) }
        lastResult = L("자막 \(subs.count)개를 휴지통으로 옮겼습니다.")
        Task { await analyze() }
    }
}

// MARK: - Jobs

struct JobsView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var modelManager = WhisperModelManager.shared

    var body: some View {
        VStack(spacing: 0) {
            // 상단 컨트롤(실행 · 성능 · 자막 · 번역)은 창 맨 위 툴바 줄로 올렸습니다 → JobsToolbarTabs (JobsTopBar.swift)
            // 끝난 작업(완료·실패·취소)이 있으면 바로 지울 수 있는 줄을 보여 줍니다
            let finished = jobs.jobs.filter { !$0.state.isActive }
            if !finished.isEmpty {
                let failed = jobs.failedCount
                HStack(spacing: 10) {
                    Label(L("끝난 작업 \(finished.count)개"), systemImage: "checkmark.circle")
                        .font(.callout)
                    if failed > 0 {
                        Text(L("실패·취소 \(failed)개"))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Spacer()
                    if failed > 0 {
                        Button {
                            jobs.retryAllFailed()
                        } label: {
                            Label(L("실패 다시 시도"), systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                    }
                    Button {
                        jobs.clearFinished()
                    } label: {
                        Label(L("끝난 작업 지우기"), systemImage: "trash")
                    }
                    .controlSize(.small)
                    .help(L("완료·실패·취소된 작업을 목록에서 지웁니다 (만든 자막 파일은 그대로 남습니다)"))
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.bar)
                Divider()
            }
            if let sec = jobs.sleepCountdown {
                HStack(spacing: 10) {
                    Image(systemName: "moon.zzz.fill").foregroundStyle(.indigo)
                    Text(L("모든 작업이 완료되어 \(sec)초 후 Mac이 잠자기 모드로 전환됩니다."))
                        .font(.callout.bold())
                    Spacer()
                    Button(L("잠자기 취소")) { jobs.cancelPendingSleep() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.indigo.opacity(0.14))
                Divider()
            }
            if !modelManager.isEssentialPackInstalled(for: settings.hardwareProfile) {
                let packDownloading = modelManager.isEssentialPackDownloading(for: settings.hardwareProfile)
                let pct = modelManager.essentialPackProgress(for: settings.hardwareProfile)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        essentialPackInfo(packDownloading: packDownloading, pct: pct)
                        Spacer()
                        essentialPackAction(packDownloading: packDownloading)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        essentialPackInfo(packDownloading: packDownloading, pct: pct)
                        essentialPackAction(packDownloading: packDownloading)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                Divider()
            }
            if jobs.jobs.isEmpty {
                ContentUnavailableView(L("작업 없음"), systemImage: "waveform",
                                       description: Text(settings.enableTranslation
                                                         ? L("영상을 선택하고 ⇧⌘T 로 AI 자막을 만들거나, ⌥⌘T 로 자막+번역을 한 번에 만드세요.")
                                                         : L("영상을 선택하고 ⇧⌘T 로 AI 자막을 만드세요.")))
            } else {
                List {
                    ForEach(orderedJobs) { j in
                        JobRow(job: j)
                    }
                }
            }
        }
        .navigationTitle(L("자막 작업"))
        .navigationSubtitle(jobs.statusSummary)
        .onAppear { modelManager.refreshInstalled() }
    }

    /// Pin currently running/paused jobs at the very top, followed by queued jobs in execution order,
    /// then finished/failed/cancelled jobs (most recent first).
    private var orderedJobs: [Job] {
        JobQueue.displayOrder(jobs.jobs)
    }

    @ViewBuilder
    private func essentialPackInfo(packDownloading: Bool, pct: Double) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(L("필수 설치팩이 설치되지 않았습니다."))
                        .font(.caption.bold())
                    Text(L("권장"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.20)))
                        .foregroundStyle(.orange)
                }
                if packDownloading {
                    HStack(spacing: 8) {
                        ProgressView(value: pct).frame(maxWidth: 240)
                        Text(L("\(Int(pct * 100))% 설치 중 (완료 시 최적 설정 자동 적용)"))
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                } else {
                    Text(L("\(modelManager.essentialPackSummary(for: settings.hardwareProfile)) — 빠른 다국어 자막 생성을 위해 필수 설치팩 설치를 권장합니다. 선택 설치팩은 설정 > 음성 인식에서 별도로 고를 수 있습니다."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func essentialPackAction(packDownloading: Bool) -> some View {
        if packDownloading {
            Button(L("취소")) { modelManager.cancelEssentialPack(for: settings.hardwareProfile) }
                .controlSize(.small)
        } else {
            Button(L("필수 설치팩 설치 · 적용")) {
                modelManager.installEssentialPack(for: settings.hardwareProfile, settings: settings)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }
}

extension JobEngineCategory {
    var tintColor: Color {
        switch self {
        case .transcribe: return .blue
        case .onDeviceTranslate: return .green
        case .aiTranslate: return .purple
        case .cutAds: return .orange
        }
    }
}

struct JobRow: View {
    let job: Job
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject private var playerHost: AppModel
    @State private var reviewingCuts = false

    var body: some View {
        HStack(spacing: 10) {
            AsyncThumb(url: AppPaths.thumb(job.videoID)).frame(width: 80, height: 45).clipped().cornerRadius(4)
                .blur(radius: settings.blurThumbnails ? 8 : 0)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(job.title).lineLimit(1)
                    let cat = job.effectiveCategory
                    Label(cat.title, systemImage: cat.symbolName)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(cat.tintColor.opacity(0.16)))
                        .foregroundStyle(cat.tintColor)
                    if let badge = job.engineBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if job.state == .running || job.state == .paused {
                    ProgressView(value: job.progress)
                        .tint(job.effectiveCategory.tintColor)
                    HStack {
                        Text(job.message).font(.caption2)
                        Spacer()
                        if let e = job.eta { Text(Fmt.eta(e)).font(.caption2).foregroundStyle(.secondary) }
                        Text("\(Int(job.progress * 100))%").font(.caption2).monospacedDigit()
                    }
                } else if let e = job.error {
                    Text(e).font(.caption2).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                } else {
                    Text(job.note ?? job.state.label).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch job.state {
            case .queued:
                Button { jobs.moveToFront(job.id) } label: { Image(systemName: "arrow.up.to.line") }.help(L("먼저 처리")).buttonStyle(.borderless).accessibilityLabel(L("먼저 처리"))
                Button { jobs.cancel(job.id) } label: { Image(systemName: "xmark.circle") }.help(L("대기 목록에서 빼기")).buttonStyle(.borderless).accessibilityLabel(L("대기 목록에서 빼기"))
            case .running, .paused:
                Button { jobs.cancel(job.id) } label: { Image(systemName: "stop.circle") }.help(L("취소 (진행분은 저장되어 다음에 이어서 합니다)")).buttonStyle(.borderless).accessibilityLabel(L("작업 취소"))
            case .failed, .cancelled:
                Button { jobs.retry(job.id) } label: { Image(systemName: "arrow.clockwise") }.help(L("다시 시도 / 이어서 하기")).buttonStyle(.borderless).accessibilityLabel(L("다시 시도"))
            case .done where job.needsCutReview:
                Button(L("확인하고 자르기…")) { reviewingCuts = true }
            case .done:
                Button {
                    playerHost.play(job.videoID)
                } label: {
                    Image(systemName: "play.circle.fill")
                }
                .help(L("바로 재생"))
                .buttonStyle(.borderless)
                .accessibilityLabel(L("바로 재생"))
                if job.kind != .cutAds {
                    Menu {
                        ForEach(SubtitleFormat.allCases) { f in
                            Button(f.label) {
                                if let sub = library.finishedSubtitle(of: job, mainLanguage: settings.targetLanguage) {
                                    library.exportSubtitle(sub, format: f)
                                } else {
                                    NSSound.beep()   // the subtitle was deleted in the meantime
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L("내보내기"))
                    .accessibilityLabel(L("내보내기"))
                }
                Button {
                    library.revealInFinder([job.videoID])
                } label: {
                    Image(systemName: "folder")
                }
                .help(L("Finder에서 보기"))
                .buttonStyle(.borderless)
                .accessibilityLabel(L("Finder에서 보기"))
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .padding(.vertical, 3)
        .sheet(isPresented: $reviewingCuts) {
            CutReviewSheet(job: job).environmentObject(jobs).environmentObject(playerHost)
        }
    }
}

/// 광고로 찾은 구간을 확인하고 자를 것만 고르는 창
private struct CutReviewSheet: View {
    let job: Job
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var cuts: [CutCandidate]

    init(job: Job) {
        self.job = job
        _cuts = State(initialValue: job.cuts ?? [])
    }

    var body: some View {
        let chosen = cuts.filter(\.selected)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("광고 자르기")).font(.headline)
            Text(L("선택한 구간을 뺀 새 영상을 만듭니다. 원본 파일은 그대로 둡니다.")).font(.caption).foregroundStyle(.secondary)
            List($cuts) { $cut in
                HStack(spacing: 10) {
                    Toggle(isOn: $cut.selected) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Fmt.time(cut.start)) – \(Fmt.time(cut.end))  (\(Fmt.time(cut.duration)))").monospacedDigit()
                            if !cut.reason.isEmpty {
                                Text(cut.reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    Spacer()
                    Button {
                        close()
                        app.play(job.videoID, start: cut.start)
                    } label: { Image(systemName: "play.circle") }
                        .buttonStyle(.borderless)
                        .help(L("바로 재생"))
                        .accessibilityLabel(L("바로 재생"))
                }
            }
            .frame(minHeight: 180)
            HStack {
                Text("\(chosen.count)/\(cuts.count) · \(Fmt.time(chosen.reduce(0) { $0 + $1.duration }))").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("닫기")) { close() }.keyboardShortcut(.cancelAction)
                Button(L("광고 자르기")) {
                    jobs.approveCuts(job.id, cuts)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460, height: 400)
    }

    private func close() {
        jobs.saveCuts(job.id, cuts)
        dismiss()
    }
}

// MARK: - Dependency status

struct DependencyStatusView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var translateOK: Bool?
    @State private var models = 0
    @State private var installedLangPacks: (installed: Int, total: Int) = (0, 0)

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                status(L("ffmpeg (썸네일·분석)"), ok: Tools.ffmpeg != nil, fix: L("설정 > 부가 기능 > 범용 코덱 다운로드 (없으면 macOS 기본 기능 사용)"), optional: true)
                status(L("음성 인식 엔진 (\(WhisperBackendFactory.activeSummary(useResidentEngine: settings.useResidentEngine)))"), ok: Tools.libwhisper != nil || Tools.whisper != nil, fix: L("설정 > 도구에서 경로 확인"))
                status(L("음성 인식 데이터 \(models)개"), ok: models > 0, fix: L("설정 > 음성 인식에서 설치팩 다운로드 또는 폴더 지정"))
                status(L("신경망 VAD"), ok: WhisperCatalog.bestVADModel != nil, fix: L("선택 사항: 없으면 국소 적응형 VAD 사용"), optional: true)
                status(L("libmpv (모든 형식 바로 재생)"), ok: PlayerFactory.mpvAvailable, fix: L("설정 > 부가 기능 > 범용 코덱 다운로드 (없으면 macOS 기본 플레이어)"), optional: true)
                if settings.translationProvider == .onDevice {
                    let packLabel = installedLangPacks.total > 0
                        ? L("Mac 언어팩 \(installedLangPacks.installed)/\(installedLangPacks.total)개 설치됨")
                        : L("Apple 내장 · 오프라인")
                    status(L("번역 · 온디바이스 다국어 번역 (\(packLabel))"),
                           ok: OnDeviceTranslationHelper.isSupportedOS && (installedLangPacks.total == 0 || installedLangPacks.installed > 0),
                           fix: L("설정 > 번역에서 언어팩을 설치하세요"), optional: true)
                } else {
                    status(L("번역 · \(settings.translationProvider.label)"), ok: translateOK ?? false,
                           fix: L("설정 > 부가 기능에서 연결·API 키를 확인하세요"),
                           optional: true, pending: translateOK == nil)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text(L("구성 요소")).font(.caption.bold()) }
        .task {
            models = ModelCatalog.all().count
            if settings.translationProvider == .onDevice {
                translateOK = OnDeviceTranslationHelper.isSupportedOS
                installedLangPacks = await OnDeviceTranslationHelper.installedSummary(to: settings.targetLanguage)
            } else {
                translateOK = (try? await settings.translateOptions(source: "auto").makeClient().modelNames()) != nil
            }
        }
    }

    private func status(_ name: String, ok: Bool, fix: String, optional: Bool = false, pending: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: pending ? "circle.dotted" : ok ? "checkmark.circle.fill" : optional ? "exclamationmark.circle" : "xmark.circle.fill")
                .foregroundStyle(pending ? .secondary : ok ? Color.green : optional ? Color.orange : Color.red)
            Text(name)
            if !ok && !pending {
                Text(fix).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}
