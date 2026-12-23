import Foundation
import CryptoKit

/// Content-addressed, crash-safe atomic checkpoint store for resumable transcription.
/// Keyed by `(video.qhash, audioTrack, configHash)` instead of fragile `video.id`.
final class CheckpointStore: Sendable {
    let dir: URL

    struct WindowCache: Codable, Sendable {
        var windowIndex: Int
        var segments: [RawSegment]
        var language: String
    }

    init(video: Video, audioTrack: Int, scopeKey: String) {
        let contentID: String
        if !video.qhash.isEmpty {
            contentID = video.qhash
        } else {
            contentID = SHA256.hash(data: Data("\(video.path)|\(video.size)|\(video.mtime)".utf8))
                .prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        dir = AppPaths.work.appendingPathComponent("tx-\(contentID)-a\(audioTrack)-\(scopeKey)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    var audioWavURL: URL { dir.appendingPathComponent("audio.wav") }
    private var planURL: URL { dir.appendingPathComponent("plan.json") }
    private var langURL: URL { dir.appendingPathComponent("lang.json") }

    private func windowURL(_ index: Int, configHash: String) -> URL {
        dir.appendingPathComponent("win-\(configHash)-\(index).cache.json")
    }

    func loadPlan() -> SpeechSegmenter.Plan? {
        guard let d = try? Data(contentsOf: planURL) else { return nil }
        return try? JSONDecoder().decode(SpeechSegmenter.Plan.self, from: d)
    }

    func savePlan(_ plan: SpeechSegmenter.Plan) {
        if let d = try? JSONEncoder().encode(plan) {
            try? d.write(to: planURL, options: .atomic)
        }
    }

    func loadDetectedLanguage() -> LanguageDetector.Result? {
        guard let d = try? Data(contentsOf: langURL) else { return nil }
        return try? JSONDecoder().decode(LanguageDetector.Result.self, from: d)
    }

    func saveDetectedLanguage(_ result: LanguageDetector.Result) {
        if let d = try? JSONEncoder().encode(result) {
            try? d.write(to: langURL, options: .atomic)
        }
    }

    func loadWindow(_ index: Int, configHash: String) -> WindowCache? {
        guard let d = try? Data(contentsOf: windowURL(index, configHash: configHash)) else { return nil }
        return try? JSONDecoder().decode(WindowCache.self, from: d)
    }

    func saveWindow(_ cache: WindowCache, configHash: String) throws {
        let d = try JSONEncoder().encode(cache)
        try d.write(to: windowURL(cache.windowIndex, configHash: configHash), options: .atomic)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Removes abandoned checkpoint directories older than `maxAgeDays`.
    static func purgeStale(maxAgeDays: Double = 14) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAgeDays * 86_400)
        guard let items = try? fm.contentsOfDirectory(at: AppPaths.work, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for u in items where u.lastPathComponent.hasPrefix("tx-") {
            if let mdate = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mdate < cutoff {
                try? fm.removeItem(at: u)
            }
        }
    }
}
