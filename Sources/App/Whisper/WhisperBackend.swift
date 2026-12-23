import Foundation
import Metal

// MARK: - Cooperative Cancel / Pause Flag

final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    var isCancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
        set { lock.lock(); _cancelled = newValue; lock.unlock() }
    }
}

// MARK: - Backend Protocol

protocol WhisperBackend: Sendable {
    var kind: WhisperBackendKind { get }

    func detectLanguage(
        audio: MappedAudio,
        start: Double,
        end: Double,
        model: WhisperModel,
        threads: Int,
        priority: WhisperExecutionPriority,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?
    ) async throws -> [String: Float]

    func transcribe(
        window: SpeechWindow,
        audio: MappedAudio,
        model: WhisperModel,
        config: DecodeConfig,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?,
        onSegment: (@Sendable (RawSegment) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (segments: [RawSegment], language: String)
}

// MARK: - Resident libwhisper Session (Actor)

/// Holds resident `whisper_context*` instances in RAM/VRAM across windows and batch jobs
/// to eliminate repeated 0.5–3 GB cold model reloads (supports LRU multi-model caching on high-RAM Macs).
/// All C-library calls (init, detect, transcribe, free) are strictly serialized onto `workerQueue`
/// and gated against actor reentrancy so a `whisper_context*` can never be freed while in use.
actor WhisperSession {
    static let shared = WhisperSession()
    /// Real-time captions keep their own small model loaded here, so they never wait behind a subtitle job
    /// and don't reload the model for every few seconds of audio.
    static let live = WhisperSession()
    static let idleEvictSeconds: TimeInterval = 300 // 5 minutes

    private struct Key: Equatable {
        var modelPath: String
        var useGPU: Bool
        var flashAttn: Bool
        var gpuDevice: Int32
    }

    private struct CachedContext {
        var key: Key
        var ptr: UnsafeMutableRawPointer
        var lastUsed: CFAbsoluteTime
        /// 지금 어떤 추론 호출이 이 컨텍스트를 쓰는 중인지 (동시 작업 시 같은 모델도 컨텍스트를 따로 씁니다)
        var inUse: Bool = false
    }

    private var cache: [CachedContext] = []
    private var maxCachedContexts: Int = 1
    private var evictTask: Task<Void, Never>?
    /// 동시에 진행 중인 추론 호출 수와 허용 상한 (자막 작업 여러 개를 동시에 돌릴 때 > 1)
    private var activeCalls = 0
    private var maxParallel = 1
    private var pendingEvict = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// 컨텍스트마다 독립적으로 돌 수 있도록 동시 실행 큐를 씁니다 (한 컨텍스트는 한 번에 한 호출만 사용).
    private let workerQueue = DispatchQueue(label: "strix.libwhisper.worker", qos: .userInitiated, attributes: .concurrent)

    /// Apple Silicon (unified memory + Apple7 simdgroup_mm) benefits from GPU FlashAttention;
    /// Intel/AMD discrete Metal GPUs (e.g. Radeon Pro 5600M) lack simdgroup_mm and stall or corrupt
    /// logits with Metal FA=1, so disable FA on non-Apple7 Metal while keeping FA=1 on CPU (3x faster).
    nonisolated static func preferredFlashAttention(useGPU: Bool) -> Bool {
        guard useGPU else { return true }
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return dev.hasUnifiedMemory && dev.supportsFamily(.apple7)
    }

    /// Maximum GPU-resident models safe for this Mac's VRAM budget (2 for >= 6 GB VRAM, 1 otherwise).
    nonisolated static func maxGPUContexts() -> Int {
        guard let dev = MTLCreateSystemDefaultDevice() else { return 1 }
        return dev.recommendedMaxWorkingSetSize >= 6 * 1_073_741_824 ? 2 : 1
    }

    func setCacheCapacity(_ capacity: Int) {
        maxCachedContexts = max(1, min(3, capacity))
    }

    /// 동시에 돌릴 수 있는 추론 호출 수 (JobQueue가 사양·메모리에 맞춰 정해 줍니다).
    func setMaxParallel(_ n: Int) {
        maxParallel = max(1, min(4, n))
        // 상한이 바뀌면 기다리던 호출을 모두 깨워 다시 확인하게 합니다 (각자 acquireGate 루프에서 재검사).
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume() }
    }

    private var cacheCapacity: Int { max(maxCachedContexts, maxParallel) }

    private func acquireGate() async {
        while activeCalls >= maxParallel {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }
        activeCalls += 1
        evictTask?.cancel()
        evictTask = nil
    }

    private func releaseGate(_ ctx: UnsafeMutableRawPointer? = nil) async {
        if let ctx, let idx = cache.firstIndex(where: { $0.ptr == ctx }) {
            cache[idx].inUse = false
            cache[idx].lastUsed = CFAbsoluteTimeGetCurrent()
        }
        activeCalls = max(0, activeCalls - 1)
        if activeCalls == 0 {
            let shouldEvict = pendingEvict
            pendingEvict = false
            if shouldEvict {
                await releaseIdleContextsOnWorker()
            } else {
                scheduleIdleEvict()
            }
        }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    private func runOnWorker<T: Sendable>(qos: DispatchQoS = .userInitiated, _ body: @escaping @Sendable () -> T) async -> T {
        let queue = workerQueue
        return await withCheckedContinuation { cont in
            queue.async(qos: qos) {
                cont.resume(returning: body())
            }
        }
    }

    private func releaseContextPtr(_ ptr: UnsafeMutableRawPointer) async {
        let rawCtx = UInt(bitPattern: ptr)
        await runOnWorker {
            if let p = UnsafeMutableRawPointer(bitPattern: rawCtx) {
                strix_whisper_free(p)
            }
        }
    }

    /// 쓰이지 않는 컨텍스트만 해제합니다 (다른 작업이 추론 중인 컨텍스트는 건드리지 않음).
    private func releaseIdleContextsOnWorker() async {
        let idle = cache.filter { !$0.inUse }
        guard !idle.isEmpty else { return }
        let rawPtrs = idle.map { UInt(bitPattern: $0.ptr) }
        cache.removeAll { !$0.inUse }
        await runOnWorker {
            for raw in rawPtrs {
                if let ptr = UnsafeMutableRawPointer(bitPattern: raw) {
                    strix_whisper_free(ptr)
                }
            }
        }
    }

    private func evictOldestIfNeeded(forGPU incomingGPU: Bool) async {
        // Respect GPU VRAM budget first
        if incomingGPU {
            let gpuCap = min(cacheCapacity, Self.maxGPUContexts())
            while cache.filter({ $0.key.useGPU }).count >= gpuCap {
                if let idx = cache.enumerated()
                    .filter({ $0.element.key.useGPU && !$0.element.inUse })
                    .min(by: { $0.element.lastUsed < $1.element.lastUsed })?.offset {
                    let removed = cache.remove(at: idx)
                    await releaseContextPtr(removed.ptr)
                } else {
                    break
                }
            }
        }
        // Respect overall resident context budget
        while cache.count >= cacheCapacity {
            if let idx = cache.enumerated()
                .filter({ !$0.element.inUse })
                .min(by: { $0.element.lastUsed < $1.element.lastUsed })?.offset {
                let removed = cache.remove(at: idx)
                await releaseContextPtr(removed.ptr)
            } else {
                break
            }
        }
    }

    private func ensureContext(modelPath: String, useGPU: Bool, gpuDevice: Int32, allowCPUFallback: Bool) async throws -> UnsafeMutableRawPointer {
        // ggml-metal exposes the system default Metal device as MTL0 (index 0).
        let effectiveDevice: Int32 = 0
        let preferFA = Self.preferredFlashAttention(useGPU: useGPU)
        let wanted = Key(modelPath: modelPath, useGPU: useGPU, flashAttn: preferFA, gpuDevice: effectiveDevice)
        if let idx = cache.firstIndex(where: { $0.key == wanted && !$0.inUse }) {
            cache[idx].lastUsed = CFAbsoluteTimeGetCurrent()
            cache[idx].inUse = true
            return cache[idx].ptr
        }
        // Also match if an earlier assisted fallback loaded CPU or FA=0 for the exact same modelPath + useGPU request
        if allowCPUFallback, let idx = cache.firstIndex(where: { !$0.inUse && $0.key.modelPath == modelPath && $0.key.gpuDevice == effectiveDevice && ($0.key.useGPU == useGPU || !$0.key.useGPU) }) {
            if cache[idx].key.useGPU == useGPU {
                cache[idx].lastUsed = CFAbsoluteTimeGetCurrent()
                cache[idx].inUse = true
                return cache[idx].ptr
            }
        }

        await evictOldestIfNeeded(forGPU: useGPU)
        guard Tools.libwhisper != nil else { throw TranscribeError.noWhisper }

        func attemptInit() async -> (UInt, Bool, Bool, String) {
            await runOnWorker {
                strix_whisper_clear_last_error()
                // 1st pass: optimal configuration (Apple Silicon Metal FA=1, Intel/AMD Metal FA=0, CPU FA=1)
                if let ctx = strix_whisper_init(modelPath, useGPU, preferFA, effectiveDevice) {
                    return (UInt(bitPattern: ctx), useGPU, preferFA, "")
                }
                // 2nd pass: if GPU init failed with FA=1, retry GPU with FA=0
                if useGPU && preferFA, let ctx = strix_whisper_init(modelPath, true, false, effectiveDevice) {
                    return (UInt(bitPattern: ctx), true, false, "")
                }
                let msg = strix_whisper_last_error().map { String(cString: $0) } ?? ""
                return (0, useGPU, preferFA, msg)
            }
        }

        var (rawPtr, usedGPU, usedFA, errMsg) = await attemptInit()

        // If GPU init failed while another cached context was holding VRAM, free all cached contexts and retry once!
        if rawPtr == 0 && useGPU && cache.contains(where: { !$0.inUse }) {
            await releaseIdleContextsOnWorker()
            (rawPtr, usedGPU, usedFA, errMsg) = await attemptInit()
        }

        // 3rd pass: in assisted GPU mode, seamlessly fall back to CPU (FA=1) without failing the job
        if rawPtr == 0 && useGPU && allowCPUFallback {
            (rawPtr, usedGPU, usedFA, errMsg) = await runOnWorker {
                strix_whisper_clear_last_error()
                if let cpuCtx = strix_whisper_init(modelPath, false, true, 0) {
                    return (UInt(bitPattern: cpuCtx), false, true, "")
                }
                let msg = strix_whisper_last_error().map { String(cString: $0) } ?? ""
                return (0, false, true, msg)
            }
        }

        if let ptr = UnsafeMutableRawPointer(bitPattern: rawPtr) {
            let loadedKey = Key(modelPath: modelPath, useGPU: usedGPU, flashAttn: usedFA, gpuDevice: effectiveDevice)
            cache.append(CachedContext(key: loadedKey, ptr: ptr, lastUsed: CFAbsoluteTimeGetCurrent(), inUse: true))
            return ptr
        }
        let detail = errMsg.isEmpty ? L("음성 인식 엔진 초기화에 실패했습니다.") : L("음성 인식 엔진 초기화 실패: \(errMsg)")
        throw TranscribeError.whisperFailed(detail)
    }

    private var idleEvictSeconds: TimeInterval = 300

    /// Loads a model ahead of time so the first real transcription doesn't pay for it. Errors are ignored:
    /// the real call loads (and reports) it again.
    func prewarm(modelPath: String, useGPU: Bool) async {
        await acquireGate()
        var ctx: UnsafeMutableRawPointer?
        ctx = try? await ensureContext(modelPath: modelPath, useGPU: useGPU, gpuDevice: 0, allowCPUFallback: true)
        await releaseGate(ctx)
    }

    func setIdleEvict(seconds: TimeInterval) {
        idleEvictSeconds = max(0, seconds)
    }

    private func scheduleIdleEvict() {
        evictTask?.cancel()
        evictTask = nil
        let delay = idleEvictSeconds
        if delay <= 0 {
            evictTask = Task { [weak self] in
                await self?.evict()
            }
            return
        }
        evictTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.evict()
        }
    }

    func evict() async {
        evictTask?.cancel()
        evictTask = nil
        if activeCalls > 0 {
            pendingEvict = true
            return
        }
        await releaseIdleContextsOnWorker()
    }

    func detectLanguage(
        samples: [Float],
        modelPath: String,
        useGPU: Bool,
        gpuDevice: Int32 = 0,
        allowCPUFallback: Bool = false,
        threads: Int
    ) async throws -> [String: Float] {
        await acquireGate()
        var acquiredCtx: UnsafeMutableRawPointer?
        do {
            let ctx = try await ensureContext(modelPath: modelPath, useGPU: useGPU, gpuDevice: gpuDevice, allowCPUFallback: allowCPUFallback)
            acquiredCtx = ctx
            let rawCtx = UInt(bitPattern: ctx)
            let result: [String: Float] = await runOnWorker {
                guard let ptr = UnsafeMutableRawPointer(bitPattern: rawCtx) else { return [:] }
                let maxID = Int(strix_whisper_lang_max_id())
                guard maxID >= 0 else { return [:] }
                var probs = [Float](repeating: 0, count: maxID + 1)
                let top: Int32 = samples.withUnsafeBufferPointer { sBuf in
                    probs.withUnsafeMutableBufferPointer { pBuf in
                        strix_whisper_detect_language(
                            ptr,
                            sBuf.baseAddress,
                            Int32(sBuf.count),
                            Int32(max(1, threads)),
                            pBuf.baseAddress,
                            Int32(pBuf.count)
                        )
                    }
                }
                guard top >= 0 else { return [:] }
                var out: [String: Float] = [:]
                for id in 0...maxID where probs[id] > 0.001 {
                    if let cstr = strix_whisper_lang_str(Int32(id)) {
                        out[String(cString: cstr)] = probs[id]
                    }
                }
                return out
            }
            await releaseGate(ctx)
            return result
        } catch {
            await releaseGate(acquiredCtx)
            throw error
        }
    }

    func transcribe(
        window: SpeechWindow,
        samples: [Float],
        modelPath: String,
        useGPU: Bool,
        gpuDevice: Int32 = 0,
        allowCPUFallback: Bool = false,
        config: DecodeConfig,
        onSegment: (@Sendable (RawSegment) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (segments: [RawSegment], language: String) {
        await acquireGate()
        var acquiredCtx: UnsafeMutableRawPointer?
        do {
            let ctx = try await ensureContext(modelPath: modelPath, useGPU: useGPU, gpuDevice: gpuDevice, allowCPUFallback: allowCPUFallback)
            acquiredCtx = ctx
            // 동시에 여러 작업이 추론 중이면 CPU 스레드를 나눠 씁니다 (합계가 설정 스레드를 넘지 않게).
            let threadShare = max(1, activeCalls)
            let cancelFlag = AtomicCancelFlag()
            let rawCtx = UInt(bitPattern: ctx)
            let queue = workerQueue

            final class CallbackBox: @unchecked Sendable {
                let ctxRaw: UInt
                let windowStart: Double
                let cancelFlag: AtomicCancelFlag
                let onSegment: (@Sendable (RawSegment) -> Void)?
                let onProgress: @Sendable (Double) -> Void

                init(ctxRaw: UInt, windowStart: Double, cancelFlag: AtomicCancelFlag,
                     onSegment: (@Sendable (RawSegment) -> Void)?, onProgress: @escaping @Sendable (Double) -> Void) {
                    self.ctxRaw = ctxRaw
                    self.windowStart = windowStart
                    self.cancelFlag = cancelFlag
                    self.onSegment = onSegment
                    self.onProgress = onProgress
                }
            }

            let box = CallbackBox(
                ctxRaw: rawCtx,
                windowStart: window.start,
                cancelFlag: cancelFlag,
                onSegment: onSegment,
                onProgress: onProgress
            )

            let output: (segments: [RawSegment], language: String) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let qos: DispatchQoS = config.priority.dispatchQoS
                    let effectiveThreads = max(1, config.priority.effectiveThreads(base: config.threads) / threadShare)
                    queue.async(qos: qos) {
                        guard let ptr = UnsafeMutableRawPointer(bitPattern: rawCtx) else {
                            cont.resume(throwing: TranscribeError.whisperFailed(L("유효하지 않은 컨텍스트")))
                            return
                        }
                        strix_whisper_clear_last_error()
                        let rc: Int32 = withExtendedLifetime(box) {
                            let ud = Unmanaged.passUnretained(box).toOpaque()
                            let segCB: strix_whisper_segment_cb = { segIdx, userData in
                                guard let userData else { return }
                                let b = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                                guard let onSeg = b.onSegment,
                                      let p = UnsafeMutableRawPointer(bitPattern: b.ctxRaw) else { return }
                                // Fast text-only extraction for live preview (full token extraction runs once at window end)
                                if let seg = WhisperSession.extractSegmentTextOnly(ctx: p, index: segIdx, windowStart: b.windowStart) {
                                    onSeg(seg)
                                }
                            }
                            let progCB: strix_whisper_progress_cb = { pct, userData in
                                guard let userData else { return }
                                let b = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                                b.onProgress(min(1.0, max(0.0, Double(pct) / 100.0)))
                            }
                            let abortCB: strix_whisper_abort_cb = { userData in
                                guard let userData else { return false }
                                let b = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                                return b.cancelFlag.isCancelled
                            }

                            let langC = strdup(config.language)
                            let promptC = config.prompt.isEmpty ? nil : strdup(config.prompt)
                            let vadC = config.vadModelPath.flatMap { $0.isEmpty ? nil : strdup($0) }
                            defer {
                                if let langC { free(langC) }
                                if let promptC { free(promptC) }
                                if let vadC { free(vadC) }
                            }

                            var runCfg = strix_whisper_run_config(
                                n_threads: Int32(max(1, effectiveThreads)),
                                beam_size: Int32(max(1, config.beam)),
                                max_context: Int32(config.noContext ? 0 : config.maxContext),
                                max_len: 0,
                                split_on_word: true,
                                token_timestamps: true,
                                suppress_nst: config.suppressNonSpeech,
                                carry_initial_prompt: config.carryInitialPrompt && !config.prompt.isEmpty,
                                no_context: config.noContext,
                                no_speech_thold: config.noSpeechThold,
                                entropy_thold: config.entropyThold,
                                logprob_thold: config.logprobThold,
                                language: langC,
                                initial_prompt: promptC,
                                vad_model_path: vadC,
                                vad_threshold: 0.50,
                                vad_min_speech_ms: 250,
                                vad_min_silence_ms: 350,
                                vad_max_speech_s: 30.0,
                                vad_speech_pad_ms: 200,
                                audio_ctx: Int32(max(0, min(1500, config.audioContext)))
                            )

                            return samples.withUnsafeBufferPointer { sBuf in
                                strix_whisper_transcribe(
                                    ptr,
                                    sBuf.baseAddress,
                                    Int32(sBuf.count),
                                    &runCfg,
                                    onSegment != nil ? segCB : nil,
                                    progCB,
                                    abortCB,
                                    ud
                                )
                            }
                        }

                        if cancelFlag.isCancelled {
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        guard rc == 0 else {
                            let err = strix_whisper_last_error().map { String(cString: $0) } ?? ""
                            let detail = err.isEmpty ? L("음성 인식 추론 오류 (코드 \(rc))") : L("음성 인식 추론 오류 (\(rc)): \(err)")
                            cont.resume(throwing: TranscribeError.whisperFailed(detail))
                            return
                        }

                        let n = Int(strix_whisper_n_segments(ptr))
                        var segs: [RawSegment] = []
                        segs.reserveCapacity(n)
                        for i in 0..<n {
                            if let s = Self.extractSegment(ctx: ptr, index: Int32(i), windowStart: window.start) {
                                segs.append(s)
                            }
                        }
                        let langID = strix_whisper_lang_id(ptr)
                        let lang = (langID >= 0 ? strix_whisper_lang_str(langID).map { String(cString: $0) } : nil) ?? ""
                        onProgress(1.0)
                        cont.resume(returning: (segs, lang))
                    }
                }
            } onCancel: {
                cancelFlag.isCancelled = true
            }
            await releaseGate(ctx)
            return output
        } catch {
            await releaseGate(acquiredCtx)
            throw error
        }
    }

    private static func extractSegmentTextOnly(ctx: UnsafeMutableRawPointer, index: Int32, windowStart: Double) -> RawSegment? {
        let t0 = windowStart + Double(strix_whisper_segment_t0(ctx, index)) / 100.0
        let t1 = windowStart + Double(strix_whisper_segment_t1(ctx, index)) / 100.0
        let text = strix_whisper_segment_text(ctx, index).map { String(cString: $0) } ?? ""
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return RawSegment(start: t0, end: max(t0, t1), text: cleaned, tokens: [], avgProb: 1.0, noSpeechProb: 0.0)
    }

    private static func extractSegment(ctx: UnsafeMutableRawPointer, index: Int32, windowStart: Double) -> RawSegment? {
        let t0 = windowStart + Double(strix_whisper_segment_t0(ctx, index)) / 100.0
        let t1 = windowStart + Double(strix_whisper_segment_t1(ctx, index)) / 100.0
        let text = strix_whisper_segment_text(ctx, index).map { String(cString: $0) } ?? ""
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let nsp = Double(strix_whisper_segment_no_speech_prob(ctx, index))
        let nTok = Int(strix_whisper_segment_n_tokens(ctx, index))
        var tokens: [WordToken] = []
        var probSum = 0.0
        var probCount = 0
        for k in 0..<nTok {
            let tokIdx = Int32(k)
            if strix_whisper_token_is_special(ctx, index, tokIdx) { continue }
            let raw = strix_whisper_token_text(ctx, index, tokIdx).map { String(cString: $0) } ?? ""
            if raw.isEmpty || raw.hasPrefix("[_") { continue }
            let p = Double(strix_whisper_token_p(ctx, index, tokIdx))
            let a = windowStart + Double(strix_whisper_token_t0(ctx, index, tokIdx)) / 100.0
            let b = windowStart + Double(strix_whisper_token_t1(ctx, index, tokIdx)) / 100.0
            tokens.append(WordToken(text: raw, start: a, end: max(a, b), prob: p))
            probSum += p
            probCount += 1
        }
        let avgP = probCount > 0 ? (probSum / Double(probCount)) : 1.0
        return RawSegment(start: t0, end: max(t0, t1), text: cleaned, tokens: tokens, avgProb: avgP, noSpeechProb: nsp)
    }
}

// MARK: - Primary Backend: In-Process libwhisper

struct LibWhisperBackend: WhisperBackend {
    let useGPU: Bool
    let gpuDeviceIndex: Int
    let allowCPUFallback: Bool
    let session: WhisperSession

    init(useGPU: Bool, gpuDeviceIndex: Int = -1, allowCPUFallback: Bool = false, session: WhisperSession = .shared) {
        self.useGPU = useGPU
        self.gpuDeviceIndex = gpuDeviceIndex
        self.allowCPUFallback = allowCPUFallback
        self.session = session
    }

    var kind: WhisperBackendKind { useGPU ? .libwhisperMetal : .libwhisperCPU }
    private var resolvedDevice: Int32 { gpuDeviceIndex >= 0 ? Int32(gpuDeviceIndex) : 0 }

    func detectLanguage(
        audio: MappedAudio,
        start: Double,
        end: Double,
        model: WhisperModel,
        threads: Int,
        priority: WhisperExecutionPriority,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?
    ) async throws -> [String: Float] {
        let samples = audio.readFloatSamples(start: start, end: end)
        guard !samples.isEmpty else { return [:] }
        return try await session.detectLanguage(
            samples: samples,
            modelPath: model.url.path,
            useGPU: useGPU,
            gpuDevice: resolvedDevice,
            allowCPUFallback: allowCPUFallback,
            threads: threads
        )
    }

    func transcribe(
        window: SpeechWindow,
        audio: MappedAudio,
        model: WhisperModel,
        config: DecodeConfig,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?,
        onSegment: (@Sendable (RawSegment) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (segments: [RawSegment], language: String) {
        let samples = audio.readFloatSamples(start: window.start, end: window.end)
        return try await transcribeSamples(
            samples: samples,
            window: window,
            model: model,
            config: config,
            onSegment: onSegment,
            onProgress: onProgress
        )
    }

    /// Direct in-memory Float32 transcription (used for vDSP-enhanced 2nd-pass beam re-decoding with zero disk I/O).
    func transcribeSamples(
        samples: [Float],
        window: SpeechWindow,
        model: WhisperModel,
        config: DecodeConfig,
        onSegment: (@Sendable (RawSegment) -> Void)? = nil,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> (segments: [RawSegment], language: String) {
        guard !samples.isEmpty else { return ([], "") }
        do {
            return try await session.transcribe(
                window: window,
                samples: samples,
                modelPath: model.url.path,
                useGPU: useGPU,
                gpuDevice: resolvedDevice,
                allowCPUFallback: allowCPUFallback,
                config: config,
                onSegment: onSegment,
                onProgress: onProgress
            )
        } catch {
            if useGPU && allowCPUFallback && !(error is CancellationError) {
                return try await session.transcribe(
                    window: window,
                    samples: samples,
                    modelPath: model.url.path,
                    useGPU: false,
                    gpuDevice: 0,
                    allowCPUFallback: false,
                    config: config,
                    onSegment: onSegment,
                    onProgress: onProgress
                )
            }
            throw error
        }
    }
}

// MARK: - Fallback Backend: whisper-cli Subprocess

private actor CLIHelpCache {
    static let shared = CLIHelpCache()
    private var entries: [String: String] = [:]

    func help(for executable: String) async -> String {
        if let cached = entries[executable] { return cached }
        let r = try? await runProcess(executable, ["-h"])
        let h = (r?.stderr ?? "") + (r?.stdout ?? "")
        entries[executable] = h
        return h
    }
}

final class WhisperCLIBackend: WhisperBackend, @unchecked Sendable {
    let executable: String
    let usesMetal: Bool
    var kind: WhisperBackendKind { usesMetal ? .cliMetal : .cliCPU }

    init(executable: String, usesMetal: Bool) {
        self.executable = executable
        self.usesMetal = usesMetal
    }

    private func helpText() async -> String {
        await CLIHelpCache.shared.help(for: executable)
    }

    func detectLanguage(
        audio: MappedAudio,
        start: Double,
        end: Double,
        model: WhisperModel,
        threads: Int,
        priority: WhisperExecutionPriority,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?
    ) async throws -> [String: Float] {
        let wav = workDir.appendingPathComponent("langid-\(UUID().uuidString).wav")
        try audio.writeWavSlice(start: start, end: end, to: wav)
        defer { try? FileManager.default.removeItem(at: wav) }

        let args = ["-m", model.url.path, "-f", wav.path, "-l", "auto", "-dl", "-t", "\(max(1, threads))"]
        let res = try await runProcess(executable, args, lowPriority: priority.isLowPriority, onStart: onPID)
        let text = res.stderr + "\n" + res.stdout
        // Parse "auto-detected language: ja (p = 0.987654)"
        if let regex = try? NSRegularExpression(pattern: #"auto-detected language:\s*([a-z]{2,3})(?:\s*\(p\s*=\s*([0-9.]+)\))?"#) {
            let ns = text as NSString
            if let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                let code = ns.substring(with: m.range(at: 1))
                let prob: Float = m.range(at: 2).location != NSNotFound ? (Float(ns.substring(with: m.range(at: 2))) ?? 0.9) : 0.9
                return [code: prob]
            }
        }
        return [:]
    }

    func transcribe(
        window: SpeechWindow,
        audio: MappedAudio,
        model: WhisperModel,
        config: DecodeConfig,
        workDir: URL,
        onPID: (@Sendable (Int32) -> Void)?,
        onSegment: (@Sendable (RawSegment) -> Void)?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (segments: [RawSegment], language: String) {
        let help = await helpText()
        let wav = workDir.appendingPathComponent("win-\(window.index).wav")
        let outBase = workDir.appendingPathComponent("win-\(window.index).raw").path
        let rawJSON = URL(fileURLWithPath: outBase + ".json")

        try audio.writeWavSlice(start: window.start, end: window.end, to: wav)
        defer {
            try? FileManager.default.removeItem(at: wav)
            try? FileManager.default.removeItem(at: rawJSON)
        }

        var args = [
            "-m", model.url.path,
            "-f", wav.path,
            "-t", "\(max(1, config.threads))",
            "-l", config.language,
            "-ojf", "-of", outBase,
            "-pp",
            "-mc", "\(config.noContext ? 0 : config.maxContext)",
        ]
        if config.audioContext > 0, help.contains("--audio-ctx") { args += ["-ac", "\(min(1500, config.audioContext))"] }
        args += [
            "-nth", String(format: "%.2f", config.noSpeechThold),
            "-et", String(format: "%.2f", config.entropyThold),
            "-lpt", String(format: "%.2f", config.logprobThold),
        ]
        if config.beam > 1 {
            args += ["-bs", "\(config.beam)", "-bo", "\(config.beam)"]
        } else {
            args += ["-bs", "1", "-bo", "1"]
        }
        // The bundled whisper-cli is built with Metal and uses the GPU unless told not to. CPU mode must
        // stay on the CPU: on Intel Macs with AMD graphics each launch otherwise spends seconds setting up Metal.
        if !usesMetal, help.contains("--no-gpu") { args.append("--no-gpu") }
        if config.suppressNonSpeech {
            if help.contains("--suppress-nst") { args.append("--suppress-nst") }
            else if help.contains("--suppress-non-speech") { args.append("--suppress-non-speech") }
        }
        if !config.prompt.isEmpty {
            args += ["--prompt", config.prompt]
            if config.carryInitialPrompt && help.contains("--carry-initial-prompt") {
                args.append("--carry-initial-prompt")
            }
        }
        if let vadPath = config.vadModelPath, !vadPath.isEmpty, help.contains("--vad") {
            args += ["--vad", "-vm", vadPath, "-vt", "0.50", "-vspd", "250", "-vsd", "350", "-vp", "200"]
        }

        let res = try await runProcess(executable, args, lowPriority: config.priority.isLowPriority, onStart: onPID) { line in
            guard let r = line.range(of: #"progress\s*=\s*(\d+)%"#, options: .regularExpression) else { return }
            let pct = Double(line[r].filter(\.isNumber)) ?? 0
            onProgress(min(1.0, max(0.0, pct / 100.0)))
        }
        try Task.checkCancellation()
        guard res.status == 0 else {
            throw TranscribeError.whisperFailed(String((res.stderr.isEmpty ? res.stdout : res.stderr).suffix(400)))
        }

        let parsed = Self.parseFullJSON(url: rawJSON, windowStart: window.start)
        if let onSegment {
            for s in parsed.segments { onSegment(s) }
        }
        onProgress(1.0)
        return parsed
    }

    static func parseFullJSON(url: URL, windowStart: Double) -> (segments: [RawSegment], language: String) {
        guard let raw = try? Data(contentsOf: url) else { return ([], "") }
        // Sanitize split UTF-8 byte tokens that whisper.cpp may emit in JSON token arrays.
        let sanitized = Data(String(decoding: raw, as: UTF8.self).utf8)
        guard let obj = try? JSONSerialization.jsonObject(with: sanitized) as? [String: Any],
              let list = obj["transcription"] as? [[String: Any]] else {
            return ([], "")
        }
        let lang = ((obj["result"] as? [String: Any])?["language"] as? String) ?? ""
        var out: [RawSegment] = []
        out.reserveCapacity(list.count)

        for item in list {
            guard let off = item["offsets"] as? [String: Any],
                  let fromMs = (off["from"] as? NSNumber)?.doubleValue,
                  let toMs = (off["to"] as? NSNumber)?.doubleValue else { continue }
            let text = ((item["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let segStart = windowStart + fromMs / 1000.0
            let segEnd = windowStart + toMs / 1000.0
            let nsp = (item["no_speech_prob"] as? NSNumber)?.doubleValue ?? 0.0

            var tokens: [WordToken] = []
            var probSum = 0.0
            var probCount = 0
            if let toks = item["tokens"] as? [[String: Any]] {
                for tk in toks {
                    let tText = (tk["text"] as? String) ?? ""
                    if tText.isEmpty || tText.hasPrefix("[_") { continue }
                    let p = (tk["p"] as? NSNumber)?.doubleValue ?? 1.0
                    let tOff = tk["offsets"] as? [String: Any]
                    let tf = ((tOff?["from"] as? NSNumber)?.doubleValue ?? fromMs) / 1000.0
                    let tt = ((tOff?["to"] as? NSNumber)?.doubleValue ?? toMs) / 1000.0
                    tokens.append(WordToken(text: tText, start: windowStart + tf, end: windowStart + max(tf, tt), prob: p))
                    probSum += p
                    probCount += 1
                }
            }
            let avgP = probCount > 0 ? (probSum / Double(probCount)) : 1.0
            out.append(RawSegment(start: segStart, end: max(segStart, segEnd), text: text, tokens: tokens, avgProb: avgP, noSpeechProb: nsp))
        }
        return (out, lang)
    }
}

// MARK: - Backend Resolver

enum WhisperBackendFactory {
    static var isGPUAvailable: Bool {
        Tools.libwhisper != nil || Tools.whisperGPU != nil
    }

    static func availableMetalDevices() -> [MetalGPUDeviceInfo] {
        let devices = MTLCopyAllDevices()
        return devices.enumerated().map { idx, dev in
            MetalGPUDeviceInfo(
                index: idx,
                name: dev.name,
                isLowPower: dev.isLowPower,
                vramBytes: dev.recommendedMaxWorkingSetSize
            )
        }
    }

    static func resolve(
        gpuMode: WhisperGPUMode,
        gpuDeviceIndex: Int = -1,
        useResidentEngine: Bool = true
    ) throws -> WhisperBackend {
        let hasLib = useResidentEngine && (Tools.libwhisper != nil)
        let cliCPU = Tools.whisper
        let cliMetal = Tools.whisperGPU

        if gpuMode.usesGPU {
            if hasLib {
                return LibWhisperBackend(
                    useGPU: true,
                    gpuDeviceIndex: gpuDeviceIndex,
                    allowCPUFallback: gpuMode.allowsCPUFallback
                )
            }
            if let cliMetal { return WhisperCLIBackend(executable: cliMetal, usesMetal: true) }
            if let cliCPU { return WhisperCLIBackend(executable: cliCPU, usesMetal: false) }
            throw TranscribeError.noWhisper
        } else {
            // Default: strictly CPU (never engages discrete GPU unless opted in).
            if hasLib { return LibWhisperBackend(useGPU: false) }
            if let cliCPU { return WhisperCLIBackend(executable: cliCPU, usesMetal: false) }
            throw TranscribeError.noWhisper
        }
    }

    static func resolve(useGPU: Bool, useResidentEngine: Bool = true) throws -> WhisperBackend {
        try resolve(gpuMode: useGPU ? .assisted : .cpuOnly, gpuDeviceIndex: -1, useResidentEngine: useResidentEngine)
    }

    static func activeSummary(
        gpuMode: WhisperGPUMode,
        gpuDeviceIndex: Int = -1,
        useResidentEngine: Bool = true
    ) -> String {
        let gpuLabel: String = {
            guard gpuMode.usesGPU else { return L("CPU 주력") }
            let devices = availableMetalDevices()
            let devName: String
            if gpuDeviceIndex >= 0, gpuDeviceIndex < devices.count {
                devName = devices[gpuDeviceIndex].name
            } else {
                devName = "Metal GPU"
            }
            return gpuMode == .assisted ? L("보조 GPU 가속 (\(devName)·자동 폴백)") : L("전체 GPU 가속 (\(devName))")
        }()

        if useResidentEngine, Tools.libwhisper != nil {
            return L("내장 엔진 · \(gpuLabel)")
        }
        if gpuMode.usesGPU, Tools.whisperGPU != nil {
            return L("외부 엔진 · \(gpuLabel)")
        }
        if Tools.whisper != nil {
            return L("외부 엔진 · CPU")
        }
        return L("없음")
    }

    static func activeSummary(useGPU: Bool = false, useResidentEngine: Bool = true) -> String {
        activeSummary(gpuMode: useGPU ? .assisted : .cpuOnly, gpuDeviceIndex: -1, useResidentEngine: useResidentEngine)
    }
}
