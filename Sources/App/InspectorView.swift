import SwiftUI
import AppKit

/// Bottom Video Info pane displayed directly below the video list (responsive 3-column / 2-column / 1-column layout).
struct InspectorView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        let sel = library.selection
        Group {
            if sel.count == 1, let id = sel.first, let v = library.video(id) {
                VideoInspector(video: v).id(v.id)
            } else if sel.count > 1 {
                MultiInspector(ids: sel)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(L("영상을 선택하면 아래에 정보 · 자막 · 태그 · 북마크 · 메모가 표시됩니다."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }
}

struct VideoInspector: View {
    let video: Video
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject private var playerHost: AppModel
    @AppStorage(InspectorLayout.key) private var layout = InspectorLayout.standard
    var widths = InspectorWidths()
    @State private var problems: [Int64: String] = [:]
    @State private var note = ""
    @State private var tagInput = ""
    @State private var subs: [SubtitleFile] = []
    @State private var marks: [Bookmark] = []
    @State private var isSummarizing = false
    @State private var summaryStatus: String?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ScrollView {
                let columns = layout.columns(limit: w >= 800 ? 3 : (w >= 480 ? 2 : 1), hasBookmarks: !marks.isEmpty)
                let total = w - 24 - 21 * CGFloat(columns.count - 1)   // 바깥 여백과 경계선(1pt, 양옆 10pt)을 뺀 폭
                let panes = InspectorLayout.panes(of: columns, saved: widths.saved, in: total)
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(columns.enumerated()), id: \.element) { i, sections in
                        let width = i < panes.count ? panes[i].width : nil
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(sections, id: \.self) { sectionView($0) }
                        }
                        .frame(width: width)
                        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
                        if let width {
                            PaneDivider(pane: panes[i].size, placement: .trailingEdge, total: total, length: Binding(
                                get: { width },
                                set: { widths[InspectorLayout.kind(of: sections)] = $0 }
                            ))
                        }
                    }
                }
                .padding(12)
            }
        }
        .onAppear { note = video.note; reload() }
        .onChange(of: library.revision) { _, _ in reload() }
    }

    @ViewBuilder private func sectionView(_ section: InspectorSection) -> some View {
        switch section {
        case .overview: overviewColumn
        case .subtitles: subtitleColumn
        case .tags: tagsSection
        case .bookmarks: bookmarksSection
        case .memo: memoSection
        }
    }

    // MARK: Column 1 — Thumbnail, Play, Metadata

    private var overviewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                thumbnail
                VStack(alignment: .leading, spacing: 6) {
                    titleText
                    ViewThatFits(in: .horizontal) {
                        playButtons(mainTitle: true, otherTitles: true)
                        playButtons(mainTitle: true, otherTitles: false)
                        playButtons(mainTitle: false, otherTitles: false)
                    }
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                info(L("길이 / 크기"), "\(Fmt.time(video.duration)), \(Fmt.bytes(video.size))")
                info(L("해상도 / 코덱"), "\(video.width > 0 ? "\(video.width)×\(video.height) \(video.resolutionLabel)" : "-"), \([video.vcodec, video.acodec].filter { !$0.isEmpty }.joined(separator: "/"))")
                info(L("음성 / 재생"), L("트랙 \(video.audioTracks) · \(video.playCount > 0 ? L("\(video.playCount)회") : L("안 봄"))"))
                info(L("경로"), video.folder, lines: 2)
            }
            .font(.caption2)
        }
    }

    private var thumbnail: some View {
        AsyncThumb(url: AppPaths.thumb(video.id), version: video.thumbVer)
            .frame(width: 96, height: 54)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .blur(radius: settings.blurThumbnails ? 12 : 0)
            .onTapGesture(count: 2) { playerHost.play(video.id) }
    }

    private var titleText: some View {
        Text(video.title)
            .font(.callout.bold())
            .lineLimit(2)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 항상 썸네일 옆 한 줄에 놓는 재생 버튼. 폭이 모자라면 글자를 빼고 아이콘만 둡니다 (이름은 도움말로 표시)
    private func playButtons(mainTitle: Bool, otherTitles: Bool) -> some View {
        let playTitle = video.resumePos > 5 ? L("이어서 (\(Fmt.time(video.resumePos)))") : L("재생")
        return HStack(spacing: 6) {
            Button { playerHost.play(video.id) } label: {
                buttonLabel(playTitle, icon: "play.fill", showsTitle: mainTitle)
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .help(playTitle)
            if video.resumePos > 5 {
                Button { playerHost.play(video.id, start: 0) } label: {
                    buttonLabel(L("처음부터"), icon: "backward.end.fill", showsTitle: otherTitles)
                }
                .controlSize(.small)
                .help(L("처음부터 다시 보기"))
            }
            Button { library.revealInFinder([video.id]) } label: { Image(systemName: "folder") }
                .controlSize(.small)
                .help(L("Finder에서 보기"))
                .accessibilityLabel(L("Finder에서 보기"))
        }
        .fixedSize()
    }

    // MARK: Column 2 — Subtitles, Jobs, AI Summary, AdCut

    private var subtitleColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let job = jobs.jobs.first(where: { $0.videoID == video.id && ($0.state == .running || $0.state == .paused) })
                ?? jobs.jobs.first(where: { $0.videoID == video.id && $0.state.isActive }) {
                let cat = job.effectiveCategory
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Label(cat.title, systemImage: cat.symbolName)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(cat.tintColor.opacity(0.16)))
                            .foregroundStyle(cat.tintColor)
                        if let badge = job.engineBadge, !badge.isEmpty {
                            Text(badge).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text("\(Int(job.progress * 100))%").font(.caption2).monospacedDigit()
                    }
                    ProgressView(value: job.progress).tint(cat.tintColor)
                    if !job.message.isEmpty {
                        Text(job.message).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Divider()
            }

            HStack {
                Text(L("자막 (\(subs.count))")).font(.caption.bold()).foregroundStyle(.secondary)
                Spacer()
                Button(L("가져오기…")) { library.importSubtitle(for: video.id); reload() }
                    .buttonStyle(.link).font(.caption2)
            }

            ViewThatFits(in: .horizontal) {
                subtitleButtons(mainTitle: true, otherTitles: true)
                subtitleButtons(mainTitle: true, otherTitles: false)
                subtitleButtons(mainTitle: false, otherTitles: false)
            }

            if let summaryStatus {
                Text(summaryStatus).font(.caption2).foregroundStyle(.secondary)
            }

            if subs.isEmpty {
                Text(L("등록된 자막이 없습니다.")).font(.caption2).foregroundStyle(.tertiary)
            } else {
                HStack {
                    Text(L("자막 \(subs.count)개")).font(.caption2.bold()).foregroundStyle(.secondary)
                    Spacer()
                    if !problems.isEmpty {
                        Button {
                            playerHost.requestSubtitleDelete([video.id], scope: .problematic)
                        } label: {
                            Label(L("문제 있는 자막 \(problems.count)개 삭제"), systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.orange)
                        .help(L("거의 비어 있거나 반복 줄이 많은 자막입니다. 재생할 때는 자동으로 건너뜁니다."))
                    }
                    Menu {
                        let made = subs.filter { $0.kind != "sidecar" }.count
                        if !problems.isEmpty {
                            Button(L("문제 있는 자막만 삭제 (\(problems.count)개)…")) { playerHost.requestSubtitleDelete([video.id], scope: .problematic) }
                        }
                        Button(L("Strix가 만든 자막 삭제 (\(made)개)…")) { playerHost.requestSubtitleDelete([video.id], scope: .strixMade) }
                            .disabled(made == 0)
                        Button(L("모든 자막 삭제 (\(subs.count)개)…"), role: .destructive) { playerHost.requestSubtitleDelete([video.id], scope: .all) }
                    } label: {
                        Label(L("자막 삭제"), systemImage: "trash").font(.caption2)
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help(L("이 영상의 기존 자막을 휴지통으로 옮깁니다"))
                }
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(subs) { s in
                        let isTranslated = s.kind == "translated" || s.kind == "bilingual"
                        let isOnDeviceSub = isTranslated && s.model == "apple-ondevice"
                        let subIcon = s.kind == "generated"
                            ? "waveform"
                            : (isOnDeviceSub ? "laptopcomputer" : (isTranslated ? "sparkles" : "doc.text"))
                        let subColor: Color = s.kind == "generated"
                            ? .blue
                            : (isOnDeviceSub ? .green : (isTranslated ? .purple : .secondary))
                        let subTag: String = {
                            if s.kind == "generated" { return L("음성 인식 원문") }
                            if s.kind == "bilingual" { return isOnDeviceSub ? L("온디바이스 이중자막") : L("AI 모델 이중자막") }
                            if s.kind == "translated" { return isOnDeviceSub ? L("온디바이스 번역") : L("AI 모델 번역") }
                            return s.kindLabel
                        }()
                        HStack(spacing: 6) {
                            Image(systemName: subIcon).font(.caption2).foregroundStyle(subColor).frame(width: 16)
                            Text(languageName(s.lang.isEmpty ? "?" : s.lang)).font(.caption2.bold()).lineLimit(1)
                            Text(subTag)
                                .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(subColor.opacity(0.14)))
                                .foregroundStyle(subColor)
                            if let p = problems[s.id] {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2).foregroundStyle(.orange)
                                    .help(L("문제: \(p) — 재생 시 자동 선택에서 제외됩니다"))
                            }
                            Spacer(minLength: 0)
                            // 파일명 대신 폴더를 열어 파일을 보여 줍니다
                            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.path)]) } label: { Image(systemName: "folder") }
                                .buttonStyle(.borderless)
                                .help(L("Finder에서 보기"))
                                .accessibilityLabel(L("Finder에서 보기"))
                            Menu {
                                if settings.enableTranslation {
                                    Button("\(settings.targetLanguagesLabel), \(settings.translationProvider.shortBadge)") { jobs.enqueueTranslate(s) }
                                        .disabled(s.kind == "bilingual")
                                }
                                Menu(L("내보내기")) {
                                    ForEach(SubtitleFormat.allCases) { f in
                                        Button(f.label) { library.exportSubtitle(s, format: f) }
                                    }
                                }
                                Button(L("Finder에서 보기")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.path)]) }
                                Divider()
                                Button(L("목록에서만 빼기 (파일 유지)")) { library.removeSubtitle(s, deleteFile: false); reload() }
                                Button(L("이 자막 삭제 (휴지통으로)"), role: .destructive) {
                                    library.trashSubtitles([s])
                                    NotificationCenter.default.post(name: .strixSubtitleReady, object: s.videoID)
                                    reload()
                                }
                            } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22)
                                .accessibilityLabel(L("자막 메뉴"))
                        }
                    }
                }
            }
        }
    }

    /// 항상 한 줄로 보이는 자막 버튼. 폭이 모자라면 글자를 빼고 아이콘만 둡니다 (이름은 도움말로 표시)
    private func subtitleButtons(mainTitle: Bool, otherTitles: Bool) -> some View {
        HStack(spacing: 6) {
            Button { jobs.enqueueTranscribe([video.id], translateAfter: false) } label: {
                buttonLabel(L("자막 생성"), icon: "waveform", showsTitle: mainTitle)
            }
            .help(L("자막 생성"))
            if settings.enableTranslation {
                let trIcon = settings.translationProvider.isOnDevice ? "laptopcomputer" : "sparkles"
                let trText = settings.translationProvider.isOnDevice ? L("+ 온디바이스 번역") : L("+ AI 번역")
                Button { jobs.enqueueTranscribe([video.id], translateAfter: true) } label: {
                    buttonLabel(trText, icon: trIcon, showsTitle: otherTitles)
                }
                .help(L("자막 생성 후 \(settings.targetLanguagesLabel)로 \(settings.translationProvider.shortBadge) 자동 실행"))
            }
            if !subs.isEmpty {
                Button { runSummaryAndChapters() } label: {
                    buttonLabel(isSummarizing ? L("AI 분석 중…") : L("AI 요약·챕터"), icon: otherTitles ? "sparkles" : "list.star", showsTitle: otherTitles)
                }
                .disabled(isSummarizing)
                .help(L("자막을 AI로 분석해 3줄 요약(메모)과 타임스탬프 챕터(북마크)를 자동 생성합니다"))
            }
            if settings.enableAdCut {
                Button { jobs.enqueueCutAds([video.id]) } label: {
                    buttonLabel(L("광고 자르기"), icon: "scissors", showsTitle: otherTitles)
                }
                .help(L("광고·스폰서 구간을 자동 감지해 잘라낸 새 영상을 만듭니다 (원본 보존)"))
            }
        }
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder private func buttonLabel(_ title: String, icon: String, showsTitle: Bool) -> some View {
        if showsTitle {
            Label(title, systemImage: icon)
        } else {
            Image(systemName: icon).accessibilityLabel(title)
        }
    }

    // MARK: Column 3 — Tags, Bookmarks, Memo

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("태그")).font(.caption.bold()).foregroundStyle(.secondary)
            if !video.tagIDs.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(library.tags.filter { video.tagIDs.contains($0.id) }) { t in
                        HStack(spacing: 3) {
                            Text(t.name)
                            Button { library.removeTag(t.id, from: [video.id]) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                                .buttonStyle(.plain)
                                .help(L("태그 빼기"))
                                .accessibilityLabel(L("\(t.name) 태그 빼기"))
                        }
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(hex: t.color).opacity(0.25)))
                    }
                }
            }
            TextField(L("태그 입력 후 Enter"), text: $tagInput)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit {
                    for name in tagInput.split(separator: ",") { library.addTag(named: String(name), to: [video.id]) }
                    tagInput = ""
                }
            let suggestions = library.tags.filter { !video.tagIDs.contains($0.id) && (tagInput.isEmpty || $0.name.localizedCaseInsensitiveContains(tagInput)) }.prefix(6)
            if !suggestions.isEmpty {
                FlowLayout(spacing: 4) {
                    ForEach(Array(suggestions)) { t in
                        Button("+ \(t.name)") { library.addTag(named: t.name, to: [video.id]); tagInput = "" }
                            .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("북마크 / 챕터 (\(marks.count))")).font(.caption.bold()).foregroundStyle(.secondary)
            if marks.isEmpty {
                Text(L("북마크가 없습니다")).font(.caption2).foregroundStyle(.tertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(marks) { b in
                        VStack(spacing: 2) {
                            AsyncThumb(url: AppPaths.bookmarkThumb(b.id))
                                .frame(width: 80, height: 45)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .blur(radius: settings.blurThumbnails ? 10 : 0)
                            Text(b.title.isEmpty ? Fmt.time(b.time) : b.title)
                                .font(.caption2).lineLimit(1).frame(width: 80)
                        }
                        .onTapGesture { playerHost.play(video.id, start: b.time) }
                        .contextMenu { Button(L("삭제"), role: .destructive) { library.deleteBookmark(b.id); reload() } }
                    }
                }
            }
        }
    }

    private var memoSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("메모 / 요약")).font(.caption.bold()).foregroundStyle(.secondary)
            TextEditor(text: $note)
                .font(.caption)
                .frame(minHeight: 46, maxHeight: 84)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.22)))
                .onChange(of: note) { _, new in
                    if new != video.note { library.setNote(video.id, new) }
                }
        }
    }

    private func reload() {
        subs = library.subtitles(for: video.id)
        let list = subs, dur = video.duration
        Task {
            let p = await Task.detached(priority: .utility) { SubtitleDedup.problems(list, duration: dur) }.value
            if list == subs { problems = p }
        }
        marks = library.bookmarks(for: video.id)
        if let latest = library.video(video.id), latest.note != note {
            note = latest.note
        }
    }

    private func runSummaryAndChapters() {
        guard !isSummarizing else { return }
        let preferred = subs.first(where: { $0.kind == "translated" }) ?? subs.first(where: { $0.kind == "generated" }) ?? subs.first
        guard let preferred, let cues = try? SubtitleIO.load(URL(fileURLWithPath: preferred.path)), !cues.isEmpty else {
            summaryStatus = L("읽을 수 있는 자막이 없습니다.")
            return
        }
        isSummarizing = true
        summaryStatus = L("AI가 자막을 분석 중입니다…")
        let vid = video.id
        let dur = video.duration
        let existingNote = note
        let targetLang = settings.targetLanguage
        let useCloud = settings.enableCloudAI
        let openAIURL = settings.openAIBaseURL
        let openAIKey = settings.openAIKey
        let openAIModel = settings.openAIModel

        Task { @MainActor in
            defer { isSummarizing = false }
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
                if !res.summary.isEmpty {
                    let merged = existingNote.isEmpty ? res.summary : "\(res.summary)\n\n\(existingNote)"
                    note = merged
                    library.setNote(vid, merged)
                }
                for ch in res.chapters {
                    _ = await library.addBookmark(vid, time: ch.time, title: ch.title)
                }
                reload()
                summaryStatus = L("요약 및 챕터 \(res.chapters.count)개가 추가되었습니다.")
            } catch {
                summaryStatus = error.shownDescription
            }
        }
    }

    @ViewBuilder private func info(_ k: String, _ v: String, lines: Int = 1) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v.isEmpty ? "-" : v).lineLimit(lines).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

/// 경계선을 끌어 정한 칸 폭. 0은 아직 정하지 않은 값(기본 폭)입니다.
struct InspectorWidths: DynamicProperty {
    @AppStorage(InspectorLayout.widthKey(.overview)) private var overview = 0.0
    @AppStorage(InspectorLayout.widthKey(.subtitles)) private var subtitles = 0.0
    @AppStorage(InspectorLayout.widthKey(.tags)) private var tags = 0.0

    var saved: [InspectorSection: CGFloat] {
        [.overview: CGFloat(overview), .subtitles: CGFloat(subtitles), .tags: CGFloat(tags)].filter { $0.value.isFinite && $0.value > 0 }
    }

    subscript(kind: InspectorSection) -> CGFloat {
        get { saved[kind] ?? 0 }
        nonmutating set {
            switch kind {
            case .overview: overview = Double(newValue)
            case .subtitles: subtitles = Double(newValue)
            default: tags = Double(newValue)
            }
        }
    }

    func reset() { overview = 0; subtitles = 0; tags = 0 }
}

/// 영상 정보에 보일 항목과 순서를 고르는 창
struct InspectorLayoutEditor: View {
    @AppStorage(InspectorLayout.key) private var layout = InspectorLayout.standard
    var widths = InspectorWidths()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("표시할 항목")).font(.headline)
            ForEach(layout.order, id: \.self) { section in
                HStack(spacing: 6) {
                    Toggle(title(section), isOn: Binding(
                        get: { !layout.hidden.contains(section) },
                        set: { layout.setShown(section, $0) }
                    ))
                    .disabled(!layout.canHide(section))
                    Spacer(minLength: 16)
                    moveButton(section, by: -1, icon: "chevron.up", name: L("위로 옮기기"))
                    moveButton(section, by: 1, icon: "chevron.down", name: L("아래로 옮기기"))
                }
            }
            Divider()
            Button(L("초기화")) { layout = .standard; widths.reset() }
                .controlSize(.small)
                .disabled(layout == .standard && widths.saved.isEmpty)
        }
        .padding(14)
        .frame(minWidth: 220)
    }

    private func moveButton(_ section: InspectorSection, by step: Int, icon: String, name: String) -> some View {
        Button { layout.move(section, by: step) } label: { Image(systemName: icon) }
            .buttonStyle(.borderless)
            .disabled(!layout.canMove(section, by: step))
            .help(name)
            .accessibilityLabel("\(title(section)), \(name)")
    }

    private func title(_ section: InspectorSection) -> String {
        switch section {
        case .overview: return L("영상 정보")
        case .subtitles: return L("자막")
        case .tags: return L("태그")
        case .bookmarks: return L("북마크")
        case .memo: return L("메모 / 요약")
        }
    }
}

struct MultiInspector: View {
    @EnvironmentObject private var app: AppModel
    let ids: Set<Int64>
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var jobs: JobQueue
    @EnvironmentObject var settings: AppSettings
    @State private var tagInput = ""

    var body: some View {
        let vids = ids.compactMap { library.video($0) }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text(L("\(vids.count)개 선택됨")).font(.headline)
                    Text(L("총 \(Fmt.time(vids.reduce(0) { $0 + $1.duration }, forceHours: true)) · \(Fmt.bytes(vids.reduce(0) { $0 + $1.size }))"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("휴지통으로 이동"), role: .destructive) { app.requestTrash(ids) }
                        .controlSize(.small)
                }

                FlowLayout(spacing: 8) {
                    Button { jobs.enqueueTranscribe(Array(ids), translateAfter: false) } label: {
                        Label(L("자막 일괄 생성"), systemImage: "waveform")
                    }
                    .controlSize(.small)
                    if settings.enableTranslation {
                        Button { jobs.enqueueTranscribe(Array(ids), translateAfter: true) } label: {
                            Label(
                                L("일괄 생성 + \(settings.targetLanguagesLabel) \(settings.translationProvider.shortBadge)"),
                                systemImage: settings.translationProvider.isOnDevice ? "laptopcomputer" : "sparkles"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if settings.enableTranslation, vids.contains(where: { $0.subtitleCount > 0 }) {
                        Button { app.translateExistingSubtitles(ids) } label: {
                            Label(L("선택한 영상의 자막만 번역"), systemImage: "character.bubble")
                        }
                        .controlSize(.small)
                    }
                    let noSubs = vids.filter { !$0.hasSubtitles }.map(\.id)
                    if !noSubs.isEmpty && noSubs.count != vids.count {
                        Button { jobs.enqueueTranscribe(noSubs) } label: {
                            Label(L("자막 없는 \(noSubs.count)개만 생성"), systemImage: "captions.bubble")
                        }
                        .controlSize(.small)
                    }
                    if vids.contains(where: { $0.subtitleCount > 0 }) {
                        Menu {
                            Button(L("문제 있는 자막만 삭제…")) { app.requestSubtitleDelete(ids, scope: .problematic) }
                            Button(L("Strix가 만든 자막만 삭제…")) { app.requestSubtitleDelete(ids, scope: .strixMade) }
                            Button(L("모든 자막 삭제 (외부 자막 파일 포함)…"), role: .destructive) { app.requestSubtitleDelete(ids, scope: .all) }
                        } label: {
                            Label(L("자막 일괄 삭제"), systemImage: "trash")
                        }
                        .fixedSize()
                        .controlSize(.small)
                        Button { _ = library.exportSubtitlesBatch(ids) } label: {
                            Label(L("자막 일괄 내보내기…"), systemImage: "square.and.arrow.up.on.square")
                        }
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    TextField(L("선택한 영상에 태그 한꺼번에 추가 (쉼표로 구분)"), text: $tagInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(maxWidth: 340)
                        .onSubmit {
                            for n in tagInput.split(separator: ",") { library.addTag(named: String(n), to: ids) }
                            tagInput = ""
                        }
                    Text(L("듀얼 레인 파이프라인으로 자막 생성과 번역이 병렬 처리됩니다."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
    }
}

/// Simple wrapping layout for tag chips and action buttons.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}
