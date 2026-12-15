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

private enum MPVEventID: Int32 {
    case none = 0
    case shutdown = 1
    case endFile = 7
    case fileLoaded = 8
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
    private var didReceiveEndFileEvent = false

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

        // 基本配置：硬解、ASS 特效字幕与网络缓冲
        _ = setOption(ctx, sym: sym, key: "hwdec", value: configuration.hwdec)
        _ = setOption(ctx, sym: sym, key: "sub-ass", value: "yes")
        _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "no")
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
        self.didReceiveEndFileEvent = false
    }

    public func attachMetalLayer(_ layer: CAMetalLayer) {
        self.attachedMetalLayer = layer
    }

    public func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        guard let sym = symbols, let ctx = mpvHandle else {
            throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "MPV not configured")
        }
        didReceiveEndFileEvent = false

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

        // 轮询事件队列直至 FILE_LOADED 或 END_FILE/超时
        let deadline = Date().addingTimeInterval(15.0)
        var loaded = false
        while Date() < deadline {
            if let rawEvPtr = sym.waitEvent(ctx, 0.02) {
                let ev = rawEvPtr.load(as: MPVEventRaw.self)
                if ev.eventId == MPVEventID.fileLoaded.rawValue {
                    loaded = true
                    break
                } else if ev.eventId == MPVEventID.endFile.rawValue {
                    let msg = ev.error < 0 ? errorDescription(ev.error, sym: sym) : "EOF before file loaded"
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
        self.lastLoadedVideoCodec = getStringProperty(ctx, sym: sym, key: "video-codec")
        self.lastLoadedWidth = Int(getDoubleProperty(ctx, sym: sym, key: "width") ?? 0)
        self.lastLoadedHeight = Int(getDoubleProperty(ctx, sym: sym, key: "height") ?? 0)

        let (audioTracks, subtitleTracks) = parseTrackList(ctx, sym: sym)
        return MPVLoadedMetadata(duration: duration, audioTracks: audioTracks, subtitleTracks: subtitleTracks)
    }

    public func queryCurrentTime() -> Double? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        drainPendingEvents(ctx, sym: sym)
        return getDoubleProperty(ctx, sym: sym, key: "time-pos")
    }

    public func queryDuration() -> Double? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        return getDoubleProperty(ctx, sym: sym, key: "duration")
    }

    public func queryDidReachEnd() -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        drainPendingEvents(ctx, sym: sym)
        if didReceiveEndFileEvent {
            return true
        }
        return getStringProperty(ctx, sym: sym, key: "eof-reached") == "yes"
    }

    public func queryStringProperty(_ name: String) -> String? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        return getStringProperty(ctx, sym: sym, key: name)
    }

    private func drainPendingEvents(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols) {
        for _ in 0..<32 {
            guard let rawEvPtr = sym.waitEvent(ctx, 0) else { break }
            let ev = rawEvPtr.load(as: MPVEventRaw.self)
            if ev.eventId == MPVEventID.none.rawValue {
                break
            } else if ev.eventId == MPVEventID.endFile.rawValue {
                didReceiveEndFileEvent = true
            }
        }
    }

    public func setPaused(_ paused: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "pause", value: paused ? "yes" : "no")
    }

    public func seek(to seconds: Double, exact: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        didReceiveEndFileEvent = false
        let mode = exact ? "absolute+exact" : "absolute+keyframes"
        _ = runCommand(ctx, sym: sym, args: ["seek", String(format: "%.3f", seconds), mode])
    }

    public func setRate(_ rate: Float) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "speed", value: String(format: "%.3f", rate))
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

    public func addExternalSubtitle(url: URL) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        let target = url.isFileURL ? url.path : url.absoluteString
        _ = runCommand(ctx, sym: sym, args: ["sub-add", target, "select"])
    }

    public func stop() {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = runCommand(ctx, sym: sym, args: ["stop"])
        sym.terminateDestroy(ctx)
        mpvHandle = nil
        didReceiveEndFileEvent = false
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
}
