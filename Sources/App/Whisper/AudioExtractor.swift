import Foundation
import Accelerate
import AVFoundation
import CoreMedia

/// Memory-mapped 16 kHz mono 16-bit PCM WAV reader for zero-copy slicing into Float32 buffers.
final class MappedAudio: @unchecked Sendable {
    static let sampleRate = 16_000

    let url: URL
    let duration: Double
    private let data: Data
    private let pcmOffset: Int
    private let sampleCount: Int

    init(wavURL: URL) throws {
        self.url = wavURL
        let mapped = try Data(contentsOf: wavURL, options: .mappedIfSafe)
        let (offset, bytes) = try Self.parseWavDataRange(mapped)
        self.data = mapped
        self.pcmOffset = offset
        self.sampleCount = bytes / 2
        self.duration = Double(sampleCount) / Double(Self.sampleRate)
    }

    var totalSamples: Int { sampleCount }

    /// Extracts normalized Float32 samples in [-1.0, 1.0] for [start, end) seconds using vDSP.
    func readFloatSamples(start: Double, end: Double) -> [Float] {
        let s0 = max(0, min(sampleCount, Int((start * Double(Self.sampleRate)).rounded(.down))))
        let s1 = max(s0, min(sampleCount, Int((end * Double(Self.sampleRate)).rounded(.up))))
        let count = s1 - s0
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: pcmOffset + s0 * 2).assumingMemoryBound(to: Int16.self)
            vDSP_vflt16(base, 1, &out, 1, vDSP_Length(count))
        }
        var scale: Float = 1.0 / 32768.0
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(count))
        return out
    }

    /// Writes [start, end) seconds as a standalone 16 kHz mono WAV file (for CLI backend).
    func writeWavSlice(start: Double, end: Double, to destination: URL) throws {
        let s0 = max(0, min(sampleCount, Int((start * Double(Self.sampleRate)).rounded(.down))))
        let s1 = max(s0, min(sampleCount, Int((end * Double(Self.sampleRate)).rounded(.up))))
        let byteCount = max(0, (s1 - s0) * 2)
        let pcmStart = pcmOffset + s0 * 2
        let slice = data.subdata(in: pcmStart..<(pcmStart + byteCount))
        try Self.writeWav(pcm16: slice, to: destination)
    }

    static func writeWav(pcm16: Data, to url: URL) throws {
        var header = Data(capacity: 44)
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        header.append(contentsOf: "RIFF".utf8); u32(36 + pcm16.count)
        header.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        header.append(contentsOf: "data".utf8); u32(pcm16.count)
        try (header + pcm16).write(to: url, options: .atomic)
    }

    static func parseWavDataRange(_ data: Data) throws -> (offset: Int, bytes: Int) {
        guard data.count >= 44 else { throw TranscribeError.audioFailed(L("WAV 파일이 너무 작습니다")) }
        var offset = 12
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            let b0 = Int(data[offset + 4])
            let b1 = Int(data[offset + 5]) << 8
            let b2 = Int(data[offset + 6]) << 16
            let b3 = Int(data[offset + 7]) << 24
            let size = b0 | b1 | b2 | b3
            offset += 8
            if id == "data" {
                let avail = max(0, data.count - offset)
                let len = (size <= 0 || size == 0x7FFFFFFF) ? avail : min(size, avail)
                return (offset, len)
            }
            offset += size + (size & 1)
        }
        throw TranscribeError.audioFailed(L("WAV data 청크를 찾을 수 없습니다"))
    }
}

/// macOS Accelerate (vDSP) native speech-band enhancement for dialogue clarity & 2nd-pass re-decoding.
enum AudioDSP {
    /// Applies a 70 Hz high-pass filter (removes rumble/DC) and gentle windowed AGC (lifts quiet whispers up to +12 dB without clipping).
    static func enhanceDialogue(_ samples: [Float], sampleRate: Float = 16_000) -> [Float] {
        let n = samples.count
        guard n > 32 else { return samples }

        // 1) 1st-order 70 Hz high-pass filter
        let rc = 1.0 / (2.0 * Float.pi * 70.0)
        let dt = 1.0 / sampleRate
        let alpha = rc / (rc + dt)
        var out = [Float](repeating: 0, count: n)
        out[0] = samples[0]
        for i in 1..<n {
            out[i] = alpha * (out[i - 1] + samples[i] - samples[i - 1])
        }

        // 2) Windowed soft AGC (200 ms blocks, target RMS -18 dBFS ≈ 0.125, max gain 4.0x, smooth gain ramp)
        let block = max(1, Int(sampleRate * 0.20))
        let targetRMS: Float = 0.125
        let noiseFloorRMS: Float = 0.004
        var prevGain: Float = 1.0

        var offset = 0
        while offset < n {
            let count = min(block, n - offset)
            var rms: Float = 0
            out.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress!.advanced(by: offset), 1, &rms, vDSP_Length(count))
            }
            let desiredGain: Float
            if rms > noiseFloorRMS {
                desiredGain = min(4.0, max(0.5, targetRMS / rms))
            } else {
                desiredGain = 1.0
            }
            let oldGain = prevGain
            let smoothedGain = oldGain * 0.65 + desiredGain * 0.35
            prevGain = smoothedGain

            // Linear ramp across block from previous gain to new gain to avoid clicks + vectorized soft tanh limiter
            let startGain = (offset == 0) ? smoothedGain : oldGain
            let stepGain = count > 1 ? (smoothedGain - startGain) / Float(count - 1) : 0
            out.withUnsafeMutableBufferPointer { buf in
                let ptr = buf.baseAddress!.advanced(by: offset)
                for k in 0..<count {
                    ptr[k] *= (startGain + stepGain * Float(k))
                }
                var cnt = Int32(count)
                vvtanhf(ptr, ptr, &cnt)
            }
            offset += count
        }
        return out
    }
}

// MARK: - Audio Extraction

enum AudioExtractor {
    /// A stretch of audio as 16 kHz mono 16-bit WAV (real-time captions, language detection).
    /// ffmpeg when the codec pack is installed; otherwise macOS decodes it (formats AVFoundation can open).
    static func extractRange(videoPath: String, start: Double, length: Double, audioTrack: Int,
                             ffmpeg: String?, highpass: Bool, to wav: URL) async throws {
        if let ffmpeg {
            // -ss before -i: fast seek, then only this stretch is decoded.
            var args = ["-hide_banner", "-nostdin", "-y",
                        "-ss", String(format: "%.3f", start), "-t", String(format: "%.3f", length),
                        "-i", videoPath, "-map", "0:a:\(max(0, audioTrack))", "-vn", "-sn", "-dn",
                        "-ac", "1", "-ar", "\(MappedAudio.sampleRate)"]
            if highpass { args += ["-af", "highpass=f=70"] }
            args += ["-c:a", "pcm_s16le", wav.path]
            let res = try await runProcess(ffmpeg, args)
            guard res.status == 0 else { throw TranscribeError.audioFailed(String(res.stderr.suffix(200))) }
            return
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw TranscribeError.noAudioTrack }
        let track = tracks[min(max(0, audioTrack), tracks.count - 1)]
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, start), preferredTimescale: 600),
                                       duration: CMTime(seconds: max(0.1, length), preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(MappedAudio.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TranscribeError.audioFailed(L("이 형식은 macOS가 소리를 읽지 못합니다. 설정 > 부가 기능에서 범용 코덱을 다운로드하세요."))
        }
        reader.add(output)
        guard reader.startReading() else {
            throw TranscribeError.audioFailed(reader.error?.localizedDescription ?? L("오디오를 읽지 못했습니다."))
        }
        var pcm = Data()
        while let buffer = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(buffer) {
                let length = CMBlockBufferGetDataLength(block)
                if length > 0 {
                    var chunk = Data(count: length)
                    let ok = chunk.withUnsafeMutableBytes { raw in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                    } == kCMBlockBufferNoErr
                    if ok { pcm.append(chunk) }
                }
            }
            try Task.checkCancellation()
        }
        guard reader.status != .failed else {
            throw TranscribeError.audioFailed(reader.error?.localizedDescription ?? L("오디오를 읽지 못했습니다."))
        }
        try MappedAudio.writeWav(pcm16: pcm, to: wav)
    }

    /// Extracts 16 kHz mono s16le WAV from the video once into `wavURL` (cached across resumes).
    static func extract(
        videoPath: String,
        duration: Double,
        audioTrack: Int,
        dialogueBoost: Bool,
        priority: WhisperExecutionPriority,
        to wavURL: URL,
        onPID: (@Sendable (Int32) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MappedAudio {
        if FileManager.default.fileExists(atPath: wavURL.path),
           let existing = try? MappedAudio(wavURL: wavURL),
           existing.totalSamples > 0 {
            onProgress(1)
            return existing
        }
        if let ff = Tools.ffmpeg {
            return try await extractWithFFmpeg(
                ffmpeg: ff,
                videoPath: videoPath,
                duration: duration,
                audioTrack: audioTrack,
                dialogueBoost: dialogueBoost,
                priority: priority,
                to: wavURL,
                onPID: onPID,
                onProgress: onProgress
            )
        }
        // Native macOS AVAssetReader fallback when ffmpeg is not installed (zero-dependency for MP4/MOV/M4V/MP3/M4A)
        return try await extractNativeAVFoundation(
            videoPath: videoPath,
            duration: duration,
            audioTrack: audioTrack,
            dialogueBoost: dialogueBoost,
            to: wavURL,
            onProgress: onProgress
        )
    }

    private static func extractWithFFmpeg(
        ffmpeg ff: String,
        videoPath: String,
        duration: Double,
        audioTrack: Int,
        dialogueBoost: Bool,
        priority: WhisperExecutionPriority,
        to wavURL: URL,
        onPID: (@Sendable (Int32) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MappedAudio {
        let tmp = wavURL.deletingLastPathComponent().appendingPathComponent("audio.tmp.wav")
        try? FileManager.default.removeItem(at: tmp)

        let filter = dialogueBoost ? "highpass=f=70,dynaudnorm=f=150:g=15:p=0.9" : "highpass=f=70"
        let trackIndex = max(0, audioTrack)
        let dur = max(1.0, duration)
        let args = [
            "-hide_banner", "-nostdin", "-y",
            "-threads", "0",
            "-i", videoPath,
            "-map", "0:a:\(trackIndex)",
            "-vn", "-sn", "-dn",
            "-ac", "1", "-ar", "\(MappedAudio.sampleRate)",
            "-af", filter,
            "-c:a", "pcm_s16le",
            tmp.path,
        ]

        let res = try await runProcess(ff, args, lowPriority: priority.isLowPriority, onStart: onPID) { line in
            if let r = line.range(of: #"time=(\d+):(\d+):(\d+\.\d+)"#, options: .regularExpression) {
                let parts = line[r].dropFirst(5).split(separator: ":").compactMap { Double($0) }
                if parts.count == 3 {
                    let sec = parts[0] * 3600 + parts[1] * 60 + parts[2]
                    onProgress(min(1, max(0, sec / dur)))
                }
            }
        }
        try Task.checkCancellation()
        guard res.status == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            let err = res.stderr
            if err.contains("matches no streams") || err.contains("does not contain any stream") {
                throw TranscribeError.noAudioTrack
            }
            throw TranscribeError.audioFailed(String(err.suffix(300)))
        }
        try? FileManager.default.removeItem(at: wavURL)
        try FileManager.default.moveItem(at: tmp, to: wavURL)
        onProgress(1)
        let mapped = try MappedAudio(wavURL: wavURL)
        guard mapped.totalSamples > 0 else { throw TranscribeError.noAudioTrack }
        return mapped
    }

    /// Extracts 16 kHz mono s16le PCM natively using macOS AVAssetReader when ffmpeg is unavailable.
    private static func extractNativeAVFoundation(
        videoPath: String,
        duration: Double,
        audioTrack: Int,
        dialogueBoost: Bool,
        to wavURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> MappedAudio {
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw TranscribeError.noAudioTrack }
        let track = tracks[min(max(0, audioTrack), tracks.count - 1)]

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(MappedAudio.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TranscribeError.audioFailed(L("macOS 네이티브 오디오 디코딩에 실패했습니다. MKV/AVI 등은 ffmpeg 설치를 권장합니다."))
        }
        reader.add(output)
        guard reader.startReading() else {
            throw TranscribeError.audioFailed(reader.error?.localizedDescription ?? L("AVAssetReader 시작 실패"))
        }

        let tmp = wavURL.deletingLastPathComponent().appendingPathComponent("audio.tmp.wav")
        try? FileManager.default.removeItem(at: tmp)
        FileManager.default.createFile(atPath: tmp.path, contents: Data(repeating: 0, count: 44))
        guard let fh = try? FileHandle(forWritingTo: tmp) else {
            throw TranscribeError.audioFailed(L("임시 WAV 파일을 생성할 수 없습니다."))
        }
        var closed = false
        defer {
            if !closed { try? fh.close() }
            if FileManager.default.fileExists(atPath: tmp.path) { try? FileManager.default.removeItem(at: tmp) }
        }
        try fh.seek(toOffset: 44)

        var totalPCMBytes: UInt64 = 0
        var chunkBuf = Data()
        chunkBuf.reserveCapacity(16_000 * 2 * 10) // 10s chunks (~320 KB) to keep peak RAM tiny even on 3-hour movies
        let chunkLimit = 16_000 * 2 * 10

        func flushChunk() throws {
            guard !chunkBuf.isEmpty else { return }
            if dialogueBoost {
                let count = chunkBuf.count / 2
                if count > 0 {
                    var floats = [Float](repeating: 0, count: count)
                    chunkBuf.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                        vDSP_vflt16(base, 1, &floats, 1, vDSP_Length(count))
                    }
                    var scale: Float = 1.0 / 32768.0
                    vDSP_vsmul(floats, 1, &scale, &floats, 1, vDSP_Length(count))
                    let enhanced = AudioDSP.enhanceDialogue(floats)
                    var outInt16 = [Int16](repeating: 0, count: count)
                    var invScale: Float = 32767.0
                    var scaled = [Float](repeating: 0, count: count)
                    vDSP_vsmul(enhanced, 1, &invScale, &scaled, 1, vDSP_Length(count))
                    vDSP_vfix16(scaled, 1, &outInt16, 1, vDSP_Length(count))
                    let outData = outInt16.withUnsafeBytes { Data($0) }
                    try fh.write(contentsOf: outData)
                    totalPCMBytes += UInt64(outData.count)
                }
            } else {
                try fh.write(contentsOf: chunkBuf)
                totalPCMBytes += UInt64(chunkBuf.count)
            }
            chunkBuf.removeAll(keepingCapacity: true)
        }

        let dur = max(1.0, duration)
        while let sampleBuf = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if let block = CMSampleBufferGetDataBuffer(sampleBuf) {
                var length = 0
                var pointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
                   let pointer, length > 0 {
                    chunkBuf.append(UnsafeBufferPointer(start: pointer, count: length))
                    if chunkBuf.count >= chunkLimit {
                        try flushChunk()
                    }
                }
            }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuf))
            if pts.isFinite && pts >= 0 {
                onProgress(min(0.99, pts / dur))
            }
        }
        try flushChunk()

        if reader.status == .failed {
            throw TranscribeError.audioFailed(reader.error?.localizedDescription ?? L("네이티브 오디오 추출 실패"))
        }
        guard totalPCMBytes > 0 else { throw TranscribeError.noAudioTrack }

        // Patch 44-byte RIFF/WAV header in place
        let pcmSize = Int(min(totalPCMBytes, UInt64(Int32.max - 36)))
        var header = Data(capacity: 44)
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        header.append(contentsOf: "RIFF".utf8); u32(36 + pcmSize)
        header.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1)
        u32(MappedAudio.sampleRate); u32(MappedAudio.sampleRate * 2); u16(2); u16(16)
        header.append(contentsOf: "data".utf8); u32(pcmSize)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: header)
        try fh.close()
        closed = true

        try? FileManager.default.removeItem(at: wavURL)
        try FileManager.default.moveItem(at: tmp, to: wavURL)
        onProgress(1)
        return try MappedAudio(wavURL: wavURL)
    }
}
