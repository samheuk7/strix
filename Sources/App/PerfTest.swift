import Foundation
import AppKit
import AVFoundation
import Darwin

/// 자동 성능 측정 모드: `Strix --perf-test` (또는 scripts/perf-test.sh)로 실행하면
/// 대기 → 재생 → 실시간 자막 → 자막 생성 → 작업 후 대기를 차례로 재현하며 자기 CPU·메모리를 재고,
/// ~/Library/Logs/Strix/perf-*.txt 보고서를 남긴 뒤 종료합니다.
///
/// 사용자의 라이브러리에서 영상을 골라 쓰지만 아무것도 바꾸지 않습니다:
/// 재생 기록·이어 보기 위치를 남기지 않고, 소리를 끄고, 자막 파일을 만들지 않으며(생성 작업은 결과를 버림),
/// 실시간 자막 캐시도 저장하지 않습니다. 측정하는 동안 대기 중인 작업은 잠시 멈춥니다.
@MainActor
enum PerfTest {
    nonisolated static let requested = CommandLine.arguments.contains("--perf-test") || speedRequested
    /// `--perf-speed`: 자막 생성 속도만 잼 (단계별 시간, 설정 조합 비교)
    nonisolated static let speedRequested = CommandLine.arguments.contains("--perf-speed")
    /// 측정 중에는 재생 기록·자동 자막 작업·실시간 자막 캐시 저장을 하지 않음 (어느 스레드에서든 읽음)
    nonisolated(unsafe) private(set) static var active = false
    /// 측정 중에 열린 재생 화면 (PlayerModel이 스스로 등록)
    static weak var player: PlayerModel?

    private static var lines: [String] = []

    static func start(app: AppModel) {
        guard requested, !active else { return }
        active = true
        Task { @MainActor in
            if speedRequested { await runSpeed(app) } else { await run(app) }
        }
    }

    // MARK: 진행

    private static func run(_ app: AppModel) async {
        let launched = Date()
        let wasPaused = app.jobs.userPaused
        app.jobs.userPaused = true
        header(app)

        if app.locked {
            lines.append("잠금 상태라 측정하지 못했습니다. 설정에서 잠금을 끄거나 잠금을 푼 뒤 다시 실행하세요.")
            return finish(app, wasPaused: wasPaused)
        }

        // 1) 실행 직후 30초: 라이브러리 읽기, 실시간 자막 모델 미리 불러오기(3초 뒤)가 들어 있음
        await phase("1. 실행 직후 (0~30초)", settle: 0, measure: max(1, 30 - Date().timeIntervalSince(launched)))
        // 2) 아무것도 안 할 때
        await phase("2. 라이브러리 대기", settle: 0, measure: 30)

        // 작업 목록에 있는 영상은 쓰지 않음 (그 작업의 이어 하기 기록을 건드리지 않게)
        let queued = Set(app.jobs.jobs.map(\.videoID))
        let usable = app.library.videos.filter {
            !$0.missing && $0.duration >= 120 && !$0.acodec.isEmpty && !queued.contains($0.id)
        }
        let withSubs = usable.first { $0.subtitleCount > 0 }
        let noSubs = usable.first { $0.subtitleCount == 0 && $0.subTracks == 0 }

        // 3) 자막이 있는 영상 재생
        if let v = withSubs {
            await play(app, v, at: v.duration * 0.3)
            await phase("3. 자막 있는 영상 재생", settle: 10, measure: 30, note: { "\(v.title) · \(player?.engineDiagnostics ?? "")" })
            await stop(app)
        } else {
            lines.append("3. 자막 있는 영상 재생 | 건너뜀 (2분 이상이고 자막이 있는 영상이 라이브러리에 없음)")
        }

        // 4) 자막 없는 영상 재생 + 실시간 자막
        // 자막 없는 영상이 없으면 자막 있는 영상에서 실시간 자막을 강제로 켬 (부담은 같음)
        if let v = noSubs ?? withSubs {
            await play(app, v, at: v.duration * 0.5)
            player?.startRealtimeCaptions()
            let forced = noSubs == nil ? " (자막 있는 영상에서 강제로 켬)" : ""
            // 실시간 자막은 재생 위치보다 40초 앞까지 미리 만들어 두므로, 처음 채우는 구간과 따라잡은 뒤를 나눠 잼
            await phase("4a. 실시간 자막 — 앞부분 채우는 중", settle: 3, measure: 30,
                        note: { "\(v.title)\(forced) · \(player?.engineDiagnostics ?? "")" })
            await phase("4b. 실시간 자막 — 따라잡은 뒤", settle: 20, measure: 40, note: { "재생 속도만 따라가는 평소 상태" })
            await stop(app)
        } else {
            lines.append("4. 실시간 자막 만들며 재생 | 건너뜀 (2분 이상인 영상이 라이브러리에 없음)")
        }

        // 5) 자막 생성 작업 (재생 안 함). 결과는 버리고 임시 파일도 지움.
        if let v = noSubs ?? withSubs {
            let transcriber = Transcriber(video: v, options: app.jobs.makeTranscribeOptions(videoID: v.id))
            // 예전에 하다 만 이어 하기 기록이 있으면 그대로 두고, 이번 측정이 새로 만든 것만 지움
            // (CheckpointStore는 만들 때 빈 폴더를 만들므로, 안에 파일이 있는지로 판단)
            let hadCheckpoint = !((try? FileManager.default.contentsOfDirectory(atPath: transcriber.checkpoint.dir.path))?.isEmpty ?? true)
            let work = Task.detached(priority: .userInitiated) { _ = try? await transcriber.run { _ in } }
            let note = v.title + (hadCheckpoint ? " (이전 진행분 있음 — 실제보다 가볍게 나올 수 있음)" : "")
            await phase("5. 자막 생성 작업 (재생 안 함)", settle: 15, measure: 40, note: { note })
            work.cancel()
            _ = await work.value
            if !hadCheckpoint { transcriber.cleanup() }
        } else {
            lines.append("5. 자막 생성 작업 | 건너뜀 (2분 이상인 영상이 라이브러리에 없음)")
        }

        // 6) 작업이 끝난 뒤 메모리가 돌아오는지
        await phase("6. 작업 후 대기", settle: 5, measure: 30)
        finish(app, wasPaused: wasPaused)
    }

    private static func play(_ app: AppModel, _ v: Video, at start: Double) async {
        app.play(v.id, start: start)
        for _ in 0..<50 where player == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        player?.muted = true
    }

    private static func stop(_ app: AppModel) async {
        app.closePlayer()
        player = nil
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }

    private static func finish(_ app: AppModel, wasPaused: Bool) {
        app.jobs.userPaused = wasPaused
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Strix", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("perf-\(f.string(from: Date())).txt")
        let text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
        print(text)
        print("보고서: \(url.path)")
        active = false
        NSApp.terminate(nil)
    }

    // MARK: 측정

    private static func header(_ app: AppModel, columns: String = "단계 | CPU 평균 (Strix + 보조) | CPU 최대(1초) | 메모리 평균 | 메모리 최대 | 깨어남/초 | 보조 프로세스 | 비고") {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let mem = ProcessInfo.processInfo.physicalMemory / 1_073_741_824
        lines.append("Strix \(v) 성능 측정 — \(Date().formatted(date: .numeric, time: .shortened))")
        lines.append("\(sysctl("hw.model")) · \(sysctl("machdep.cpu.brand_string").isEmpty ? "Apple Silicon" : sysctl("machdep.cpu.brand_string")) · 물리 \(ProcessInfo.processInfo.activeProcessorCount)스레드 · \(mem)GB · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("사양 프로필: \(app.settings.hardwareProfile.rawValue) · CPU %는 코어 한 개 기준(괄호: Strix + 보조 프로세스) · 메모리는 Strix 자신, 활성 상태 보기의 ‘메모리’와 같은 값")
        lines.append("")
        lines.append(columns)
    }

    private static func phase(_ name: String, settle: Double, measure: Double, note: () -> String = { "" }) async {
        if settle > 0 { try? await Task.sleep(nanoseconds: UInt64(settle * 1e9)) }
        var meter = Meter()
        var peakCPU = 0.0, peakMem = 0.0, memSum = 0.0, n = 0.0
        let end = Date().addingTimeInterval(measure)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let s = meter.sample()
            peakCPU = max(peakCPU, s.mainPercent + s.childPercent)
            peakMem = max(peakMem, s.footprintMB)
            memSum += s.footprintMB; n += 1
        }
        let t = meter.totals()
        let kids = t.childSeconds > 0.05
            ? t.childByName.sorted { $0.value > $1.value }.prefix(3)
                .map { String(format: "%@ %.0f%%", $0.key, $0.value / t.elapsed * 100) }.joined(separator: ", ")
            : "없음"
        let row = String(format: "%@ | %.1f%% (%.1f + %.1f) | %.1f%% | %.0f MB | %.0f MB | %.0f | %@ | %@",
                         name, (t.mainSeconds + t.childSeconds) / t.elapsed * 100,
                         t.mainSeconds / t.elapsed * 100, t.childSeconds / t.elapsed * 100,
                         peakCPU, memSum / max(1, n), peakMem, t.wakeups / t.elapsed, kids, note())
        lines.append(row)
        print(row)
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }

    /// Strix 자신과 Strix가 띄운 보조 프로세스(ffmpeg 등)의 CPU 시간을 1초마다 따로 잼.
    /// 보조 프로세스는 살아 있는 동안 매초 읽으므로, 끝날 때 한꺼번에 잡히지 않고 실제로 쓴 구간에 들어감.
    private struct Meter {
        struct Sample { var mainPercent: Double; var childPercent: Double; var footprintMB: Double }
        struct Totals { var elapsed: Double; var mainSeconds: Double; var childSeconds: Double
                        var childByName: [String: Double]; var wakeups: Double }

        private let start: Double
        private var last: Double
        private var lastMain: Double
        private let startWakeups: UInt64
        private var lastWakeups: UInt64
        private var mainTotal = 0.0
        private var childTotal = 0.0
        private var childByName: [String: Double] = [:]
        /// 보조 프로세스별로 마지막에 본 누적 CPU 시간 (처음 본 프로세스는 이번 구간에 시작한 것으로 봄)
        private var childSeen: [pid_t: Double]

        init() {
            let me = Meter.info(getpid())
            start = ProcessInfo.processInfo.systemUptime
            last = start
            lastMain = me?.cpu ?? 0
            startWakeups = me?.wakeups ?? 0
            lastWakeups = startWakeups
            var seen: [pid_t: Double] = [:]
            for pid in Meter.descendants(of: getpid()) { seen[pid] = Meter.info(pid)?.cpu ?? 0 }
            childSeen = seen
        }

        mutating func sample() -> Sample {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = max(0.001, now - last)
            let me = Meter.info(getpid())
            let main = max(0, (me?.cpu ?? lastMain) - lastMain)
            lastMain = me?.cpu ?? lastMain
            lastWakeups = me?.wakeups ?? lastWakeups
            var child = 0.0
            var seen: [pid_t: Double] = [:]
            for pid in Meter.descendants(of: getpid()) {
                guard let i = Meter.info(pid) else { continue }
                let d = max(0, i.cpu - (childSeen[pid] ?? 0))
                child += d
                childByName[Meter.name(pid), default: 0] += d
                seen[pid] = i.cpu
            }
            childSeen = seen
            mainTotal += main; childTotal += child
            last = now
            return Sample(mainPercent: main / dt * 100, childPercent: child / dt * 100,
                          footprintMB: Meter.footprintMB())
        }

        func totals() -> Totals {
            Totals(elapsed: max(0.001, last - start), mainSeconds: mainTotal, childSeconds: childTotal,
                   childByName: childByName, wakeups: Double(lastWakeups &- startWakeups))
        }

        private static let timebase: Double = {
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            return tb.denom == 0 ? 1 : Double(tb.numer) / Double(tb.denom)
        }()

        /// 누적 CPU 시간(초)과 깨어난 횟수
        private static func info(_ pid: pid_t) -> (cpu: Double, wakeups: UInt64)? {
            var ri = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0
                }
            }
            guard ok else { return nil }
            let ns = Double(ri.ri_user_time + ri.ri_system_time) * timebase
            return (ns / 1e9, ri.ri_interrupt_wkups + ri.ri_pkg_idle_wkups)
        }

        private static func descendants(of root: pid_t) -> [pid_t] {
            var out: [pid_t] = []
            var queue = [root]
            while let p = queue.popLast(), out.count < 256 {
                var buf = [pid_t](repeating: 0, count: 256)
                let n = Int(proc_listchildpids(p, &buf, Int32(buf.count * MemoryLayout<pid_t>.size)))
                for c in buf.prefix(max(0, min(n, buf.count))) where c > 0 { out.append(c); queue.append(c) }
            }
            return out
        }

        private static func name(_ pid: pid_t) -> String {
            var buf = [CChar](repeating: 0, count: 256)
            return proc_name(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : "pid \(pid)"
        }

        private static func footprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
        }
    }
}

// MARK: - 자막 생성 속도 측정 (--perf-speed)

extension PerfTest {
    /// 라이브러리 영상에서 3분을 잘라(소리만, 다시 인코딩하지 않음) 실제 자막 생성 과정을 설정별로 돌려 봄.
    /// 결과 자막은 버리고, 잘라 낸 파일과 이어 하기 기록도 끝나면 지움. 라이브러리와 작업 목록은 건드리지 않음.
    fileprivate static let clipSeconds = 180.0
    fileprivate static let runLimit = 480.0

    fileprivate struct SpeedConfig { var name: String; var options: TranscribeOptions }

    /// 진행 문구로 지금 어느 단계인지 알아내 단계별 시간을 잼 (자막 생성은 백그라운드에서 진행 상황을 알려 옴)
    fileprivate final class StageClock: @unchecked Sendable {
        static let stages: [(key: String, prefix: String)] = [
            ("추출", "오디오 추출"), ("구간", "음성 구간 분석"), ("언어", "언어 감지"),
            ("인식", "음성 인식"), ("보정", "정밀 보정"), ("정리", "자막 정리"),
        ]
        private let lock = NSLock()
        private var current: String?
        private var since = Date()
        private(set) var totals: [String: Double] = [:]

        func report(_ message: String) {
            guard let stage = Self.stages.first(where: { message.hasPrefix($0.prefix) })?.key else { return }
            lock.lock(); defer { lock.unlock() }
            guard stage != current else { return }
            let now = Date()
            if let c = current { totals[c, default: 0] += now.timeIntervalSince(since) }
            current = stage; since = now
        }

        func finish() -> [String: Double] {
            lock.lock(); defer { lock.unlock() }
            if let c = current { totals[c, default: 0] += Date().timeIntervalSince(since) }
            current = nil
            return totals
        }
    }

    fileprivate static func runSpeed(_ app: AppModel) async {
        let wasPaused = app.jobs.userPaused
        app.jobs.userPaused = true
        header(app, columns: "설정 | 모델 | 스레드 | 걸린 시간 | 배속 | 추출 | 구간 분석 | 언어 감지 | 인식 | 정밀 보정 | 정리 | CPU 평균 | 메모리 최대 | 자막 줄")

        if app.locked {
            lines.append("잠금 상태라 측정하지 못했습니다. 설정에서 잠금을 끄거나 잠금을 푼 뒤 다시 실행하세요.")
            return finish(app, wasPaused: wasPaused)
        }
        // ffmpeg가 없으면 macOS 기본 기능(AVFoundation)으로 잘라 냄 — 자막 생성도 그렇게 동작함
        let ffmpeg = Tools.ffmpeg
        // 라이브러리를 읽을 시간
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let queued = Set(app.jobs.jobs.map(\.videoID))
        // ffmpeg가 없으면 macOS가 직접 읽을 수 있는 형식(MP4·MOV 등)만 씀
        let nativeTypes: Set<String> = ["mp4", "m4v", "mov", "m4a"]
        let candidates = app.library.videos.filter {
            !$0.missing && !$0.acodec.isEmpty && !queued.contains($0.id) && $0.duration >= clipSeconds + 60
                && (Tools.ffmpeg != nil || nativeTypes.contains($0.url.pathExtension.lowercased()))
        }
        guard let v = candidates.first(where: { $0.duration >= 600 }) ?? candidates.first else {
            lines.append(Tools.ffmpeg == nil
                ? "ffmpeg가 없어 MP4·MOV 영상만 쓸 수 있는데, 4분 이상인 MP4·MOV 영상이 라이브러리에 없어 측정하지 못했습니다."
                : "4분 이상이고 소리가 있는 영상이 라이브러리에 없어 측정하지 못했습니다.")
            return finish(app, wasPaused: wasPaused)
        }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("strix-perf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // finish()가 앱을 끝내므로, 잘라 낸 파일은 그 전에 직접 지움
        func done() { try? FileManager.default.removeItem(at: work); finish(app, wasPaused: wasPaused) }
        let base = app.jobs.makeTranscribeOptions(videoID: v.id)
        let start = max(0, min(v.duration * 0.3, v.duration - clipSeconds - 5))
        guard let clip = await cut(ffmpeg: ffmpeg, video: v, track: base.audioTrack, start: start, length: clipSeconds, to: work.appendingPathComponent("clip")),
              let warm = await cut(ffmpeg: ffmpeg, video: v, track: base.audioTrack, start: start, length: 20, to: work.appendingPathComponent("warm")) else {
            lines.append("영상에서 소리를 잘라 내지 못해 측정하지 못했습니다: \(v.title)")
            return done()
        }
        lines.insert("측정 영상: \(v.title) · \(Int(start / 60))분부터 \(Int(clipSeconds))초 (소리만) · 원래 설정 프리셋 \(base.preset.rawValue)"
                     + (ffmpeg == nil ? " · ffmpeg 없음: macOS 기본 기능으로 처리" : ""), at: lines.count - 1)

        for c in configs(base) {
            // 같은 설정으로 20초를 먼저 돌려 모델을 메모리에 올림 (불러오는 시간이 결과에 섞이지 않게)
            _ = await transcribe(clipOf(v, clip: warm, seconds: 20), c.options, limit: 120)
            let r = await transcribe(clipOf(v, clip: clip, seconds: clipSeconds), c.options, limit: runLimit)
            lines.append(row(c, r))
            print(lines.last ?? "")
        }
        lines.append("")
        lines.append("배속: 1초에 영상 몇 초 분량을 처리하는지 (2.0이면 60분 영상을 약 30분에). 단계 시간은 초 단위, 정밀 보정은 확신이 낮은 줄만 다시 인식하는 단계입니다.")
        done()
    }

    /// 비교할 설정: 지금 설정, 스레드 수 바꾸기, 같은 모델의 다른 형식(설치돼 있을 때), 빠름 프리셋
    fileprivate static func configs(_ base: TranscribeOptions) -> [SpeedConfig] {
        var out = [SpeedConfig(name: "지금 설정", options: base)]
        let physical = Tools.physicalCPUCount
        for t in [physical, max(2, physical / 2)] where t != base.threads && !out.contains(where: { $0.options.threads == t }) {
            var o = base; o.threads = t
            out.append(SpeedConfig(name: "스레드 \(t)", options: o))
        }
        let lang = base.language == "auto" ? "" : base.language
        // 같은 모델의 다른 형식(q8_0, f16 등)이 설치돼 있으면 함께 비교
        if let m = WhisperCatalog.pick(preset: base.preset, language: lang, override: base.modelPath, profile: base.hardwareProfile) {
            for other in WhisperCatalog.allModels() where other.family == m.family && other.englishOnly == m.englishOnly
                && other.quant != m.quant && other.url != m.url {
                var o = base; o.modelPath = other.url.path
                out.append(SpeedConfig(name: "\(other.quant == .f16 ? "f16" : other.quant.rawValue) 형식", options: o))
            }
        }
        if base.preset != .fast {
            var o = base; o.preset = .fast; o.beam = TranscribePreset.fast.beam
            out.append(SpeedConfig(name: "빠름 프리셋", options: o))
        }
        return out
    }

    fileprivate final class DoneFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func set() { lock.lock(); done = true; lock.unlock() }
    }

    fileprivate struct SpeedResult {
        var seconds: Double; var stages: [String: Double]; var cpuPercent: Double; var peakMB: Double
        var model: String; var cues: Int; var error: String?
    }

    fileprivate static func transcribe(_ video: Video, _ options: TranscribeOptions, limit: Double) async -> SpeedResult {
        let clock = StageClock()
        let transcriber = Transcriber(video: video, options: options)
        defer { transcriber.cleanup() }
        var meter = Meter()
        var peak = 0.0
        let began = Date()
        let finished = DoneFlag()
        let task = Task.detached(priority: .userInitiated) { () -> Result<TranscribeResult, Error> in
            defer { finished.set() }
            do { return .success(try await transcriber.run { clock.report($0.message) }) } catch { return .failure(error) }
        }
        var timedOut = false
        // 1초마다 메모리를 보면서 끝날 때까지 기다림 (너무 오래 걸리면 멈춤)
        while !finished.value {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            peak = max(peak, meter.sample().footprintMB)
            if !finished.value, Date().timeIntervalSince(began) > limit { timedOut = true; task.cancel(); break }
        }
        _ = await task.value
        let elapsed = Date().timeIntervalSince(began)
        let t = meter.totals()
        let cpu = (t.mainSeconds + t.childSeconds) / t.elapsed * 100
        let stages = clock.finish()
        switch await task.value {
        case .success(let r) where !timedOut:
            return SpeedResult(seconds: elapsed, stages: stages, cpuPercent: cpu, peakMB: peak,
                               model: r.modelFamily, cues: r.cues.count, error: nil)
        case .success, .failure:
            var message = "시간 초과(\(Int(limit))초)"
            if !timedOut, case .failure(let e) = await task.value { message = e.localizedDescription }
            return SpeedResult(seconds: elapsed, stages: stages, cpuPercent: cpu, peakMB: peak, model: "?", cues: 0, error: message)
        }
    }

    fileprivate static func row(_ c: SpeedConfig, _ r: SpeedResult) -> String {
        func st(_ k: String) -> String { r.stages[k].map { String(format: "%.0f", $0) } ?? "-" }
        let model = c.options.modelPath.isEmpty ? r.model : (c.options.modelPath as NSString).lastPathComponent
        if let e = r.error {
            return "\(c.name) | \(model) | \(c.options.threads) | 실패: \(e) | - | \(st("추출")) | \(st("구간")) | \(st("언어")) | \(st("인식")) | \(st("보정")) | \(st("정리")) | - | - | -"
        }
        return String(format: "%@ | %@ | %ld | %.0f초 | %.2f배 | %@ | %@ | %@ | %@ | %@ | %@ | %.0f%% | %.0f MB | %ld",
                      c.name, model, c.options.threads, r.seconds, clipSeconds / max(0.1, r.seconds),
                      st("추출"), st("구간"), st("언어"), st("인식"), st("보정"), st("정리"),
                      r.cpuPercent, r.peakMB, r.cues)
    }

    /// 잘라 낸 소리 파일을 자막 생성에 넣을 영상처럼 꾸밈 (이어 하기 기록이 원래 영상과 섞이지 않게 고유 지문을 씀)
    fileprivate static func clipOf(_ v: Video, clip: URL, seconds: Double) -> Video {
        var c = v
        c.id = -1
        c.path = clip.path
        c.title = "perf-" + v.title
        c.duration = seconds
        c.qhash = "perf-" + UUID().uuidString
        c.size = ((try? FileManager.default.attributesOfItem(atPath: clip.path))?[.size] as? NSNumber)?.int64Value ?? 0
        c.subTracks = 0
        c.audioTracks = 1
        return c
    }

    /// 영상의 소리만 잘라 냄. ffmpeg가 있으면 다시 인코딩 없이 복사(안 되면 FLAC), 없거나 실패하면 AVFoundation으로 m4a.
    fileprivate static func cut(ffmpeg: String?, video: Video, track: Int, start: Double, length: Double, to base: URL) async -> URL? {
        if let ffmpeg, let out = await cutWithFFmpeg(ffmpeg, video: video, track: track, start: start, length: length, to: base) {
            return out
        }
        let out = base.appendingPathExtension("m4a")
        let asset = AVURLAsset(url: video.url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                        duration: CMTime(seconds: length, preferredTimescale: 600))
        do { try await session.export(to: out, as: .m4a) } catch { return nil }
        return FileManager.default.fileExists(atPath: out.path) ? out : nil
    }

    fileprivate static func cutWithFFmpeg(_ ffmpeg: String, video: Video, track: Int, start: Double, length: Double, to base: URL) async -> URL? {
        await Task.detached(priority: .userInitiated) { () -> URL? in
            for (ext, codec) in [("mka", "copy"), ("flac", "flac")] {
                let out = base.appendingPathExtension(ext)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                               "-ss", String(format: "%.2f", start), "-t", String(format: "%.2f", length), "-i", video.path,
                               "-map", "0:a:\(max(0, track))", "-vn", "-sn", "-dn", "-c:a", codec, out.path]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return nil }
                p.waitUntilExit()
                let size = ((try? FileManager.default.attributesOfItem(atPath: out.path))?[.size] as? NSNumber)?.int64Value ?? 0
                if p.terminationStatus == 0, size > 1000 { return out }
            }
            return nil
        }.value
    }
}

