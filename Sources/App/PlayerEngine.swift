import Foundation
import AppKit
import AVFoundation
import OpenGL.GL3

struct PlayerState {
    var position: Double = 0
    var duration: Double = 0
    var paused = true
    var eof = false
}

struct TrackInfo: Identifiable, Hashable {
    var id: Int
    var type: String   // audio | sub | video
    var title: String
    var lang: String
    var codec: String
    var selected: Bool
    var label: String {
        let parts = [title, lang.isEmpty ? nil : languageName(lang), codec.isEmpty ? nil : codec.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? L("트랙 \(id)") : parts.joined(separator: " · ")
    }
}

protocol PlayerEngine: AnyObject {
    var view: NSView { get }
    var name: String { get }
    var onUpdate: ((PlayerState) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    var onTracksChanged: (() -> Void)? { get set }
    func load(_ url: URL, start: Double)
    func setPaused(_ p: Bool)
    func seek(_ t: Double, exact: Bool)
    func setRate(_ r: Double)
    func setVolume(_ v: Double)
    func setMuted(_ m: Bool)
    func tracks() -> [TrackInfo]
    func selectTrack(type: String, id: Int?)
    func stepFrame(forward: Bool)
    func destroy()
    /// 성능 측정 보고서용: 실제로 쓰는 디코딩 방식 등
    var diagnostics: String { get }
}

extension PlayerEngine {
    var diagnostics: String { name }
}

enum PlayerFactory {
    static var mpvAvailable: Bool {
        var p = UserDefaults.standard.string(forKey: "libmpvPath") ?? ""
        if p.isEmpty, CodecPack.isInstalled { p = CodecPack.libmpvPath }
        return strix_mpv_load(p.isEmpty ? nil : p)
    }
    static var mpvPath: String? { strix_mpv_loaded_path().map { String(cString: $0) } }

    static func make() -> PlayerEngine {
        let d = UserDefaults.standard
        let useMPV = d.object(forKey: "addonUseMPV") == nil ? true : d.bool(forKey: "addonUseMPV")
        if useMPV, mpvAvailable, let e = MPVEngine() { return e }
        return AVEngine()
    }
}

// MARK: - libmpv engine

final class MPVEngine: PlayerEngine {
    private var handle: UnsafeMutableRawPointer?
    private let glView: MPVGLView
    var view: NSView { glView }
    let name = "mpv"
    var onUpdate: ((PlayerState) -> Void)?
    var onFailure: ((String) -> Void)?
    var onTracksChanged: (() -> Void)?
    private var state = PlayerState()

    init?() {
        guard let h = strix_mpv_create() else { return nil }
        let highMem = Tools.physicalMemoryGB >= 24
        let opts: [(String, String)] = [
            ("vo", "libmpv"),
            ("hwdec", "auto-safe"),           // Hardware VideoToolbox decoding (H.264/HEVC/ProRes)
            ("keep-open", "yes"),
            ("idle", "yes"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("osc", "no"),
            ("terminal", "no"),
            ("sub-auto", "no"),               // Strix draws its own (editable, bilingual) subtitles
            ("sid", "no"),
            ("video-timing-offset", "0"),
            ("audio-client-name", "Strix"),
            ("demuxer-max-bytes", highMem ? "128MiB" : "64MiB"),
            ("demuxer-max-back-bytes", highMem ? "64MiB" : "32MiB"),
            ("hr-seek", "yes"),
            ("hr-seek-framedrop", "yes"),
        ]
        for (k, v) in opts { _ = strix_mpv_set_option(h, k, v) }
        guard strix_mpv_initialize(h) >= 0, let gl = MPVGLView(handle: h) else {
            strix_mpv_destroy(h)
            return nil
        }
        handle = h
        glView = gl
        _ = strix_mpv_observe(h, 1, "time-pos", Int32(STRIX_MPV_FORMAT_DOUBLE))
        _ = strix_mpv_observe(h, 2, "duration", Int32(STRIX_MPV_FORMAT_DOUBLE))
        _ = strix_mpv_observe(h, 3, "pause", Int32(STRIX_MPV_FORMAT_FLAG))
        _ = strix_mpv_observe(h, 4, "eof-reached", Int32(STRIX_MPV_FORMAT_FLAG))
        _ = strix_mpv_observe(h, 5, "track-list/count", Int32(STRIX_MPV_FORMAT_INT64))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        strix_mpv_set_wakeup(h, { ctx in
            guard let ctx else { return }
            let engine = Unmanaged<MPVEngine>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { engine.drain() }
        }, ctx)
    }

    private func drain() {
        guard let h = handle else { return }
        var ev = strix_mpv_event()
        while strix_mpv_wait_event(h, 0, &ev) != STRIX_MPV_EVENT_NONE {
            switch Int(ev.event_id) {
            case Int(STRIX_MPV_EVENT_PROPERTY_CHANGE):
                guard let n = ev.prop_name.map({ String(cString: $0) }) else { continue }
                switch n {
                case "time-pos": if ev.prop_format == STRIX_MPV_FORMAT_DOUBLE { state.position = ev.dval }
                case "duration": if ev.prop_format == STRIX_MPV_FORMAT_DOUBLE { state.duration = ev.dval }
                case "pause": state.paused = ev.flag != 0
                case "eof-reached": state.eof = ev.flag != 0
                case "track-list/count": onTracksChanged?()
                default: break
                }
                onUpdate?(state)
            case Int(STRIX_MPV_EVENT_END_FILE):
                if ev.error < 0 { onFailure?(L("mpv 재생 오류 (\(ev.error))")) }
            case Int(STRIX_MPV_EVENT_FILE_LOADED):
                onTracksChanged?()
            case Int(STRIX_MPV_EVENT_SHUTDOWN):
                return
            default: break
            }
            if handle == nil { return }
        }
    }

    private func command(_ args: [String]) {
        guard let h = handle else { return }
        let cStrings = args.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var ptrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
        ptrs.append(nil)
        ptrs.withUnsafeMutableBufferPointer { _ = strix_mpv_command(h, $0.baseAddress) }
    }

    private func set(_ name: String, _ value: String) {
        guard let h = handle else { return }
        _ = strix_mpv_set_property_string(h, name, value)
    }

    private func get(_ name: String) -> String? {
        guard let h = handle, let p = strix_mpv_get_string(h, name) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    var diagnostics: String {
        let hw = get("hwdec-current").flatMap { $0.isEmpty || $0 == "no" ? nil : $0 } ?? L("소프트웨어(CPU)")
        return L("mpv · \(get("video-codec") ?? get("video-format") ?? "?") · \(get("width") ?? "?")x\(get("height") ?? "?") · 디코딩 \(hw)")
    }

    func load(_ url: URL, start: Double) {
        set("start", start > 1 ? String(format: "%.2f", start) : "none")
        command(["loadfile", url.path])
        set("pause", "no")
    }
    func setPaused(_ p: Bool) { set("pause", p ? "yes" : "no") }
    func seek(_ t: Double, exact: Bool) { command(["seek", String(format: "%.3f", max(0, t)), exact ? "absolute+exact" : "absolute+keyframes"]) }
    func setRate(_ r: Double) { set("speed", String(format: "%.2f", r)) }
    func setVolume(_ v: Double) { set("volume", String(format: "%.0f", v)) }
    func setMuted(_ m: Bool) { set("mute", m ? "yes" : "no") }
    func stepFrame(forward: Bool) { command([forward ? "frame-step" : "frame-back-step"]) }

    func tracks() -> [TrackInfo] {
        let n = Int(get("track-list/count") ?? "0") ?? 0
        return (0..<n).compactMap { i in
            guard let type = get("track-list/\(i)/type"), let id = Int(get("track-list/\(i)/id") ?? "") else { return nil }
            return TrackInfo(id: id, type: type, title: get("track-list/\(i)/title") ?? "", lang: get("track-list/\(i)/lang") ?? "",
                             codec: get("track-list/\(i)/codec") ?? "", selected: get("track-list/\(i)/selected") == "yes")
        }
    }

    func selectTrack(type: String, id: Int?) {
        set(type == "audio" ? "aid" : "sid", id.map(String.init) ?? "no")
        onTracksChanged?()
    }

    func destroy() {
        guard let h = handle else { return }
        glView.teardown()
        strix_mpv_set_wakeup(h, nil, nil)
        handle = nil
        strix_mpv_destroy(h)
    }

    deinit { destroy() }
}

/// OpenGL surface that libmpv renders into. Offline renderers are allowed so the
/// 2019 MBP can stay on the Intel iGPU instead of forcing the Radeon on (battery/heat).
final class MPVGLView: NSOpenGLView {
    private var rc: UnsafeMutableRawPointer?

    init?(handle: UnsafeMutableRawPointer) {
        let attrs: [NSOpenGLPixelFormatAttribute] = [
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAOpenGLProfile), NSOpenGLPixelFormatAttribute(NSOpenGLProfileVersion3_2Core),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAccelerated),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAllowOfflineRenderers),
            0,
        ]
        guard let pf = NSOpenGLPixelFormat(attributes: attrs) else { return nil }
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 360), pixelFormat: pf)
        wantsBestResolutionOpenGLSurface = true
        guard let ctx = openGLContext else { return nil }
        ctx.makeCurrentContext()
        var swap: GLint = 1
        ctx.setValues(&swap, for: .swapInterval)
        rc = strix_mpv_render_create_gl(handle)
        guard let rc else { return nil }
        let me = Unmanaged.passUnretained(self).toOpaque()
        strix_mpv_render_set_update(rc, { ctx in
            guard let ctx else { return }
            let view = Unmanaged<MPVGLView>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { view.needsDisplay = true }
        }, me)
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func reshape() {
        super.reshape()
        openGLContext?.update()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = openGLContext else { return }
        ctx.makeCurrentContext()
        guard let rc else {
            glClearColor(0, 0, 0, 1); glClear(GLbitfield(GL_COLOR_BUFFER_BIT)); ctx.flushBuffer(); return
        }
        let size = convertToBacking(bounds).size
        _ = strix_mpv_render_update(rc)
        _ = strix_mpv_render_gl(rc, Int32(size.width), Int32(size.height))
        ctx.flushBuffer()
        strix_mpv_render_report_swap(rc)
    }

    func teardown() {
        guard let r = rc else { return }
        openGLContext?.makeCurrentContext()
        strix_mpv_render_set_update(r, nil, nil)
        strix_mpv_render_free(r)
        rc = nil
    }
}

// MARK: - AVFoundation engine (fallback when libmpv is not installed)

final class AVLayerView: NSView {
    let playerLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AVEngine: PlayerEngine {
    let player = AVPlayer()
    private let layerView = AVLayerView()
    var view: NSView { layerView }
    let name = "AVFoundation"
    var onUpdate: ((PlayerState) -> Void)?
    var onFailure: ((String) -> Void)?
    var onTracksChanged: (() -> Void)?
    private var timeObserver: Any?
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var endObs: NSObjectProtocol?
    private var desiredRate: Float = 1
    private var eof = false
    private var audioGroup: AVMediaSelectionGroup?

    init() {
        layerView.playerLayer.player = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
            self?.emit()
        }
        rateObs = player.observe(\.rate) { [weak self] _, _ in DispatchQueue.main.async { self?.emit() } }
    }

    private func emit() {
        let d = player.currentItem?.duration.seconds ?? 0
        onUpdate?(PlayerState(position: player.currentTime().seconds, duration: d.isFinite ? d : 0, paused: player.rate == 0, eof: eof))
    }

    private func loadAudioGroup(for item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            guard let self, self.player.currentItem === item else { return }
            self.audioGroup = group
            self.onTracksChanged?()
        }
    }

    func load(_ url: URL, start: Double) {
        audioGroup = nil
        let item = AVPlayerItem(url: url)
        statusObs = item.observe(\.status) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if item.status == .failed {
                    self.onFailure?(item.error?.localizedDescription ?? L("재생할 수 없는 형식"))
                } else if item.status == .readyToPlay {
                    if start > 1 { self.player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
                    self.player.playImmediately(atRate: self.desiredRate)
                    self.loadAudioGroup(for: item)
                }
            }
        }
        if let e = endObs { NotificationCenter.default.removeObserver(e) }
        endObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.eof = true; self?.emit()
        }
        player.replaceCurrentItem(with: item)
    }

    func setPaused(_ p: Bool) {
        if p { player.pause() } else {
            if eof { eof = false; player.seek(to: .zero) }
            player.playImmediately(atRate: desiredRate)
        }
    }
    func seek(_ t: Double, exact: Bool) {
        eof = false
        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
    }
    func setRate(_ r: Double) { desiredRate = Float(r); if player.rate != 0 { player.rate = desiredRate } }
    func setVolume(_ v: Double) { player.volume = Float(v / 100) }
    func setMuted(_ m: Bool) { player.isMuted = m }
    func stepFrame(forward: Bool) { player.pause(); player.currentItem?.step(byCount: forward ? 1 : -1) }

    func tracks() -> [TrackInfo] {
        guard let item = player.currentItem, let group = audioGroup else { return [] }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        return group.options.enumerated().map { i, o in
            TrackInfo(id: i, type: "audio", title: o.displayName, lang: o.extendedLanguageTag ?? "", codec: "", selected: o == selected)
        }
    }

    func selectTrack(type: String, id: Int?) {
        guard type == "audio", let id, let item = player.currentItem,
              let group = audioGroup, id < group.options.count else { return }
        item.select(group.options[id], in: group)
        onTracksChanged?()
    }

    func destroy() {
        player.pause()
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let e = endObs { NotificationCenter.default.removeObserver(e); endObs = nil }
        statusObs = nil; rateObs = nil
        audioGroup = nil
        player.replaceCurrentItem(with: nil)
    }
}
