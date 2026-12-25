import Foundation
import CryptoKit

/// The all-format codec pack: libmpv (plays MKV, AVI, WMV, FLV, HEVC…) and ffmpeg/ffprobe sharing its
/// FFmpeg libraries. It isn't inside Strix.app; the user downloads it once from the app when it's needed.
/// Without it Strix plays what macOS plays (MP4, MOV, M4V…) and reads audio with AVFoundation.
///
/// Layout: ~/Library/Application Support/Strix/Codecs/<arch>/{lib/*.dylib, bin/ffmpeg, bin/ffprobe, version}
@MainActor
final class CodecPack: ObservableObject {
    static let shared = CodecPack()

    enum State: Equatable {
        case notInstalled
        case downloading(Double)
        case installing
        case installed(version: String)
        case failed(String)
    }

    @Published private(set) var state: State = .notInstalled

    nonisolated static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    nonisolated static var directory: URL { AppPaths.sub("Codecs").appendingPathComponent(arch, isDirectory: true) }
    nonisolated static var binDirectory: String { directory.appendingPathComponent("bin").path }
    nonisolated static var libmpvPath: String { directory.appendingPathComponent("lib/libmpv.2.dylib").path }

    nonisolated static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: binDirectory + "/ffmpeg")
            && FileManager.default.fileExists(atPath: libmpvPath)
    }

    nonisolated static var installedVersion: String? {
        try? String(contentsOf: directory.appendingPathComponent("version"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where this Mac's pack is downloaded from, and the SHA-256 it must have (pinned in the app, so a
    /// changed file on the server is refused). nil = no pack published for this Mac yet.
    static var release: CodecPackRelease? {
        guard var r = CodecPackManifest.releases[arch], !r.sha256.isEmpty else { return nil }
        // For trying a pack before it is published: defaults write <bundle id> codecPackURL file:///…/strix-codecs-x86_64.zip
        // (the SHA-256 check still applies).
        if let test = UserDefaults.standard.string(forKey: "codecPackURL"), let url = URL(string: test) { r.url = url }
        return r
    }

    /// The pack the app ships with in Contents/Frameworks (developer builds) also counts as available.
    nonisolated static var bundledInApp: Bool {
        guard let fw = Bundle.main.privateFrameworksPath else { return false }
        return FileManager.default.fileExists(atPath: fw + "/libmpv.2.dylib")
    }

    var updateAvailable: Bool {
        guard let r = Self.release, let v = Self.installedVersion else { return false }
        return v != r.version
    }

    private init() { refresh() }

    func refresh() {
        if case .downloading = state { return }
        if state == .installing { return }
        state = Self.isInstalled ? .installed(version: Self.installedVersion ?? "?") : .notInstalled
    }

    private var task: Task<Void, Never>?

    func install() {
        guard let release = Self.release else {
            state = .failed(L("이 Mac(\(Self.arch))용 코덱 묶음이 아직 준비되지 않았습니다."))
            return
        }
        task?.cancel()
        state = .downloading(0)
        task = Task { [weak self] in
            do {
                let zip = try await Self.download(release.url, size: release.bytes) { p in
                    Task { @MainActor in if case .downloading = self?.state { self?.state = .downloading(p) } }
                }
                defer { try? FileManager.default.removeItem(at: zip) }
                try Task.checkCancellation()
                await MainActor.run { self?.state = .installing }
                try await Self.verifyAndUnpack(zip, sha256: release.sha256, version: release.version)
                Tools.clearCache()
                await MainActor.run {
                    self?.state = .installed(version: release.version)
                    NotificationCenter.default.post(name: .strixCodecsInstalled, object: nil)
                }
            } catch is CancellationError {
                await MainActor.run { self?.refresh() }
            } catch {
                await MainActor.run { self?.state = .failed(error.shownDescription) }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        refresh()
    }

    /// Deletes the pack. Playback that already loaded it keeps working until Strix is restarted.
    func remove() {
        try? FileManager.default.removeItem(at: Self.directory)
        Tools.clearCache()
        refresh()
    }

    // MARK: Download / unpack

    struct PackError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private nonisolated static func download(_ url: URL, size: Int64,
                                             progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("strix-codecs-\(UUID().uuidString).zip")
        let delegate = DownloadDelegate(destination: dest, expected: size, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.continuation = cont
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let expected: Int64
        let progress: @Sendable (Double) -> Void
        var continuation: CheckedContinuation<URL, Error>?
        private let lock = NSLock()

        init(destination: URL, expected: Int64, progress: @escaping @Sendable (Double) -> Void) {
            self.destination = destination
            self.expected = expected
            self.progress = progress
        }

        private func finish(_ result: Result<URL, Error>) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(with: result)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : max(expected, 1)
            progress(min(0.99, Double(totalBytesWritten) / Double(total)))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                finish(.failure(PackError(message: L("코덱 묶음을 다운로드하지 못했습니다 (서버 응답 \(http.statusCode))."))))
                return
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
                finish(.success(destination))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error))
            }
        }
    }

    private nonisolated static func verifyAndUnpack(_ zip: URL, sha256 expected: String, version: String) async throws {
        let digest = try sha256(of: zip)
        guard digest.lowercased() == expected.lowercased() else {
            throw PackError(message: L("받은 코덱 묶음이 예상한 파일과 달라서 설치하지 않았습니다."))
        }
        let staging = AppPaths.sub("Codecs").appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let res = try await runProcess("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
        guard res.status == 0 else { throw PackError(message: L("코덱 묶음 압축을 풀지 못했습니다.")) }
        // The zip holds one folder named after the arch.
        let root = staging.appendingPathComponent(arch, isDirectory: true)
        let ffmpeg = root.appendingPathComponent("bin/ffmpeg")
        guard FileManager.default.isExecutableFile(atPath: ffmpeg.path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("lib/libmpv.2.dylib").path) else {
            throw PackError(message: L("코덱 묶음 안의 파일 구성이 올바르지 않습니다."))
        }
        // Files downloaded by the app aren't quarantined, but clear it in case the zip carried the flag.
        _ = try? await runProcess("/usr/bin/xattr", ["-dr", "com.apple.quarantine", root.path])
        // Must actually run on this Mac before it replaces anything.
        let check = try await runProcess(ffmpeg.path, ["-hide_banner", "-version"])
        guard check.status == 0 else { throw PackError(message: L("코덱 묶음의 ffmpeg가 이 Mac에서 실행되지 않습니다.")) }
        try version.write(to: root.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: root, to: directory)
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct CodecPackRelease: Sendable {
    var version: String
    var url: URL
    var sha256: String
    var bytes: Int64
}
