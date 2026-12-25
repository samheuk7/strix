import Foundation
import CryptoKit
import AppKit
import AVFoundation

// MARK: - Paths

enum AppPaths {
    static let support: URL = {
        // STRIX_SUPPORT_DIR lets tests (or a portable install on an external drive) keep data elsewhere.
        let env = ProcessInfo.processInfo.environment["STRIX_SUPPORT_DIR"] ?? ""
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = env.isEmpty ? base.appendingPathComponent("Strix", isDirectory: true) : URL(fileURLWithPath: env, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static func sub(_ name: String) -> URL {
        let u = support.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var thumbs: URL { sub("thumbs") }
    static var previews: URL { sub("previews") }
    static var bookmarks: URL { sub("bookmarks") }
    static var subtitles: URL { sub("subtitles") }
    /// 번역을 기다리는 음성 인식 원문 (`SubtitleDraft`)
    static var pendingSubtitles: URL { sub("pending-subtitles") }
    static var work: URL { sub("work") }
    static var backups: URL { sub("backups") }
    static var models: URL { sub("models") }
    static var database: URL { support.appendingPathComponent("library.sqlite") }

    static func thumb(_ id: Int64) -> URL { thumbs.appendingPathComponent("\(id).jpg") }
    static func preview(_ id: Int64) -> URL { previews.appendingPathComponent("\(id).jpg") }
    static func bookmarkThumb(_ id: Int64) -> URL { bookmarks.appendingPathComponent("\(id).jpg") }
}

// MARK: - External tools

enum Tools {
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var pathCache: [String: String?] = [:]

    nonisolated(unsafe) static var ffmpegOverride = "" { didSet { clearCache() } }
    nonisolated(unsafe) static var whisperOverride = "" { didSet { clearCache() } }
    nonisolated(unsafe) static var libwhisperOverride = "" { didSet { clearCache() } }

    static func clearCache() {
        cacheLock.lock()
        pathCache.removeAll()
        cacheLock.unlock()
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static let binDirs = [
        Bundle.main.resourcePath.map { $0 + "/bin" } ?? "",
        CodecPack.binDirectory,
        "/opt/homebrew/bin", "/usr/local/bin", home + "/bin", home + "/.local/bin",
        "/opt/local/bin", "/Applications/Strix.app/Contents/Resources/bin",
    ]

    static func find(_ names: [String], override: String) -> String? {
        let key = "\(override)|\(names.joined(separator: ","))"
        cacheLock.lock()
        if let hit = pathCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let fm = FileManager.default
        var resolved: String?
        if !override.isEmpty, fm.isExecutableFile(atPath: override) {
            resolved = override
        } else {
            outer: for dir in binDirs where !dir.isEmpty {
                for n in names {
                    let p = dir + "/" + n
                    if fm.isExecutableFile(atPath: p) { resolved = p; break outer }
                }
            }
        }
        cacheLock.lock()
        pathCache[key] = resolved
        cacheLock.unlock()
        return resolved
    }

    static var ffmpeg: String? { find(["ffmpeg"], override: ffmpegOverride) }
    static var whisper: String? { find(["whisper-cli", "whisper-cpp", "whisper"], override: whisperOverride) }

    static var libwhisper: String? {
        let extra = libwhisperOverride
        let ok = extra.isEmpty ? strix_whisper_load(nil) : extra.withCString { strix_whisper_load($0) }
        guard ok, let p = strix_whisper_loaded_path() else { return nil }
        return String(cString: p)
    }

    static var physicalCPUCount: Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return Int(count)
        }
        return max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    static var physicalMemoryGB: Int {
        max(4, Int((ProcessInfo.processInfo.physicalMemory + (1 << 29)) >> 30))
    }
}

// MARK: - Process runner

struct ProcessResult {
    var status: Int32
    var stdout: String
    var stderr: String
}

enum ProcessError: Error, LocalizedError {
    case notFound(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .notFound(let s): return L("\(s)을(를) 찾을 수 없습니다. 설정 > 도구에서 경로를 확인하세요.")
        case .failed(let s): return s
        }
    }
}

/// How far ffmpeg has got (0…1), from a progress line such as "frame=… time=00:01:23.45 …". nil: not a progress line.
/// Kept out of the callers' closures: the arithmetic there is too slow for some compilers to type-check.
func ffmpegProgress(_ line: String, duration: Double) -> Double? {
    guard duration > 0,
          let r = line.range(of: #"time=(\d+):(\d+):(\d+\.\d+)"#, options: .regularExpression) else { return nil }
    let parts: [Double] = line[r].dropFirst(5).split(separator: ":").compactMap { Double($0) }
    guard parts.count == 3 else { return nil }
    let hours: Double = parts[0] * 3600
    let minutes: Double = parts[1] * 60
    let seconds: Double = hours + minutes + parts[2]
    return min(1, seconds / duration)
}

/// Runs a process asynchronously. Cancelling the Task terminates the process.
/// `onLine` receives stderr+stdout lines as they arrive (used for progress parsing).
func runProcess(_ exe: String, _ args: [String], lowPriority: Bool = false,
                onStart: (@Sendable (Int32) -> Void)? = nil,
                onLine: (@Sendable (String) -> Void)? = nil) async throws -> ProcessResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: exe)
    proc.arguments = args
    proc.qualityOfService = lowPriority ? .utility : .userInitiated
    let outPipe = Pipe(), errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    proc.standardInput = FileHandle.nullDevice

    final class Buffers: @unchecked Sendable {
        let lock = NSLock()
        var out = Data(), err = Data(), pendingErr = Data(), pendingOut = Data()
    }
    let buf = Buffers()

    @Sendable func drain(_ pending: inout Data, _ chunk: Data) {
        pending.append(chunk)
        while let idx = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let lineData = pending[pending.startIndex..<idx]
            pending.removeSubrange(pending.startIndex...idx)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty { onLine?(line) }
        }
    }

    outPipe.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        guard !d.isEmpty else { return }
        buf.lock.lock(); buf.out.append(d); if onLine != nil { drain(&buf.pendingOut, d) }; buf.lock.unlock()
    }
    errPipe.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        guard !d.isEmpty else { return }
        buf.lock.lock(); buf.err.append(d); if onLine != nil { drain(&buf.pendingErr, d) }; buf.lock.unlock()
    }

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, Error>) in
            proc.terminationHandler = { p in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                let restOut = (try? outPipe.fileHandleForReading.readToEnd()) ?? nil
                let restErr = (try? errPipe.fileHandleForReading.readToEnd()) ?? nil
                buf.lock.lock()
                if let r = restOut { buf.out.append(r) }
                if let r = restErr { buf.err.append(r) }
                let res = ProcessResult(status: p.terminationStatus,
                                        stdout: String(decoding: buf.out, as: UTF8.self),
                                        stderr: String(decoding: buf.err, as: UTF8.self))
                buf.lock.unlock()
                cont.resume(returning: res)
            }
            do {
                try proc.run()
                if lowPriority { setpriority(PRIO_PROCESS, UInt32(proc.processIdentifier), 10) }
                onStart?(proc.processIdentifier)
            } catch {
                cont.resume(throwing: error)
            }
        }
    } onCancel: {
        if proc.isRunning {
            // Ensure a SIGSTOP-paused child wakes up so it can receive SIGTERM and never linger as a zombie.
            kill(proc.processIdentifier, SIGCONT)
            proc.terminate()
        }
    }
}

/// Suspends / resumes a running process (used to pause heavy jobs during playback).
func signalProcess(_ pid: Int32, pause: Bool) {
    guard pid > 0 else { return }
    kill(pid, pause ? SIGSTOP : SIGCONT)
}

// MARK: - Media probe (ffmpeg -i parsing; ffprobe is optional)

struct MediaInfo {
    var duration: Double = 0
    var width = 0, height = 0
    var vcodec = "", acodec = ""
    var bitrate: Int64 = 0
    var audioTracks = 0, subTracks = 0
    var audioLanguages: [String] = []
}

enum MediaProbe {
    static func probe(_ path: String) async -> MediaInfo? {
        guard let ff = Tools.ffmpeg else { return await probeNative(path) }
        guard let res = try? await runProcess(ff, ["-hide_banner", "-nostdin", "-i", path], lowPriority: true) else { return nil }
        return parse(res.stderr)
    }

    /// Without the codec pack: what macOS can tell about the file (nil if it can't open it).
    static func probeNative(_ path: String) async -> MediaInfo? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else { return nil }
        var info = MediaInfo()
        info.duration = duration.seconds
        func codecName(_ track: AVAssetTrack) async -> String {
            guard let desc = try? await track.load(.formatDescriptions).first else { return "" }
            let fourCC = CMFormatDescriptionGetMediaSubType(desc)
            let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((fourCC >> $0) & 0xFF))) }
            let code = String(chars).trimmingCharacters(in: .whitespaces)
            let names = ["avc1": "h264", "avc3": "h264", "hvc1": "hevc", "hev1": "hevc", "mp4a": "aac", "ac-3": "ac3",
                         "ec-3": "eac3", "ap4h": "prores", "apcn": "prores", "av01": "av1", ".mp3": "mp3", "alac": "alac"]
            return names[code] ?? code
        }
        if let video = try? await asset.loadTracks(withMediaType: .video).first {
            info.vcodec = await codecName(video)
            if let size = try? await video.load(.naturalSize) {
                info.width = Int(abs(size.width))
                info.height = Int(abs(size.height))
            }
            if let rate = try? await video.load(.estimatedDataRate) { info.bitrate += Int64(rate) }
        }
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        info.audioTracks = audio.count
        for (i, track) in audio.enumerated() {
            if i == 0 { info.acodec = await codecName(track) }
            info.audioLanguages.append((try? await track.load(.languageCode)) ?? "")
            if let rate = try? await track.load(.estimatedDataRate) { info.bitrate += Int64(rate) }
        }
        info.subTracks = ((try? await asset.loadTracks(withMediaType: .subtitle)) ?? []).count
            + ((try? await asset.loadTracks(withMediaType: .closedCaption)) ?? []).count
        return info
    }

    static func parse(_ text: String) -> MediaInfo {
        var info = MediaInfo()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Duration:") {
                if let r = line.range(of: #"Duration: (\d+):(\d+):(\d+(?:\.\d+)?)"#, options: .regularExpression) {
                    let comps = line[r].dropFirst("Duration: ".count).split(separator: ":")
                    if comps.count == 3, let h = Double(comps[0]), let m = Double(comps[1]), let s = Double(comps[2]) {
                        info.duration = h * 3600 + m * 60 + s
                    }
                }
                if let r = line.range(of: #"bitrate: (\d+) kb/s"#, options: .regularExpression) {
                    let num = line[r].filter(\.isNumber)
                    info.bitrate = (Int64(num) ?? 0) * 1000
                }
            } else if line.hasPrefix("Stream #") {
                if line.contains(": Video:") && !line.contains("attached pic") && !line.contains("(attached") {
                    if info.vcodec.isEmpty {
                        let after = line.components(separatedBy: ": Video: ").last ?? ""
                        info.vcodec = String(after.split(whereSeparator: { $0 == " " || $0 == "," }).first ?? "")
                        if let r = after.range(of: #"\b(\d{2,5})x(\d{2,5})\b"#, options: .regularExpression) {
                            let wh = after[r].split(separator: "x")
                            info.width = Int(wh[0]) ?? 0
                            info.height = Int(wh[1]) ?? 0
                        }
                    }
                } else if line.contains(": Audio:") {
                    info.audioTracks += 1
                    if info.acodec.isEmpty {
                        let after = line.components(separatedBy: ": Audio: ").last ?? ""
                        info.acodec = String(after.split(whereSeparator: { $0 == " " || $0 == "," }).first ?? "")
                    }
                    if let r = line.range(of: #"\((\w{2,3})\)"#, options: .regularExpression) {
                        info.audioLanguages.append(String(line[r].dropFirst().dropLast()))
                    } else { info.audioLanguages.append("") }
                } else if line.contains(": Subtitle:") {
                    info.subTracks += 1
                }
            }
        }
        return info
    }
}

// MARK: - Thumbnails

enum Thumbnailer {
    /// Single cover frame at ~12% of the video (skips intros/black frames).
    static func makeCover(for path: String, duration: Double, at time: Double? = nil, to out: URL) async -> Bool {
        let t = time ?? (duration > 0 ? max(1, duration * 0.12) : 3)
        guard let ff = Tools.ffmpeg else { return await nativeFrame(of: path, at: t, width: 480, to: out) }
        let args = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-ss", String(format: "%.2f", t), "-i", path,
                    "-frames:v", "1", "-vf", "thumbnail=12,scale=480:-2", "-q:v", "4", out.path]
        let res = try? await runProcess(ff, args, lowPriority: true)
        if res?.status == 0, FileManager.default.fileExists(atPath: out.path) { return true }
        // Fallback: very short videos
        let res2 = try? await runProcess(ff, ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-i", path,
                                              "-frames:v", "1", "-vf", "scale=480:-2", "-q:v", "4", out.path], lowPriority: true)
        return res2?.status == 0
    }

    /// 10-frame horizontal strip for hover-scrubbing in the grid.
    /// Extracts frames in parallel (5 concurrent keyframe seeks) and composites in-memory with CoreGraphics (5–8x faster).
    static let stripFrames = 10
    static func makePreviewStrip(for path: String, duration: Double, to out: URL) async -> Bool {
        guard let ff = Tools.ffmpeg, duration > 2 else { return false }
        let frameW = 240, frameH = 136
        let tmp = AppPaths.work.appendingPathComponent("strip-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let concurrency = min(5, max(2, Tools.physicalCPUCount - 1))
        let frameURLs: [Int: URL] = await withTaskGroup(of: (Int, URL?).self) { group in
            var nextIndex = 0
            func scheduleNext() {
                guard nextIndex < stripFrames else { return }
                let idx = nextIndex
                nextIndex += 1
                let t = duration * (Double(idx) + 0.5) / Double(stripFrames)
                let f = tmp.appendingPathComponent(String(format: "%02d.jpg", idx))
                group.addTask {
                    if Task.isCancelled { return (idx, nil) }
                    _ = try? await runProcess(ff, [
                        "-hide_banner", "-nostdin", "-y", "-loglevel", "error",
                        "-ss", String(format: "%.2f", t), "-i", path,
                        "-frames:v", "1",
                        "-vf", "scale=\(frameW):\(frameH):force_original_aspect_ratio=decrease:force_divisible_by=2,pad=\(frameW):\(frameH):(ow-iw)/2:(oh-ih)/2",
                        "-q:v", "6", f.path
                    ], lowPriority: true)
                    return (idx, FileManager.default.fileExists(atPath: f.path) ? f : nil)
                }
            }
            for _ in 0..<concurrency { scheduleNext() }
            var map: [Int: URL] = [:]
            while let (idx, url) = await group.next() {
                if let url { map[idx] = url }
                scheduleNext()
            }
            return map
        }
        guard !Task.isCancelled, !frameURLs.isEmpty else { return false }

        // Composite all 10 frames horizontally in-memory using CoreGraphics (eliminates the 11th ffmpeg tile process)
        let totalW = frameW * stripFrames
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: totalW,
            height: frameH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }

        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: frameH))

        var lastCG: CGImage?
        for i in 0..<stripFrames {
            var cg: CGImage?
            if let u = frameURLs[i], let img = NSImage(contentsOf: u) {
                var rect = CGRect(origin: .zero, size: img.size)
                cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            }
            if let cg {
                lastCG = cg
            }
            if let drawImg = cg ?? lastCG {
                ctx.draw(drawImg, in: CGRect(x: i * frameW, y: 0, width: frameW, height: frameH))
            }
        }

        guard let stripCG = ctx.makeImage() else { return false }
        let rep = NSBitmapImageRep(cgImage: stripCG)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else { return false }
        do {
            try jpeg.write(to: out, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func frame(of path: String, at time: Double, width: Int = 480, asShown: Bool = false, to out: URL) async -> Bool {
        guard let ff = Tools.ffmpeg else { return await nativeFrame(of: path, at: time, width: width, to: out) }
        let res = try? await runProcess(ff, ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-ss", String(format: "%.3f", time),
                                             "-i", path, "-frames:v", "1", "-vf", asShown ? "scale=\(width):trunc(ow/dar/2)*2,setsar=1" : "scale=\(width):-2",
                                             "-q:v", "4", out.path])
        return res?.status == 0
    }
}

extension Thumbnailer {
    /// One frame as JPEG with macOS's own decoders (used when the codec pack isn't installed).
    static func nativeFrame(of path: String, at time: Double, width: Int, to out: URL) async -> Bool {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: width * 2)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        guard let (cg, _) = try? await generator.image(at: CMTime(seconds: max(0, time), preferredTimescale: 600)) else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else { return false }
        return (try? jpeg.write(to: out, options: .atomic)) != nil
    }
}

// MARK: - Quick hash (size + 3 x 64KB samples). Detects duplicates & moved files in milliseconds.

enum QuickHash {
    static func compute(_ path: String, size: Int64) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        withUnsafeBytes(of: size.littleEndian) { hasher.update(bufferPointer: $0) }
        let chunk = 64 * 1024
        let offsets: [Int64] = size <= Int64(chunk * 3) ? [0] : [0, size / 2 - Int64(chunk / 2), size - Int64(chunk)]
        for off in offsets {
            do {
                try fh.seek(toOffset: UInt64(max(0, off)))
                if let d = try fh.read(upToCount: chunk) { hasher.update(data: d) }
            } catch { return nil }
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Image cache

final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()
    private let keyLock = NSLock()
    private var keysByPath: [String: Set<NSString>] = [:]
    init() { cache.countLimit = 600; cache.totalCostLimit = 200 * 1024 * 1024 }

    func image(at url: URL, version: Int = 0) async -> NSImage? {
        let key = "\(url.path)#\(version)" as NSString
        if let img = cache.object(forKey: key) { return img }
        let img: NSImage? = await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return NSImage(data: data)
        }.value
        if let img {
            cache.setObject(img, forKey: key, cost: Int(img.size.width * img.size.height * 4))
            _ = keyLock.withLock { keysByPath[url.path, default: []].insert(key) }
        }
        return img
    }

    func applyLimits(count: Int, costMB: Int) {
        cache.countLimit = max(50, count)
        cache.totalCostLimit = max(32, costMB) * 1024 * 1024
    }

    func invalidate(_ url: URL) {
        keyLock.lock()
        let keys = keysByPath.removeValue(forKey: url.path) ?? []
        keyLock.unlock()
        for k in keys { cache.removeObject(forKey: k) }
    }
}

// MARK: - 영상에 딸린 파일

/// 영상 번호로 이름을 붙여 저장한 파일과 설정. 번호는 다시 쓰일 수 있으므로 기록을 지울 때 함께 지웁니다.
enum VideoFiles {
    static func removeThumbnails(_ id: Int64) {
        for url in [AppPaths.thumb(id), AppPaths.preview(id)] {
            try? FileManager.default.removeItem(at: url)
            ImageCache.shared.invalidate(url)
        }
    }

    static func remove(_ id: Int64) {
        removeThumbnails(id)
        try? FileManager.default.removeItem(at: AppPaths.sub("compat").appendingPathComponent("\(id).mp4"))
        LiveCueCache.remove(videoID: id)
        for key in ["subPick", "subPick2", "strix.liveLanguage", "subDelay"] { UserDefaults.standard.removeObject(forKey: "\(key).\(id)") }
    }
}
