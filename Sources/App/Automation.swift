import Foundation
import AppKit
import CoreServices
import UserNotifications

extension Notification.Name {
    static let strixOpenPlayer = Notification.Name("strixOpenPlayer")
}

// MARK: - 1) FSEvents Watch Folder (Zero-Polling Real-Time Video Ingestion)

final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "strix.folder.watcher", qos: .utility)
    private let lock = NSLock()
    private var pendingSizes: [String: Int64] = [:]
    private var pendingTasks: [String: Task<Void, Never>] = [:]
    private var onStableVideo: (@Sendable (URL) -> Void)?

    func watch(paths: [String], onNewVideo: @escaping @Sendable (URL) -> Void) {
        stop()
        let valid = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !valid.isEmpty else { return }
        onStableVideo = onNewVideo

        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )
        let cb: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            for i in 0..<min(numEvents, cfPaths.count) {
                let p = cfPaths[i]
                let f = eventFlags[i]
                let interesting = (f & UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified)) != 0
                let isDir = (f & UInt32(kFSEventStreamEventFlagItemIsDir)) != 0
                if interesting && !isDir {
                    watcher.handleCandidate(path: p)
                }
            }
        }
        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault,
            cb,
            &ctx,
            valid as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.2,
            flags
        ) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
        lock.withLock {
            for t in pendingTasks.values { t.cancel() }
            pendingTasks.removeAll()
            pendingSizes.removeAll()
        }
    }

    deinit { stop() }

    private func handleCandidate(path: String) {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard !name.hasPrefix("."),
              !name.contains(".part."),
              !name.hasSuffix(".tmp"),
              !name.hasSuffix(".crdownload"),
              !name.hasSuffix(".download"),
              videoExtensions.contains(url.pathExtension.lowercased()) else { return }

        // Debounce until file size stops changing (prevents indexing incomplete downloads/copies)
        lock.withLock {
            pendingTasks[path]?.cancel()
            pendingTasks[path] = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                var prevSize: Int64 = -1
                for _ in 0..<10 {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                          let sz = attrs[.size] as? Int64, sz > 0 else { return }
                    if sz == prevSize {
                        self.lock.withLock { _ = self.pendingTasks.removeValue(forKey: path) }
                        self.onStableVideo?(url)
                        return
                    }
                    prevSize = sz
                }
                self.lock.withLock { _ = self.pendingTasks.removeValue(forKey: path) }
            }
        }
    }
}

// MARK: - 2) Sleep Prevention (Idle Assertion) & Sleep-After-Batch

@MainActor
final class BatchPowerController {
    static let shared = BatchPowerController()
    private var activityToken: NSObjectProtocol?

    func setJobsActive(_ active: Bool) {
        if active {
            if activityToken == nil {
                activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .userInitiated],
                    reason: L("Strix 자막 생성 · 번역 작업 진행 중")
                )
            }
        } else {
            if let token = activityToken {
                ProcessInfo.processInfo.endActivity(token)
                activityToken = nil
            }
        }
    }

    func sleepMacNow() {
        setJobsActive(false)
        Task.detached(priority: .utility) {
            _ = try? await runProcess("/usr/bin/pmset", ["sleepnow"])
        }
    }
}

// MARK: - 3) macOS Completion Notifications (Click to Open Player)

final class CompletionNotifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = CompletionNotifier()
    private var initialized = false

    private var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    func setup() {
        guard isAvailable, !initialized else { return }
        initialized = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// - videoID: 알림을 누르면 재생할 영상 (nil이면 앱만 앞으로)
    func notifyJobCompleted(videoID: Int64?, title: String, subtitle: String) {
        guard isAvailable else { return }
        if !initialized { setup() }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = subtitle
        content.sound = .default
        if let videoID { content.userInfo = ["videoID": videoID] }
        let req = UNNotificationRequest(identifier: "strix-job-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let vid = response.notification.request.content.userInfo["videoID"] as? Int64 {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .strixOpenPlayer, object: vid)
            }
        } else {
            DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
        }
        completionHandler()
    }
}

// MARK: - 4) AI Video Summary & Auto-Chapter Generator (외부 AI API)

struct VideoSummaryResult: Sendable {
    var summary: String
    var chapters: [(time: Double, title: String)]
}

enum VideoSummarizer {
    static func generate(
        cues: [Cue],
        duration: Double,
        targetLanguage: String,
        useCloudAI: Bool,
        openAIBaseURL: String,
        openAIKey: String,
        openAIModel: String
    ) async throws -> VideoSummaryResult {
        guard !cues.isEmpty else {
            throw ProcessError.failed(L("요약할 자막이 없습니다. 먼저 자막을 생성하거나 가져오세요."))
        }

        // 외부 AI API(OpenAI 또는 호환 서버)로 요약합니다.
        guard useCloudAI && !openAIModel.isEmpty else {
            throw ProcessError.failed(L("AI 요약을 사용하려면 설정 > 부가 기능에서 외부 AI API를 켜고 모델을 설정하세요."))
        }
        let client: ChatBackend = OpenAIClient(baseURL: openAIBaseURL, apiKey: openAIKey)
        let model = openAIModel

        // Condense transcript evenly to ~10,000 chars to keep the request small
        let sorted = cues.sorted { $0.start < $1.start }
        let strideStep = max(1, sorted.count / 180)
        var lines: [String] = []
        var totalChars = 0
        for idx in stride(from: 0, to: sorted.count, by: strideStep) {
            let c = sorted[idx]
            let txt = (c.translation ?? c.text).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !txt.isEmpty else { continue }
            let entry = "[\(Int(c.start))s] \(txt)"
            if totalChars + entry.count > 10_000 { break }
            lines.append(entry)
            totalChars += entry.count + 1
        }

        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "summary": ["type": "string"],
                "chapters": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "time": ["type": "number"],
                            "title": ["type": "string"],
                        ],
                        "required": ["time", "title"],
                        "additionalProperties": false,
                    ],
                ],
            ],
            "required": ["summary", "chapters"],
            "additionalProperties": false,
        ]

        let langName = languageName(targetLanguage.isEmpty ? "ko" : targetLanguage)
        let maxChapters = duration > 1800 ? 10 : (duration > 600 ? 6 : 4)
        let system = """
        You summarize videos and create concise timestamped chapters from subtitle transcripts in \(langName).
        Rules:
        - "summary": Write a clear 3-bullet summary in \(langName) (max 3 short sentences, separated by newlines starting with "• ").
        - "chapters": Return 2 to \(maxChapters) chronological topic chapters with exact start time in seconds (matching the [Ns] timestamps in the transcript) and short titles (under 18 characters) in \(langName).
        - Answer only with JSON matching the schema.
        """
        let user = "Video duration: \(Int(duration))s\nTranscript:\n" + lines.joined(separator: "\n")
        let raw = try await client.chat(model: model, system: system, user: user, schema: schema, temperature: 0.2)

        var text = raw
        if let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}") { text = String(text[a...b]) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw ProcessError.failed(L("AI 요약 응답을 파싱할 수 없습니다."))
        }
        let summary = ((obj["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var chapters: [(Double, String)] = []
        if let list = obj["chapters"] as? [[String: Any]] {
            for item in list {
                let t = (item["time"] as? NSNumber)?.doubleValue ?? -1
                let title = ((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if t >= 0 && (duration <= 0 || t <= duration) && !title.isEmpty {
                    chapters.append((t, title))
                }
            }
        }
        chapters.sort { $0.0 < $1.0 }
        return VideoSummaryResult(summary: summary, chapters: chapters)
    }
}
