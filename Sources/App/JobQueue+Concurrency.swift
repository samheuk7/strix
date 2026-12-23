import Foundation
import AppKit
import Combine

// 동시 자막 생성 개수와 작업마다 쓸 CPU 스레드 (메모리·발열·사양에 따라 조절)

extension JobQueue {
    // MARK: 동시 자막 생성 개수 (유연 조절)

    /// 동시 개수 설정이 바뀌었을 때 바로 반영합니다 (늘었으면 대기 중인 작업을 더 시작).
    func refreshConcurrency() {
        pump()
    }

    /// 사양에 맞춘 자동 상한. 실제로 두 번째 작업부터는 `hasHeadroomForExtraWhisperJob()`로 그때그때 여유를 확인합니다.
    nonisolated static func autoWhisperConcurrency(profile: HardwareProfile) -> Int {
        let cores = Tools.physicalCPUCount
        let ramGB = Tools.physicalMemoryGB
        switch profile {
        case .low:
            return 1
        case .standard:
            return (cores >= 6 && ramGB >= 16) ? 2 : 1
        case .high:
            return (cores >= 10 && ramGB >= 32) ? 3 : 2
        }
    }

    /// 자막 생성을 여러 개 동시에 돌릴 때, 작업마다 CPU 스레드를 나눠 줌 (CPU로 인식할 때만).
    /// 각 작업이 설정한 스레드를 다 쓰면 물리 코어보다 스레드가 많아져 서로 느려짐.
    /// 측정(Intel i9 8코어): 7스레드 0.52배, 4스레드 0.47배 → 4스레드씩 둘이 한 작업 7스레드보다 거의 두 배 많이 처리.
    func threadsForParallelJobs(_ requested: Int) -> Int {
        guard !settings.whisperGPUMode.usesGPU else { return requested }
        let queuedTranscribes = jobs.filter { j in
            guard j.state == .queued else { return false }
            if case .transcribe = j.kind { return true }
            return false
        }.count
        let parallel = min(targetWhisperConcurrency(), max(1, whisperLanes.count) + queuedTranscribes)
        guard parallel > 1 else { return requested }
        return max(2, min(requested, Tools.physicalCPUCount / parallel))
    }

    /// 지금 허용할 최대 동시 자막 생성 수.
    func targetWhisperConcurrency() -> Int {
        var n = settings.whisperConcurrency > 0
            ? settings.whisperConcurrency
            : Self.autoWhisperConcurrency(profile: settings.hardwareProfile)
        // GPU 가속 중이면 그래픽 메모리 여유만큼만 (모델 컨텍스트마다 VRAM 사용)
        if settings.whisperGPUMode.usesGPU {
            n = min(n, WhisperSession.maxGPUContexts())
        }
        // 발열이 심하거나 저전력 모드면 하나씩만
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled {
            n = 1
        }
        return max(1, min(3, n))
    }

    /// 최대 개수를 줄인 이유 (줄이지 않았으면 nil)
    static func limitReason(settings: AppSettings, dualLane: Bool) -> String? {
        if !dualLane { return L("저사양 프로파일: 작업을 하나씩 차례로 처리") }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return L("Mac 발열이 높아 1개로 제한") }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return L("저전력 모드라 1개로 제한") }
        if settings.whisperGPUMode.usesGPU && WhisperSession.maxGPUContexts() < 2 { return L("그래픽 메모리 여유가 부족해 1개로 제한") }
        return nil
    }

    /// 지금 작업을 하나 더 시작하면 안 되는 이유 (괜찮으면 nil)
    nonisolated static func headroomBlocker() -> String? {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return L("Mac 발열이 높아 추가 작업 대기 중") }
        let avail = availableMemoryBytes()
        if avail < 3 * 1_073_741_824 {
            let gb = Double(avail) / 1_073_741_824
            return String(format: L("여유 메모리 %.1fGB — 3GB 이상 확보되면 추가 작업 시작"), gb)
        }
        return nil
    }

    /// 작업을 하나 더 시작해도 되는지: 사용 가능한 메모리가 충분하고 발열이 높지 않을 때만.
    nonisolated static func hasHeadroomForExtraWhisperJob() -> Bool {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return false }
        return availableMemoryBytes() >= 3 * 1_073_741_824   // 모델 하나 + 오디오 버퍼 여유 (약 3GB)
    }

    /// 바로 쓸 수 있는 메모리 추정치 (여유 + 비활성 + 정리 가능 페이지).
    nonisolated static func availableMemoryBytes() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let page = UInt64(vm_kernel_page_size)
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
        return pages * page
    }
}
