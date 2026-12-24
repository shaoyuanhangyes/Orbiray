import Darwin
#if os(macOS)
import AppKit
#endif
import Foundation
import QuartzCore

// MARK: - C ABI Mirror for libmpv (verified against LibmpvDynamic client.h)

private struct MPVEventRaw {
    var eventId: Int32
    var error: Int32
    var replyUserdata: UInt64
    var data: UnsafeMutableRawPointer?
}

private enum MPVFormat: Int32 {
    case none = 0
    case string = 1
    case flag = 3
    case int64 = 4
    case double = 5
}

private struct MPVEventStartFileRaw {
    var playlistEntryId: Int64
}

private struct MPVEventEndFileRaw {
    var reason: Int32
    var error: Int32
    var playlistEntryId: Int64
    var playlistInsertId: Int64
    var playlistInsertNumEntries: Int32
}

private enum MPVEventID: Int32 {
    case none = 0
    case shutdown = 1
    case commandReply = 5
    case startFile = 6
    case endFile = 7
    case fileLoaded = 8
    case videoReconfig = 17
    case seek = 20
    case playbackRestart = 21
    case propertyChange = 22
}

private final class LibMPVDynamicSymbols: @unchecked Sendable {
    typealias FnClientApiVersion = @convention(c) () -> UInt64
    typealias FnCreate = @convention(c) () -> OpaquePointer?
    typealias FnInitialize = @convention(c) (OpaquePointer?) -> Int32
    typealias FnTerminateDestroy = @convention(c) (OpaquePointer?) -> Void
    typealias FnSetOptionString = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnSetPropertyString = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnSetProperty = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32, UnsafeMutableRawPointer?) -> Int32
    typealias FnGetPropertyString = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias FnGetProperty = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32, UnsafeMutableRawPointer?) -> Int32
    typealias FnFree = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias FnCommand = @convention(c) (OpaquePointer?, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
    typealias FnWaitEvent = @convention(c) (OpaquePointer?, Double) -> UnsafeRawPointer?
    typealias FnErrorString = @convention(c) (Int32) -> UnsafePointer<CChar>?

    let dylibPath: String
    private let handle: UnsafeMutableRawPointer

    let clientApiVersion: FnClientApiVersion
    let create: FnCreate
    let initialize: FnInitialize
    let terminateDestroy: FnTerminateDestroy
    let setOptionString: FnSetOptionString
    let setPropertyString: FnSetPropertyString
    let setProperty: FnSetProperty
    let getPropertyString: FnGetPropertyString
    let getProperty: FnGetProperty
    let free: FnFree
    typealias FnAsync = @convention(c) (OpaquePointer?, UInt64, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
    let commandAsync: FnAsync
    let command: FnCommand
    let waitEvent: FnWaitEvent
    let errorString: FnErrorString

    init?(candidatePaths: [String]) {
        var opened: (String, UnsafeMutableRawPointer)?
        for path in candidatePaths {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                opened = (path, h)
                break
            }
        }
        guard let (resolvedPath, h) = opened else { return nil }

        func load<T>(_ sym: String) -> T? {
            guard let raw = dlsym(h, sym) else { return nil }
            return unsafeBitCast(raw, to: T.self)
        }

        guard
            let fnApi: FnClientApiVersion = load("mpv_client_api_version"),
            let fnCreate: FnCreate = load("mpv_create"),
            let fnInit: FnInitialize = load("mpv_initialize"),
            let fnTerm: FnTerminateDestroy = load("mpv_terminate_destroy"),
            let fnSetOpt: FnSetOptionString = load("mpv_set_option_string"),
            let fnSetPropStr: FnSetPropertyString = load("mpv_set_property_string"),
            let fnSetProp: FnSetProperty = load("mpv_set_property"),
            let fnGetPropStr: FnGetPropertyString = load("mpv_get_property_string"),
            let fnGetProp: FnGetProperty = load("mpv_get_property"),
            let fnFree: FnFree = load("mpv_free"),
            let fnAsync: FnAsync = load("mpv_command_async"),
            let fnCmd: FnCommand = load("mpv_command"),
            let fnWait: FnWaitEvent = load("mpv_wait_event"),
            let fnErrStr: FnErrorString = load("mpv_error_string")
        else {
            dlclose(h)
            return nil
        }

        self.dylibPath = resolvedPath
        self.handle = h
        self.clientApiVersion = fnApi
        self.create = fnCreate
        self.initialize = fnInit
        self.terminateDestroy = fnTerm
        self.setOptionString = fnSetOpt
        self.setPropertyString = fnSetPropStr
        self.setProperty = fnSetProp
        self.getPropertyString = fnGetPropStr
        self.getProperty = fnGetProp
        self.free = fnFree
        self.commandAsync = fnAsync
        self.command = fnCmd
        self.waitEvent = fnWait
        self.errorString = fnErrStr
    }

    deinit {
        dlclose(handle)
    }

    func hasDecoder(_ name: String) -> Bool {
        typealias Lookup = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        guard let symbol = dlsym(handle, "avcodec_find_decoder_by_name") else { return false }
        return name.withCString { unsafeBitCast(symbol, to: Lookup.self)($0) != nil }
    }

    static func defaultCandidatePaths() -> [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["ORBIRAY_LIBMPV_DYLIB"], !env.isEmpty {
            paths.append(env)
        }
        if let fwDir = Bundle.main.privateFrameworksURL {
            #if os(macOS)
            paths.append(fwDir.appendingPathComponent("LibmpvDynamic.framework/Versions/A/LibmpvDynamic").path)
            #endif
            paths.append(fwDir.appendingPathComponent("LibmpvDynamic.framework/LibmpvDynamic").path)
        }
        #if os(macOS)
        let cwd = FileManager.default.currentDirectoryPath
        paths.append("\(cwd)/apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
        paths.append("\(cwd)/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
        // Resolve relative to source/executable parent directories in dev builds
        if let execURL = Bundle.main.executableURL {
            var cur = execURL.deletingLastPathComponent()
            for _ in 0..<6 {
                paths.append(cur.appendingPathComponent(".build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic").path)
                paths.append(cur.appendingPathComponent("apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic").path)
                paths.append(cur.appendingPathComponent("Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic").path)
                cur = cur.deletingLastPathComponent()
            }
        }
        #endif
        paths.append("@rpath/LibmpvDynamic.framework/LibmpvDynamic")
        return paths
    }
}

/// 真实 LGPL 动态库 `LibmpvDynamic.framework` 驱动：
/// 通过 `dlopen` 加载经 `verify_lgpl_xcframework.sh` 验证的 `MH_DYLIB`，零静态链接依赖。
@MainActor
public final class DynamicLibMPVDriver: MPVEngineDriver {
    public private(set) var loadedDylibPath: String?
    public private(set) var clientAPIVersion: UInt64 = 0
    public private(set) var lastLoadedVideoCodec: String?
    public private(set) var lastLoadedWidth: Int = 0
    public private(set) var lastLoadedHeight: Int = 0

    public var isDynamicLibraryAvailable: Bool { symbols != nil }
    public var supportsAVS2: Bool { symbols?.hasDecoder("avs2") == true || symbols?.hasDecoder("libdavs2") == true }
    public var unavailableReason: String? {
        symbols == nil
            ? "LGPL dynamic LibmpvDynamic.framework not found in search paths; run apple/Scripts/build_libmpv_dynamic_xcframework.sh."
            : nil
    }

    private let symbols: LibMPVDynamicSymbols?
    private var mpvHandle: OpaquePointer?
    private weak var attachedMetalLayer: CAMetalLayer?
    private var generation = 0
    public var presentedFrames: Int? { (attachedMetalLayer as? PlaybackMetalLayer)?.presented }
    private var blackCheck = BlackFrameCheck()
    private var suspectFrames = 0
    private var confirmAfter: TimeInterval = 0
    private var probeID: UInt64 = 0
    private var probePending = false
    private var lastProbe: TimeInterval = 0

    private func inspectFrame(_ event: MPVEventRaw) {
        guard probePending, event.replyUserdata == probeID else { return }
        probePending = false
        guard event.error >= 0, let data = event.data, let black = FrameProbe.black(data) else {
            blackCheck.interrupt()
            return
        }
        if !black && !blackCheck.awaitingSoftware {
            // A recycled Metal drawable can be blank. Back off only the expensive readback.
            confirmAfter = ProcessInfo.processInfo.systemUptime + 15
        }
        inspectBlack(black)
    }

    private func inspectBlack(_ black: Bool) {
        let check = blackCheck.sample(black: black)
        switch check {
        case .none: break
        case .trySoftware:
            var pending = blackCheck
            if setSoftwareDecoding(true) {
                pending.interrupt()
                blackCheck = pending
                decoderNotice = "连续黑帧，正在用软解复核"
            }
        case .restoreHardware:
            let suppressed = blackCheck
            if setSoftwareDecoding(false) { blackCheck = suppressed; record("软解仍为黑帧，恢复硬解") }
        case .keepSoftware:
            recovered = true
            decoderNotice = "硬解连续黑帧，已切换软解"
        }
    }

    public private(set) var tuning = PlaybackTuning()
    private var adaptiveBuffer = AdaptiveBufferController(initialMiB: 64, minMiB: 32, maxMiB: 256)
    private var lastBufferAdjustAt: Date = .distantPast
    private var isCurrentMediaRemote: Bool = false
    #if os(macOS)
    private let display = PlaybackDisplay()
    public private(set) var matchingRefresh = false
    public private(set) var refreshStatus = ""
    public func matchRefresh(_ enabled: Bool) {
        display.restore()
        matchingRefresh = enabled
        refreshStatus = ""
        guard enabled else { return }
        let screen = (attachedMetalLayer?.superlayer?.delegate as? NSView)?.window?.screen
        let fps = Double(queryStringProperty("container-fps") ?? "") ?? 0
        refreshStatus = display.match(screen, fps: fps)
    }
    #endif

    public func apply(_ next: PlaybackTuning) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        if !next.audioGraph.isEmpty, queryStringProperty("audio-spdif") == "ac3" { return false }
        if next.secondary >= 0 {
            guard queryStringProperty("sid") != String(next.secondary),
                  parseTrackList(ctx, sym: sym).1.contains(where: { $0.id == next.secondary }) else { return false }
        }
        var rollback: [(String, String)] = []
        for (old, new) in zip(tuning.properties, next.properties) where old.1 != new.1 {
            guard setProperty(ctx, sym: sym, key: new.0, value: new.1) >= 0 else {
                for (key, value) in rollback.reversed() { _ = setProperty(ctx, sym: sym, key: key, value: value) }
                return false
            }
            rollback.append(old)
        }
        tuning = next
        return true
    }

    public var codecName: String { queryStringProperty("video-format") ?? "" }
    public var decoderPreference: String {
        UserDefaults.standard.string(forKey: "Orbiray.decoder." + codecName) ?? "auto"
    }
    public private(set) var gpuLoad: Int?
    public var adaptiveFilters = true
    private var pressure = FilterPressure()
    public private(set) var diagnostics: [String] = []
    private func record(_ message: String) {
        let seconds = Int(max(0, min(lastObservedTimePos ?? 0, 9999999)))
        diagnostics.insert("\(seconds)s · \(codecName) · " + message, at: 0)
        if diagnostics.count > 40 { diagnostics.removeLast() }
    }
    public func rememberDecoder(_ preference: String) -> Bool {
        let codec = codecName
        guard !codec.isEmpty, ["auto", "software", "hardware"].contains(preference) else { return false }
        let pixels = queryStringProperty("video-dec-params/pixelformat") ?? ""
        let software = preference == "software" || (preference == "auto" && PlaybackPolicy.needsSoftware(codec: codec, format: pixels))
        guard setSoftwareDecoding(software) else { return false }
        UserDefaults.standard.set(preference, forKey: "Orbiray.decoder." + codec)
        record("偏好调整 · " + preference)
        return true
    }
    #if os(macOS)
    public func requestAC3(_ enabled: Bool) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        if enabled {
            guard tuning.audioGraph.isEmpty, queryStringProperty("audio-codec-name") == "ac3",
                  DigitalOutput.capabilities(device: queryStringProperty("audio-device") ?? "auto").ac3 else { return false }
        }
        guard setProperty(ctx, sym: sym, key: "audio-spdif", value: enabled ? "ac3" : "") >= 0 else { return false }
        record(enabled ? "请求 AC-3 直通" : "恢复 PCM 输出")
        return true
    }
    #endif

    private var health = DecoderHealth()
    private var previous: (time: Double, frames: Int?, drops: Int)?
    private var recovered = false
    private var checkedFormat = false
    public private(set) var renderFPS: Double?
    public private(set) var decoderNotice: String? { didSet { if let decoderNotice { record(decoderNotice) } } }

    public var outputDevices: [(id: String, title: String)] {
        let count = Int(queryStringProperty("audio-device-list/count") ?? "") ?? 0
        return (0..<max(0,count)).compactMap { index in
            let path = "audio-device-list/\(index)/"
            guard let id = queryStringProperty(path + "name") else { return nil }
            return (id, id == "auto" ? "系统默认" : queryStringProperty(path + "description") ?? id)
        }
    }

    public func selectAudio(device: String? = nil, channels: String? = nil) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        #if os(macOS)
        if queryStringProperty("audio-spdif") == "ac3", !requestAC3(false) { return false }
        #endif
        if let device {
            guard outputDevices.contains(where: { $0.id == device }) else { return false }
            return setProperty(ctx, sym: sym, key: "audio-device", value: device) >= 0
        }
        guard let channels, ["auto","stereo","5.1","7.1"].contains(channels) else { return false }
        return setProperty(ctx, sym: sym, key: "audio-channels", value: channels) >= 0
    }

    private func resetSampling() {
        probePending = false
        suspectFrames = 0
        confirmAfter = 0
        blackCheck.interrupt()
        lastProbe = ProcessInfo.processInfo.systemUptime
        previous = nil
        pressure = FilterPressure()
        health = DecoderHealth()
        renderFPS = nil
    }

    private func monitorVideo(playing: Bool) {
        guard playing else { resetSampling(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let previous, now - previous.time < 0.95 { return }
        let layer = attachedMetalLayer as? PlaybackMetalLayer
        let frames = presentedFrames
        let drops = ["decoder-frame-drop-count","frame-drop-count"].reduce(0) {
            $0 + (Int(queryStringProperty($1) ?? "") ?? 0)
        }
        let old = previous
        previous = (now, frames, drops)
        guard let old else { return }
        let elapsed = now - old.time
        let delta = frames.flatMap { current in old.frames.map { current - $0 } }
        renderFPS = delta.map { Double($0) / elapsed }

        var visible = layer != nil
        #if os(macOS)
        visible = (layer?.superlayer?.delegate as? NSView)?.window?.occlusionState.contains(.visible) == true
        #endif
        #if os(macOS)
        gpuLoad = GPUActivity.read()
        #endif
        if visible, adaptiveFilters, !blackCheck.awaitingSoftware,
           let next = pressure.reduce(tuning, utilization: gpuLoad, drops: drops - old.drops), apply(next) {
            record("自适应降级 · " + (!next.denoise && next.scaler != "bilinear" ? "降噪关闭" : "降低画面滤镜负载"))
            health = DecoderHealth()
            return
        }
        guard !recovered, let hw = queryStringProperty("hwdec-current"), hw != "no" || blackCheck.awaitingSoftware else { return }
        // Treat Metal samples as hints. Only video-only decoder frames may trigger a switch.
        if visible, !probePending, now >= confirmAfter {
            #if os(iOS)
            // Avoid periodic full-resolution GPU readbacks during healthy playback.
            var confirm = blackCheck.awaitingSoftware
            #else
            var confirm = blackCheck.awaitingSoftware || now - lastProbe >= 5
            #endif
            if !blackCheck.awaitingSoftware, let sample = layer?.observation,
               sample.time > lastProbe, now - sample.time < 2 {
                lastProbe = sample.time
                suspectFrames = sample.black ? suspectFrames + 1 : 0
                if !sample.black { _ = blackCheck.sample(black: false) }
                confirm = suspectFrames >= 3
            }
            if confirm, let sym = symbols, let ctx = mpvHandle {
                probeID &+= 1
                lastProbe = now
                probePending = runCommand(ctx, sym: sym, args: ["screenshot-raw", "video"], request: probeID) >= 0
            }
        }
        guard hw != "no" else { return }
        let fps = Double(queryStringProperty("container-fps") ?? "") ?? 0
        let speed = Double(queryStringProperty("speed") ?? "") ?? 1
        guard health.sample(eligible: visible && elapsed < 2 && fps > 0 && speed <= 1,
                            rendered: delta, dropped: drops - old.drops, expected: elapsed * fps * speed)
        else { return }
        let position = queryCurrentTime()
        if setSoftwareDecoding(true) {
            recovered = true
            decoderNotice = "持续停画或丢帧，已切换软解"
            if let position, queryStringProperty("seekable") == "yes" { seek(to: position, exact: true) }
        }
    }

    private func checkFormat() {
        guard !checkedFormat, let codec = queryStringProperty("video-format"),
              let pixels = queryStringProperty("video-dec-params/pixelformat") else { return }
        let format = queryStringProperty("video-dec-params/hw-pixelformat") ?? pixels
        checkedFormat = true
        if decoderPreference == "software" {
            guard queryStringProperty("hwdec") == "no" || setSoftwareDecoding(true) else {
                decoderNotice = "软解偏好未生效"
                return
            }
            decoderNotice = "已使用保存的软解偏好"
            return
        }
        if decoderPreference == "hardware" { decoderNotice = "优先硬解 · 不支持时自动回退"; return }
        if PlaybackPolicy.needsSoftware(codec: codec, format: format),
           queryStringProperty("hwdec-current") == "no" || setSoftwareDecoding(true) {
            decoderNotice = "\(codec) · \(format) 优先软解"
        }
    }

    private let headlessMode: Bool
    private var displaySupportsHDR = true
    private var hdrEnabled = true

    public func updateDisplayHDR(_ supported: Bool) {
        guard supported != displaySupportsHDR else { return }
        displaySupportsHDR = supported
        guard hdrEnabled, let ctx = mpvHandle, let sym = symbols else { return }
        _ = setProperty(ctx, sym: sym, key: "target-colorspace-hint", value: supported ? "yes" : "no")
        _ = setProperty(ctx, sym: sym, key: "target-prim", value: supported ? "auto" : "bt.709")
        _ = setProperty(ctx, sym: sym, key: "target-trc", value: supported ? "auto" : "bt.1886")
    }

    @discardableResult
    public func setSoftwareDecoding(_ enabled: Bool) -> Bool {
        guard let ctx = mpvHandle, let sym = symbols else { return false }
        if !enabled { _ = setProperty(ctx, sym: sym, key: "hwdec-codecs", value: PlaybackPolicy.hardwareCodecs) }
        guard setProperty(ctx, sym: sym, key: "hwdec", value: enabled ? "no" : "videotoolbox") >= 0 else { return false }
        resetSampling()
        blackCheck = BlackFrameCheck()
        recovered = false
        decoderNotice = nil
        return true
    }
    private var currentPlaylistEntryId: Int64 = 0
    private var pendingEndFileEvent: MPVEndFileEvent?
    private var isSeekPending = false
    private var lastSeekUptime: TimeInterval = 0
    private var lastObservedTimePos: Double?
    private var lastObservedDuration: Double?
    private var transcodedSubtitleTempURLs: [URL] = []

    public init(candidatePaths: [String]? = nil, headlessMode: Bool = false) {
        let resolvedPaths = candidatePaths ?? LibMPVDynamicSymbols.defaultCandidatePaths()
        self.symbols = LibMPVDynamicSymbols(candidatePaths: resolvedPaths)
        self.loadedDylibPath = self.symbols?.dylibPath
        self.clientAPIVersion = self.symbols?.clientApiVersion() ?? 0
        self.headlessMode = headlessMode
    }

    deinit {
        if let sym = symbols, let h = mpvHandle {
            sym.terminateDestroy(h)
        }
        for file in transcodedSubtitleTempURLs { try? FileManager.default.removeItem(at: file) }
    }

    // SwiftUI can create the Metal view after the load task or an AVPlayer fallback.
    public func waitForSurface() async throws {
        guard !headlessMode, symbols != nil else { return }
        let deadline = ContinuousClock.now + .seconds(3)
        while attachedMetalLayer?.bounds.isEmpty != false {
            guard ContinuousClock.now < deadline else {
                throw PlayerError.dynamicBackendUnavailable("播放窗口尚未准备好，请重新打开视频")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    public func configure(_ configuration: MPVConfiguration) throws {
        guard let sym = symbols else {
            throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "Unavailable")
        }
        PlaybackAudioSession.activateForMoviePlayback()
        #if os(macOS)
        matchRefresh(false)
        #endif
        tuning = PlaybackTuning()
        diagnostics.removeAll()
        gpuLoad = nil
        generation &+= 1
        if let existing = mpvHandle {
            sym.terminateDestroy(existing)
            mpvHandle = nil
        }

        #if os(macOS)
        // MoltenVK can reset drawableSize to 1x1 during teardown, without a layout pass.
        if let surface = attachedMetalLayer,
           let host = surface.superlayer?.delegate as? MetalHostNSView, host.metalLayer === surface {
            host.restoreDrawableSize()
        }
        #endif
        guard let ctx = sym.create() else {
            throw PlayerError.loadFailed("mpv_create() returned NULL")
        }

        resetSampling()
        blackCheck = BlackFrameCheck()
        recovered = false
        checkedFormat = false
        decoderNotice = nil
        for (key, value) in tuning.properties where ["scale","secondary-sid","sub-border-size"].contains(key) {
            _ = setOption(ctx, sym: sym, key: key, value: value)
        }
        _ = setOption(ctx, sym: sym, key: "secondary-sub-pos", value: "10")
        let codecs = PlaybackPolicy.hardwareCodecs
        _ = setOption(ctx, sym: sym, key: "deinterlace", value: "auto")
        _ = setOption(ctx, sym: sym, key: "hwdec", value: codecs.isEmpty ? "no" : configuration.hwdec)
        let allowed = codecs.split(separator: ",").filter {
            UserDefaults.standard.string(forKey: "Orbiray.decoder." + $0) != "software"
        }.joined(separator: ",")
        _ = setOption(ctx, sym: sym, key: "hwdec-codecs", value: allowed.isEmpty ? "none" : allowed)
        _ = setOption(ctx, sym: sym, key: "hwdec-software-fallback", value: "1")
        // Negotiate PCM with the active audio device. Do not force encoded passthrough.
        _ = setOption(ctx, sym: sym, key: "audio-channels", value: "auto")
        hdrEnabled = configuration.enableHDR
        if configuration.enableHDR {
            _ = setOption(ctx, sym: sym, key: "target-colorspace-hint", value: displaySupportsHDR ? "yes" : "no")
            if !displaySupportsHDR {
                _ = setOption(ctx, sym: sym, key: "target-prim", value: "bt.709")
                _ = setOption(ctx, sym: sym, key: "target-trc", value: "bt.1886")
            }
            _ = setOption(ctx, sym: sym, key: "tone-mapping", value: "auto")
            _ = setOption(ctx, sym: sym, key: "hdr-compute-peak", value: configuration.targetPeakAuto ? "yes" : "no")
        }
        let resolvedSubFont = Self.prepareSubtitleFontConfiguration()
        _ = setOption(ctx, sym: sym, key: "sub-ass", value: "yes")
        // Preserve authored ASS positioning, timing, animation and embedded font choices.
        _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "no")
        _ = setOption(ctx, sym: sym, key: "sub-font", value: resolvedSubFont.familyName)
        _ = setOption(ctx, sym: sym, key: "osd-font", value: resolvedSubFont.familyName)
        if let fontsDir = resolvedSubFont.fontsDirectoryPath {
            _ = setOption(ctx, sym: sym, key: "sub-fonts-dir", value: fontsDir)
        }
        // Keep embedded ASS fonts, then use the bundled face without retrying inaccessible CoreText fonts per glyph.
        _ = setOption(ctx, sym: sym, key: "sub-font-provider", value: resolvedSubFont.fontsDirectoryPath == nil ? "auto" : "none")
        _ = setOption(ctx, sym: sym, key: "sub-codepage", value: "utf8:gb18030")
        _ = setOption(ctx, sym: sym, key: "sub-auto", value: "no")
        _ = setOption(ctx, sym: sym, key: "sub-fix-timing", value: "no")
        _ = setOption(ctx, sym: sym, key: "embeddedfonts", value: "yes")
        _ = setOption(ctx, sym: sym, key: "keep-open", value: "yes")
        _ = setOption(ctx, sym: sym, key: "cache", value: "yes")
        let initialBuffer = AdaptiveBufferController(initialMiB: 64, minMiB: 32, maxMiB: 256)
        _ = setOption(ctx, sym: sym, key: "demuxer-readahead-secs", value: String(Int(configuration.cacheSeconds)))
        _ = setOption(ctx, sym: sym, key: "demuxer-max-bytes", value: "\(initialBuffer.currentMiB)MiB")
        _ = setOption(ctx, sym: sym, key: "demuxer-max-back-bytes", value: "\(initialBuffer.backMiB)MiB")
        _ = setOption(ctx, sym: sym, key: "demuxer-lavf-probesize", value: "1048576")
        _ = setOption(ctx, sym: sym, key: "demuxer-lavf-analyzeduration", value: "1.5")
        _ = setOption(ctx, sym: sym, key: "cache-pause-wait", value: "0.2")
        _ = setOption(ctx, sym: sym, key: "initial-audio-sync", value: "yes")
        // 持久化 gpu-next/MoltenVK 着色器缓存，显著缩短冷启动出画耗时，避免每次重新编译着色器导致先声后画
        if let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let shaderCacheDir = cachesRoot.appendingPathComponent("Orbiray/mpv-shaders", isDirectory: true)
            try? FileManager.default.createDirectory(at: shaderCacheDir, withIntermediateDirectories: true)
            _ = setOption(ctx, sym: sym, key: "gpu-shader-cache-dir", value: shaderCacheDir.path)
        }
        _ = setOption(ctx, sym: sym, key: "terminal", value: "no")

        if headlessMode {
            _ = setOption(ctx, sym: sym, key: "vo", value: "null")
            _ = setOption(ctx, sym: sym, key: "ao", value: "null")
        } else if let layer = attachedMetalLayer {
            _ = setOption(ctx, sym: sym, key: "vo", value: configuration.vo)
            _ = setOption(ctx, sym: sym, key: "gpu-context", value: configuration.gpuContext)
            var rawPtr = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            _ = "wid".withCString { keyPtr in
                withUnsafeMutableBytes(of: &rawPtr) { buf in
                    sym.setProperty(ctx, keyPtr, MPVFormat.int64.rawValue, buf.baseAddress)
                }
            }
        } else {
            sym.terminateDestroy(ctx)
            throw PlayerError.dynamicBackendUnavailable("MPV Metal render surface is not attached; refusing silent headless playback in UI mode.")
        }

        let initRC = sym.initialize(ctx)
        guard initRC >= 0 else {
            let errText = errorDescription(initRC, sym: sym)
            sym.terminateDestroy(ctx)
            throw PlayerError.loadFailed("mpv_initialize failed (\(initRC)): \(errText)")
        }

        self.mpvHandle = ctx
        resetPlaybackTrackingState()
    }

    public func attachMetalLayer(_ layer: CAMetalLayer) {
        self.attachedMetalLayer = layer
    }

    public func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        isCurrentMediaRemote = !url.isFileURL
        adaptiveBuffer = AdaptiveBufferController(initialMiB: 64, minMiB: 32, maxMiB: 256)
        lastBufferAdjustAt = .distantPast
        guard let sym = symbols, let ctx = mpvHandle else {
            throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "MPV not configured")
        }
        let revision = generation
        resetPlaybackTrackingState()
        if startPosition > 0 {
            lastObservedTimePos = startPosition
        }

        if let headers, !headers.isEmpty {
            let joined = headers.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            _ = setOption(ctx, sym: sym, key: "http-header-fields", value: joined)
        }

        if startPosition > 0 {
            _ = setOption(ctx, sym: sym, key: "start", value: String(format: "%.3f", startPosition))
        } else {
            _ = setOption(ctx, sym: sym, key: "start", value: "none")
        }

        // 先保持暂停等待加载完成，再由 play() 统一启动
        _ = setProperty(ctx, sym: sym, key: "pause", value: "yes")

        let targetPath = try PlaybackPolicy.disc(url) ?? (url.isFileURL ? url.path : url.absoluteString)
        let rc = runCommand(ctx, sym: sym, args: ["loadfile", targetPath, "replace"])
        guard rc >= 0 else {
            throw PlayerError.loadFailed("mpv loadfile failed (\(rc)): \(errorDescription(rc, sym: sym))")
        }

        // 轮询事件队列直至 FILE_LOADED 或当前条目的 END_FILE/超时（网络流/大容量 BDRip 在移动端首包与字体解析较慢，给予更宽裕超时）
        let timeoutSeconds: TimeInterval = url.isFileURL ? 20.0 : 45.0
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var loaded = false
        while Date() < deadline {
            try Task.checkCancellation()
            guard generation == revision, mpvHandle == ctx else { throw CancellationError() }
            // Never block the UI thread waiting for network demux events.
            if let rawEvPtr = sym.waitEvent(ctx, 0) {
                let ev = rawEvPtr.load(as: MPVEventRaw.self)
                if ev.eventId == 0 {
                    try await Task.sleep(for: .milliseconds(5))
                    continue
                }
                if ev.eventId == MPVEventID.startFile.rawValue {
                    if let startData = ev.data {
                        let startRaw = startData.load(as: MPVEventStartFileRaw.self)
                        currentPlaylistEntryId = startRaw.playlistEntryId
                    }
                    pendingEndFileEvent = nil
                } else if ev.eventId == MPVEventID.fileLoaded.rawValue {
                    loaded = true
                    break
                } else if ev.eventId == MPVEventID.endFile.rawValue {
                    let parsed = parseEndFileEvent(ev, sym: sym)
                    if currentPlaylistEntryId != 0 && parsed.playlistEntryId != 0 && parsed.playlistEntryId != currentPlaylistEntryId {
                        continue
                    }
                    if parsed.reason == .redirect {
                        continue
                    }
                    let msg = parsed.errorMessage ?? "EOF before file loaded"
                    throw PlayerError.loadFailed("mpv failed to load \(url.lastPathComponent): \(msg)")
                } else if ev.eventId == MPVEventID.shutdown.rawValue {
                    throw PlayerError.loadFailed("mpv shut down during load")
                }
            }
            await Task.yield()
        }

        guard loaded else {
            throw PlayerError.loadFailed("Timed out waiting for MPV_EVENT_FILE_LOADED")
        }

        checkFormat()
        // 读取真实媒体元数据
        let duration = getDoubleProperty(ctx, sym: sym, key: "duration") ?? 0
        if duration > 0 {
            lastObservedDuration = duration
        }
        if let initialTime = getDoubleProperty(ctx, sym: sym, key: "time-pos"), initialTime.isFinite, initialTime >= 0 {
            lastObservedTimePos = initialTime
        }
        updateVideoAspect()
        self.lastLoadedVideoCodec = getStringProperty(ctx, sym: sym, key: "video-codec")
        self.lastLoadedWidth = Int(getDoubleProperty(ctx, sym: sym, key: "width") ?? 0)
        self.lastLoadedHeight = Int(getDoubleProperty(ctx, sym: sym, key: "height") ?? 0)

        let (audioTracks, subtitleTracks) = parseTrackList(ctx, sym: sym)
        return MPVLoadedMetadata(duration: duration, audioTracks: audioTracks, subtitleTracks: subtitleTracks)
    }

    public func queryCurrentTime() -> Double? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        drainPendingEvents(ctx, sym: sym)
        if isCurrentMediaRemote, Date().timeIntervalSince(lastBufferAdjustAt) >= 5.0 {
            lastBufferAdjustAt = Date()
            if let cached = getDoubleProperty(ctx, sym: sym, key: "demuxer-cache-duration"),
               let stalledStr = getStringProperty(ctx, sym: sym, key: "paused-for-cache") {
                let stalled = stalledStr == "yes"
                let previousMiB = adaptiveBuffer.currentMiB
                var candidate = adaptiveBuffer
                let updatedMiB = candidate.update(cachedSeconds: cached, stalled: stalled)
                if updatedMiB != previousMiB {
                    let prevBackMiB = adaptiveBuffer.backMiB
                    let okMax = setProperty(ctx, sym: sym, key: "demuxer-max-bytes", value: "\(updatedMiB)MiB")
                    let okBack = setProperty(ctx, sym: sym, key: "demuxer-max-back-bytes", value: "\(candidate.backMiB)MiB")
                    if okMax >= 0 && okBack >= 0 {
                        adaptiveBuffer = candidate
                    } else {
                        if okMax >= 0 {
                            _ = setProperty(ctx, sym: sym, key: "demuxer-max-bytes", value: "\(previousMiB)MiB")
                        }
                        if okBack >= 0 {
                            _ = setProperty(ctx, sym: sym, key: "demuxer-max-back-bytes", value: "\(prevBackMiB)MiB")
                        }
                    }
                } else {
                    adaptiveBuffer = candidate
                }
            }
        }
        if let pos = getDoubleProperty(ctx, sym: sym, key: "time-pos"), pos.isFinite, pos >= 0 {
            lastObservedTimePos = pos
            return pos
        }
        return nil
    }

    public func queryDuration() -> Double? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        if let dur = getDoubleProperty(ctx, sym: sym, key: "duration"), dur.isFinite, dur > 0 {
            lastObservedDuration = dur
            return dur
        }
        return nil
    }

    public func queryDidReachEnd() -> Bool {
        queryTerminalState() == .ended
    }

    public func queryTerminalState() -> MPVPlaybackTerminalState {
        guard let sym = symbols, let ctx = mpvHandle else { return .stopped }
        drainPendingEvents(ctx, sym: sym)

        let mpvSeeking = getFlagProperty(ctx, sym: sym, key: "seeking")
        if isSeekPending && !mpvSeeking && (ProcessInfo.processInfo.systemUptime - lastSeekUptime) >= 0.5 {
            isSeekPending = false
        }

        let pausedForCache = getFlagProperty(ctx, sym: sym, key: "paused-for-cache")
        let coreIdle = getFlagProperty(ctx, sym: sym, key: "core-idle")
        let eofReached = getFlagProperty(ctx, sym: sym, key: "eof-reached")
        let idleActive = getFlagProperty(ctx, sym: sym, key: "idle-active")

        let liveTime = getDoubleProperty(ctx, sym: sym, key: "time-pos")
        if let liveTime, liveTime.isFinite, liveTime >= 0 {
            lastObservedTimePos = liveTime
        }
        let liveDuration = getDoubleProperty(ctx, sym: sym, key: "duration")
        if let liveDuration, liveDuration.isFinite, liveDuration > 0 {
            lastObservedDuration = liveDuration
        }

        checkFormat()
        monitorVideo(playing: !mpvSeeking && !isSeekPending && !pausedForCache && !eofReached &&
                     !idleActive && pendingEndFileEvent == nil && !getFlagProperty(ctx, sym: sym, key: "pause"))
        let snapshot = MPVPlaybackSignalSnapshot(
            currentPlaylistEntryId: currentPlaylistEntryId,
            endFileEvent: pendingEndFileEvent,
            isSeekPending: isSeekPending,
            isMPVSeeking: mpvSeeking,
            isPausedForCache: pausedForCache,
            isCoreIdle: coreIdle,
            isEOFReachedProperty: eofReached,
            isIdleActive: idleActive,
            timePos: liveTime ?? lastObservedTimePos,
            duration: liveDuration ?? lastObservedDuration
        )
        return MPVTerminalStateEvaluator.evaluate(snapshot)
    }

    public func queryStringProperty(_ name: String) -> String? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        return getStringProperty(ctx, sym: sym, key: name)
    }

    public func queryPresentationSize() -> CGSize? {
        guard let sym = symbols, let ctx = mpvHandle,
              let width = getDoubleProperty(ctx, sym: sym, key: "dwidth"),
              let height = getDoubleProperty(ctx, sym: sym, key: "dheight"),
              width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    private func updateVideoAspect() {
        #if os(macOS)
        guard let view = attachedMetalLayer?.superlayer?.delegate as? MetalHostNSView,
              let size = queryPresentationSize() else { return }
        #else
        guard let view = attachedMetalLayer?.superlayer?.delegate as? MetalHostUIView,
              let size = queryPresentationSize() else { return }
        #endif
        view.setVideoAspect(size.width / size.height)
    }

    private func drainPendingEvents(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols) {
        for _ in 0..<128 {
            guard let rawEvPtr = sym.waitEvent(ctx, 0) else { break }
            let ev = rawEvPtr.load(as: MPVEventRaw.self)
            switch ev.eventId {
            case MPVEventID.none.rawValue:
                return
            case MPVEventID.commandReply.rawValue:
                inspectFrame(ev)
            case MPVEventID.startFile.rawValue:
                if let startData = ev.data {
                    currentPlaylistEntryId = startData.load(as: MPVEventStartFileRaw.self).playlistEntryId
                }
                pendingEndFileEvent = nil
            case MPVEventID.videoReconfig.rawValue, MPVEventID.playbackRestart.rawValue:
                updateVideoAspect()
                if ev.eventId == MPVEventID.playbackRestart.rawValue { isSeekPending = false }
            case MPVEventID.seek.rawValue:
                isSeekPending = true
                lastSeekUptime = ProcessInfo.processInfo.systemUptime
            case MPVEventID.endFile.rawValue:
                let parsed = parseEndFileEvent(ev, sym: sym)
                if currentPlaylistEntryId != 0 && parsed.playlistEntryId != 0 && parsed.playlistEntryId != currentPlaylistEntryId {
                    continue
                }
                if parsed.reason != .redirect {
                    if parsed.reason == .error { record("播放中断 · 错误码 " + String(parsed.errorCode)) }
                    pendingEndFileEvent = parsed
                }
            case MPVEventID.shutdown.rawValue:
                pendingEndFileEvent = MPVEndFileEvent(reason: .quit, errorMessage: "mpv shut down")
            default:
                break
            }
        }
    }

    private func parseEndFileEvent(_ ev: MPVEventRaw, sym: LibMPVDynamicSymbols) -> MPVEndFileEvent {
        guard let dataPtr = ev.data else {
            let msg = ev.error < 0 ? errorDescription(ev.error, sym: sym) : nil
            return MPVEndFileEvent(reason: ev.error < 0 ? .error : .eof, errorCode: ev.error, errorMessage: msg)
        }
        let raw = dataPtr.load(as: MPVEventEndFileRaw.self)
        let reason = MPVEndFileReason(rawValue: raw.reason)
        let errMsg: String?
        if raw.error < 0 {
            errMsg = errorDescription(raw.error, sym: sym)
        } else if let reason {
            switch reason {
            case .eof: errMsg = nil
            case .stop: errMsg = "mpv stopped"
            case .quit: errMsg = "mpv quit"
            case .error: errMsg = "mpv playback error"
            case .redirect: errMsg = nil
            }
        } else {
            errMsg = "mpv end-file reason \(raw.reason)"
        }
        return MPVEndFileEvent(
            reason: reason,
            rawReason: raw.reason,
            errorCode: raw.error,
            playlistEntryId: raw.playlistEntryId,
            errorMessage: errMsg
        )
    }

    private func resetPlaybackTrackingState() {
        currentPlaylistEntryId = 0
        pendingEndFileEvent = nil
        isSeekPending = false
        lastSeekUptime = 0
        lastObservedTimePos = nil
        lastObservedDuration = nil
    }

    public func setPaused(_ paused: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        resetSampling()
        _ = setProperty(ctx, sym: sym, key: "pause", value: paused ? "yes" : "no")
    }

    public func seek(to seconds: Double, exact: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        resetSampling()
        pendingEndFileEvent = nil
        isSeekPending = true
        lastSeekUptime = ProcessInfo.processInfo.systemUptime
        lastObservedTimePos = max(0, seconds)
        let mode = exact ? "absolute+exact" : "absolute+keyframes"
        _ = runCommand(ctx, sym: sym, args: ["seek", String(format: "%.3f", seconds), mode])
    }

    public func setRate(_ rate: Float) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "speed", value: String(format: "%.3f", rate))
    }

    public func setFillScreen(_ fill: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "panscan", value: fill ? "1" : "0")
    }

    public func setVolume(_ volume: Float) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        let mpvVol = max(0.0, min(Double(volume) * 100.0, 100.0))
        _ = setProperty(ctx, sym: sym, key: "volume", value: String(format: "%.1f", mpvVol))
    }

    public func setMuted(_ muted: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "mute", value: muted ? "yes" : "no")
    }

    public func setAudioTrack(id: Int) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "aid", value: id < 0 ? "no" : String(id))
    }

    public func setSubtitleTrack(id: Int) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        if id == tuning.secondary || id < 0 {
            _ = setProperty(ctx, sym: sym, key: "secondary-sid", value: "no")
            tuning.secondary = -1
        }
        _ = setProperty(ctx, sym: sym, key: "sid", value: id < 0 ? "no" : String(id))
    }

    public func setSubtitleDelay(_ seconds: Double) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "sub-delay", value: String(format: "%.3f", seconds))
    }

    public func setAudioDelay(_ seconds: Double) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "audio-delay", value: String(format: "%.3f", seconds))
    }

    public func addTrack(_ url: URL, audio: Bool) -> ([MediaTrack], [MediaTrack])? {
        guard url.isFileURL, let sym = symbols, let ctx = mpvHandle else { return nil }
        let file = audio ? url : prepareUTF8SubtitleIfNeeded(url)
        let mode = audio || queryStringProperty("sid") == "no" ? "select" : "auto"
        guard runCommand(ctx, sym: sym, args: [audio ? "audio-add" : "sub-add", file.path, mode, "外挂 · " + url.lastPathComponent]) >= 0 else { return nil }
        return parseTrackList(ctx, sym: sym)
    }

    public func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return ([], false) }
        let count = Int(getStringProperty(ctx, sym: sym, key: "track-list/count") ?? "") ?? 0
        let previous = (0..<count).compactMap { i -> String? in
            let path = "track-list/\(i)"
            guard getStringProperty(ctx, sym: sym, key: "\(path)/type") == "sub",
                  getFlagProperty(ctx, sym: sym, key: "\(path)/external") else { return nil }
            return getStringProperty(ctx, sym: sym, key: "\(path)/id")
        }
        let prepared = prepareUTF8SubtitleIfNeeded(url)
        let target = prepared.isFileURL ? prepared.path : prepared.absoluteString
        let status = runCommand(ctx, sym: sym, args: ["sub-add", target, "select", "外挂 · " + url.lastPathComponent])
        if status >= 0 {
            let selected = getStringProperty(ctx, sym: sym, key: "sid")
            if previous.contains(String(tuning.secondary)) {
                _ = setProperty(ctx, sym: sym, key: "secondary-sid", value: "no")
                tuning.secondary = -1
            }
            for id in previous where id != selected {
                _ = runCommand(ctx, sym: sym, args: ["sub-remove", id])
            }
        }
        return (parseTrackList(ctx, sym: sym).1, status >= 0)
    }

    public func stop() {
        defer { cleanupTranscodedSubtitles() }
        guard let sym = symbols, let ctx = mpvHandle else { return }
        #if os(macOS)
        matchRefresh(false)
        #endif
        _ = runCommand(ctx, sym: sym, args: ["stop"])
        sym.terminateDestroy(ctx)
        mpvHandle = nil
        resetPlaybackTrackingState()
    }

    /// Stage a temporary copy only for charset conversion or ASS glyph fallback.
    public func prepareUTF8SubtitleIfNeeded(_ url: URL) -> URL {
        if url.isFileURL, url.pathExtension.lowercased() == "sub" {
            let index = url.deletingPathExtension().appendingPathExtension("idx")
            if FileManager.default.fileExists(atPath: index.path) { return index }
        }
        guard url.isFileURL, !["sup", "mks", "idx"].contains(url.pathExtension.lowercased()),
              let rawData = try? Data(contentsOf: url),
              !rawData.isEmpty else {
            return url
        }
        let hasUTF16LEBOM = rawData.count >= 2 && rawData[0] == 0xFF && rawData[1] == 0xFE
        let hasUTF16BEBOM = rawData.count >= 2 && rawData[0] == 0xFE && rawData[1] == 0xFF
        let hasNullByte = rawData.prefix(256).contains(0x00)

        #if os(macOS)
        let isASS = ["ass", "ssa"].contains(url.pathExtension.lowercased())
        if !isASS, !hasNullByte, String(data: rawData, encoding: .utf8) != nil { return url }
        #else
        if !hasNullByte, String(data: rawData, encoding: .utf8) != nil { return url }
        #endif

        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )

        var candidateEncodings: [String.Encoding] = [.utf8]
        if hasUTF16LEBOM || hasUTF16BEBOM {
            candidateEncodings = [.utf16]
        } else if hasNullByte {
            candidateEncodings = rawData.first == 0 ? [.utf16BigEndian] : [.utf16LittleEndian]
        }
        candidateEncodings.append(contentsOf: [gb18030, big5])
        guard var decoded = candidateEncodings.lazy.compactMap({ String(data: rawData, encoding: $0) }).first else {
            return url
        }
        #if os(macOS)
        if isASS {
            decoded = ASSFontFallback.applying(to: decoded, family: Self.prepareSubtitleFontConfiguration().familyName)
        }
        #endif
        let utf8Data = Data(decoded.utf8)
        guard utf8Data != rawData else { return url }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let ext = url.pathExtension.isEmpty ? "srt" : url.pathExtension
        let tempURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        do {
            try utf8Data.write(to: tempURL, options: .atomic)
            transcodedSubtitleTempURLs.append(tempURL)
            return tempURL
        } catch {
            return url
        }
    }

    private func cleanupTranscodedSubtitles() {
        for tempURL in transcodedSubtitleTempURLs {
            try? FileManager.default.removeItem(at: tempURL)
        }
        transcodedSubtitleTempURLs.removeAll()
    }

    // MARK: - Helpers

    private func setOption(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String, value: String) -> Int32 {
        key.withCString { k in
            value.withCString { v in
                sym.setOptionString(ctx, k, v)
            }
        }
    }

    private func setProperty(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String, value: String) -> Int32 {
        key.withCString { k in
            value.withCString { v in
                sym.setPropertyString(ctx, k, v)
            }
        }
    }

    private func getStringProperty(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String) -> String? {
        key.withCString { k in
            guard let ptr = sym.getPropertyString(ctx, k) else { return nil }
            defer { sym.free(ptr) }
            return String(cString: ptr)
        }
    }

    private func getDoubleProperty(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String) -> Double? {
        var val: Double = 0
        let rc = key.withCString { k in
            withUnsafeMutableBytes(of: &val) { buf in
                sym.getProperty(ctx, k, MPVFormat.double.rawValue, buf.baseAddress)
            }
        }
        return rc >= 0 ? val : nil
    }

    private func getFlagProperty(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String) -> Bool {
        var val: Int32 = 0
        let rc = key.withCString { k in
            withUnsafeMutableBytes(of: &val) { buf in
                sym.getProperty(ctx, k, MPVFormat.flag.rawValue, buf.baseAddress)
            }
        }
        return rc >= 0 && val != 0
    }

    private func runCommand(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, args: [String], request: UInt64? = nil) -> Int32 {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for p in cStrings where p != nil {
                Darwin.free(p)
            }
        }
        return cStrings.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: cStrings.count) { ptr in
                if let request { return sym.commandAsync(ctx, request, ptr) }
                return sym.command(ctx, ptr)
            }
        }
    }

    private func errorDescription(_ code: Int32, sym: LibMPVDynamicSymbols) -> String {
        guard let ptr = sym.errorString(code) else { return "mpv error \(code)" }
        return String(cString: ptr)
    }

    private func parseTrackList(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols) -> ([MediaTrack], [MediaTrack]) {
        guard let countStr = getStringProperty(ctx, sym: sym, key: "track-list/count"),
              let count = Int(countStr), count > 0 else {
            return ([], [])
        }

        var audio: [MediaTrack] = []
        var subs: [MediaTrack] = []

        for idx in 0..<count {
            guard let typeStr = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/type"),
                  let idStr = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/id"),
                  let trackId = Int(idStr) else {
                continue
            }

            let title = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/title")
            let lang = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/lang")
            let codec = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/codec")
            let isDefault = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/default") == "yes"
            let isSelected = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/selected") == "yes"
            let displayTitle = title ?? lang ?? "Track \(trackId)"

            if typeStr == "audio" {
                audio.append(
                    MediaTrack(
                        id: trackId,
                        kind: .audio,
                        title: displayTitle,
                        language: lang,
                        codec: codec,
                        isDefault: isDefault,
                        isSelected: isSelected
                    )
                )
            } else if typeStr == "sub" {
                subs.append(
                    MediaTrack(
                        id: trackId,
                        kind: .subtitle,
                        title: displayTitle,
                        language: lang,
                        codec: codec,
                        isDefault: isDefault,
                        isSelected: getStringProperty(ctx, sym: sym, key: "sid") == idStr
                    )
                )
            }
        }
        return (audio, subs)
    }

    /// Prefer the shipped font on every Apple platform. CoreText may return
    /// protected PingFang files that libass cannot open even on macOS.
    public static func prepareSubtitleFontConfiguration() -> (familyName: String, fontsDirectoryPath: String?) {
        guard let font = Bundle.main.url(forResource: "NotoSansCJKsc-Regular", withExtension: "otf", subdirectory: "SubtitleFonts")
        else { return ("PingFang SC", nil) }
        return ("Noto Sans CJK SC", font.deletingLastPathComponent().path)
    }
}
