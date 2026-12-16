import Darwin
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
        self.command = fnCmd
        self.waitEvent = fnWait
        self.errorString = fnErrStr
    }

    deinit {
        dlclose(handle)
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
    public var unavailableReason: String? {
        symbols == nil
            ? "LGPL dynamic LibmpvDynamic.framework not found in search paths; run apple/Scripts/build_libmpv_dynamic_xcframework.sh."
            : nil
    }

    private let symbols: LibMPVDynamicSymbols?
    private var mpvHandle: OpaquePointer?
    private weak var attachedMetalLayer: CAMetalLayer?
    private let headlessMode: Bool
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
        if let existing = mpvHandle {
            sym.terminateDestroy(existing)
            mpvHandle = nil
        }

        guard let ctx = sym.create() else {
            throw PlayerError.loadFailed("mpv_create() returned NULL")
        }

        // 基本配置：全编码硬解、杜比视界/HDR 色彩管线、中文简体字幕字体与编码回退、网络缓冲
        _ = setOption(ctx, sym: sym, key: "hwdec", value: configuration.hwdec)
        _ = setOption(ctx, sym: sym, key: "hwdec-codecs", value: "all")
        _ = setOption(ctx, sym: sym, key: "audio-channels", value: "auto-safe")
        if configuration.enableHDR {
            _ = setOption(ctx, sym: sym, key: "target-colorspace-hint", value: "yes")
            _ = setOption(ctx, sym: sym, key: "tone-mapping", value: "auto")
            _ = setOption(ctx, sym: sym, key: "hdr-compute-peak", value: configuration.targetPeakAuto ? "yes" : "no")
        }
        let resolvedSubFont = Self.prepareSubtitleFontConfiguration()
        _ = setOption(ctx, sym: sym, key: "sub-ass", value: "yes")
        // On macOS CoreText can select an unreadable PingFangUI file for missing
        // glyphs. sub-font alone does not affect ASS styles. Override only Fontname.
        #if os(macOS)
        if resolvedSubFont.fontsDirectoryPath != nil {
            _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "yes")
            _ = setOption(ctx, sym: sym, key: "sub-ass-style-overrides",
                          value: "Fontname=" + resolvedSubFont.familyName)
        } else {
            _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "no")
        }
        #else
        _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "no")
        #endif
        _ = setOption(ctx, sym: sym, key: "sub-font", value: resolvedSubFont.familyName)
        _ = setOption(ctx, sym: sym, key: "osd-font", value: resolvedSubFont.familyName)
        if let fontsDir = resolvedSubFont.fontsDirectoryPath {
            _ = setOption(ctx, sym: sym, key: "sub-fonts-dir", value: fontsDir)
        }
        _ = setOption(ctx, sym: sym, key: "sub-font-provider", value: "auto")
        _ = setOption(ctx, sym: sym, key: "sub-codepage", value: "utf8:gb18030")
        _ = setOption(ctx, sym: sym, key: "sub-auto", value: "no")
        _ = setOption(ctx, sym: sym, key: "sub-fix-timing", value: "yes")
        _ = setOption(ctx, sym: sym, key: "embeddedfonts", value: "yes")
        _ = setOption(ctx, sym: sym, key: "keep-open", value: "yes")
        _ = setOption(ctx, sym: sym, key: "cache", value: "yes")
        _ = setOption(ctx, sym: sym, key: "demuxer-readahead-secs", value: String(Int(configuration.cacheSeconds)))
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
        guard let sym = symbols, let ctx = mpvHandle else {
            throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "MPV not configured")
        }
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

        let targetPath = url.isFileURL ? url.path : url.absoluteString
        let rc = runCommand(ctx, sym: sym, args: ["loadfile", targetPath, "replace"])
        guard rc >= 0 else {
            throw PlayerError.loadFailed("mpv loadfile failed (\(rc)): \(errorDescription(rc, sym: sym))")
        }

        // 轮询事件队列直至 FILE_LOADED 或当前条目的 END_FILE/超时
        let deadline = Date().addingTimeInterval(15.0)
        var loaded = false
        while Date() < deadline {
            try Task.checkCancellation()
            guard mpvHandle == ctx else { throw CancellationError() }
            if let rawEvPtr = sym.waitEvent(ctx, 0.02) {
                let ev = rawEvPtr.load(as: MPVEventRaw.self)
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
        view.setVideoAspect(size.width / size.height)
        #endif
    }

    private func drainPendingEvents(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols) {
        for _ in 0..<128 {
            guard let rawEvPtr = sym.waitEvent(ctx, 0) else { break }
            let ev = rawEvPtr.load(as: MPVEventRaw.self)
            switch ev.eventId {
            case MPVEventID.none.rawValue:
                return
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
        _ = setProperty(ctx, sym: sym, key: "pause", value: paused ? "yes" : "no")
    }

    public func seek(to seconds: Double, exact: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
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

    public func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return ([], false) }
        let count = Int(getStringProperty(ctx, sym: sym, key: "track-list/count") ?? "") ?? 0
        for i in (0..<count).reversed() {
            let path = "track-list/\(i)"
            guard getStringProperty(ctx, sym: sym, key: "\(path)/type") == "sub",
                  getFlagProperty(ctx, sym: sym, key: "\(path)/external"),
                  let id = getStringProperty(ctx, sym: sym, key: "\(path)/id") else { continue }
            guard runCommand(ctx, sym: sym, args: ["sub-remove", id]) >= 0 else {
                return (parseTrackList(ctx, sym: sym).1, false)
            }
        }
        let prepared = prepareUTF8SubtitleIfNeeded(url)
        let target = prepared.isFileURL ? prepared.path : prepared.absoluteString
        let status = runCommand(ctx, sym: sym, args: ["sub-add", target, "select", "外挂 · " + url.lastPathComponent])
        return (parseTrackList(ctx, sym: sym).1, status >= 0)
    }

    public func stop() {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = runCommand(ctx, sym: sym, args: ["stop"])
        sym.terminateDestroy(ctx)
        mpvHandle = nil
        resetPlaybackTrackingState()
        cleanupTranscodedSubtitles()
    }

    /// 检测本地外挂字幕编码（GB18030/GBK/Big5/UTF-16），若非标准 UTF-8 则自动转为 UTF-8 临时文件，
    /// 彻底避免简体中文字幕出现乱码或豆腐块（□□□）。
    public func prepareUTF8SubtitleIfNeeded(_ url: URL) -> URL {
        guard url.isFileURL,
              let rawData = try? Data(contentsOf: url),
              !rawData.isEmpty else {
            return url
        }
        // 已是合法 UTF-8（含可选 UTF-8 BOM）则直接加载
        if String(data: rawData, encoding: .utf8) != nil {
            return url
        }

        let hasUTF16LEBOM = rawData.count >= 2 && rawData[0] == 0xFF && rawData[1] == 0xFE
        let hasUTF16BEBOM = rawData.count >= 2 && rawData[0] == 0xFE && rawData[1] == 0xFF
        let hasNullByte = rawData.prefix(256).contains(0x00)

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

        var candidateEncodings: [String.Encoding] = []
        if hasUTF16LEBOM || hasUTF16BEBOM || hasNullByte {
            candidateEncodings.append(contentsOf: [.utf16, .utf16LittleEndian, .utf16BigEndian])
        }
        candidateEncodings.append(contentsOf: [gb18030, big5])

        guard let decoded = candidateEncodings.lazy.compactMap({ String(data: rawData, encoding: $0) }).first,
              let utf8Data = decoded.data(using: .utf8) else {
            return url
        }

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

    private func runCommand(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, args: [String]) -> Int32 {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for p in cStrings where p != nil {
                Darwin.free(p)
            }
        }
        return cStrings.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: cStrings.count) { ptr in
                sym.command(ctx, ptr)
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
                        isSelected: isSelected
                    )
                )
            }
        }
        return (audio, subs)
    }

    /// 准备 libmpv / libass 简体中文字体配置：
    /// 在 macOS 上将系统自带的物理 CJK 字体（Hiragino Sans GB / STHeiti Medium）软链至独立缓存目录供 `sub-fonts-dir` 直接加载，
    /// 避免 PingFang SC 移至私有 Asset 目录或 fontconfig 未命中导致的中英双语字幕简体中文显示为方块。
    public static func prepareSubtitleFontConfiguration() -> (familyName: String, fontsDirectoryPath: String?) {
        #if os(macOS)
        let fm = FileManager.default
        let candidates: [(path: String, family: String)] = [
            ("/System/Library/Fonts/Hiragino Sans GB.ttc", "Hiragino Sans GB"),
            ("/System/Library/Fonts/STHeiti Medium.ttc", "Heiti SC"),
            ("/System/Library/Fonts/STHeiti Light.ttc", "Heiti SC")
        ]
        let existing = candidates.filter { fm.fileExists(atPath: $0.path) }
        guard let primary = existing.first else {
            return ("PingFang SC", nil)
        }

        let cacheRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let fontsDir = cacheRoot
            .appendingPathComponent("Orbiray", isDirectory: true)
            .appendingPathComponent("sub-fonts", isDirectory: true)
        do {
            try fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)
            for item in existing {
                let srcURL = URL(fileURLWithPath: item.path)
                let dstURL = fontsDir.appendingPathComponent(srcURL.lastPathComponent)
                if !fm.fileExists(atPath: dstURL.path) {
                    try? fm.removeItem(at: dstURL)
                    try fm.createSymbolicLink(at: dstURL, withDestinationURL: srcURL)
                }
            }
            return (primary.family, fontsDir.path)
        } catch {
            return (primary.family, "/System/Library/Fonts")
        }
        #else
        return ("PingFang SC", nil)
        #endif
    }
}
