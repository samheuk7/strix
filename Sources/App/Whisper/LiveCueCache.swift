import Foundation

/// Real-time captions already made for a video, kept on disk so opening it again (or playing it right after
/// selecting it in the library) shows lines at once instead of waiting for recognition.
enum LiveCueCache {
    struct Entry: Codable {
        var path: String
        var spans: [LiveSubtitle.Span]
        var cues: [Cue]
        /// Spoken language found for this video (nil = not sure yet).
        var language: String? = nil
    }

    private static var dir: URL { AppPaths.sub("live-captions") }

    /// Cached lines depend on how they were made: translated or not, and with sound tags or not.
    @MainActor static func variant(_ settings: AppSettings) -> String {
        let lang = settings.liveTranslateToTarget ? settings.liveTarget + (settings.liveShowOriginal ? "+orig" : "") : "orig"
        return "v3-\(lang)-\(settings.soundEventTags ? "sdh" : "plain")"
    }

    private static func file(_ videoID: Int64, _ variant: String) -> URL {
        dir.appendingPathComponent("\(videoID)-\(variant).json")
    }

    static func load(_ video: Video, variant: String) -> Entry? {
        guard let data = try? Data(contentsOf: file(video.id, variant)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.path == video.path else { return nil }
        return entry
    }

    static func save(_ entry: Entry, videoID: Int64, variant: String) {
        guard !PerfTest.active else { return }   // 성능 측정 중 만든 실시간 자막은 남기지 않음
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: file(videoID, variant), options: .atomic)
    }

    /// The finished subtitle replaced these lines; they aren't needed anymore.
    static func remove(videoID: Int64) {
        let prefix = "\(videoID)-"
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix(prefix) { try? FileManager.default.removeItem(at: f) }
    }
}
