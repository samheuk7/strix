import Foundation

/// 번역을 기다리는 음성 인식 원문. 번역이 끝날 때까지 앱 데이터 폴더에만 두고, 끝나면 영상 옆으로 내보냅니다.
/// 앱을 껐다 켜도 이어서 번역할 수 있도록 파일로 저장합니다: `<root>/<작업 ID>/<언어>.srt` (+ `<언어>.sdh.srt`).
struct SubtitleDraft {
    let url: URL
    private var sdhURL: URL { url.deletingPathExtension().appendingPathExtension("sdh.srt") }
    var hasSDH: Bool { FileManager.default.fileExists(atPath: sdhURL.path) }

    /// `path`가 `root` 안에 남아 있는 원문일 때만 만들어집니다 (이미 내보냈거나 다른 자막 파일이면 nil).
    init?(path: String, root: URL) {
        guard path.hasPrefix(root.path + "/"), FileManager.default.fileExists(atPath: path) else { return nil }
        url = URL(fileURLWithPath: path)
    }

    /// 원문을 저장하고 파일 경로를 돌려줍니다.
    static func save(root: URL, jobID: UUID, lang: String, cues: [Cue], sdhCues: [Cue]?) throws -> String {
        let dir = root.appendingPathComponent(jobID.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(lang).srt")
        try SubtitleIO.render(cues, format: .srt, content: .original).write(to: url, atomically: true, encoding: .utf8)
        if let sdhCues, !sdhCues.isEmpty {
            try SubtitleIO.render(sdhCues, format: .srt, content: .original)
                .write(to: dir.appendingPathComponent("\(lang).sdh.srt"), atomically: true, encoding: .utf8)
        }
        return url.path
    }

    /// 완성본 위치에 저장한 뒤 임시 폴더를 지웁니다. 저장에 실패하면 원문은 그대로 남습니다.
    func publish(to destination: URL, sdhTo sdhDestination: URL) throws {
        try Data(contentsOf: url).write(to: destination, options: .atomic)
        if hasSDH { try Data(contentsOf: sdhURL).write(to: sdhDestination, options: .atomic) }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
