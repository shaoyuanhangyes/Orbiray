import AVFoundation
import Darwin
#if os(macOS)
import AppKit
#elseif os(iOS) || os(tvOS)
import UIKit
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
    case node = 6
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

internal struct MPVRenderParamRaw {
    var type: Int32
    var data: UnsafeMutableRawPointer?
}

internal final class LibMPVDynamicSymbols: @unchecked Sendable {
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
    typealias FnCommandNode = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32
    typealias FnFreeNodeContents = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias FnWaitEvent = @convention(c) (OpaquePointer?, Double) -> UnsafeRawPointer?
    typealias FnErrorString = @convention(c) (Int32) -> UnsafePointer<CChar>?
    typealias FnRenderContextCreate = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?, OpaquePointer?, UnsafeMutableRawPointer?) -> Int32
    typealias FnRenderContextRender = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32
    typealias FnRenderContextUpdate = @convention(c) (OpaquePointer?) -> UInt64
    typealias FnRenderContextReportSwap = @convention(c) (OpaquePointer?) -> Void
    typealias FnRenderContextUpdateCallback = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias FnRenderContextSetUpdateCallback = @convention(c) (OpaquePointer?, FnRenderContextUpdateCallback?, UnsafeMutableRawPointer?) -> Void
    typealias FnRenderContextFree = @convention(c) (OpaquePointer?) -> Void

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
    let commandNode: FnCommandNode?
    let freeNodeContents: FnFreeNodeContents?
    let waitEvent: FnWaitEvent
    let errorString: FnErrorString
    let renderContextCreate: FnRenderContextCreate?
    let renderContextRender: FnRenderContextRender?
    let renderContextUpdate: FnRenderContextUpdate?
    let renderContextReportSwap: FnRenderContextReportSwap?
    let renderContextSetUpdateCallback: FnRenderContextSetUpdateCallback?
    let renderContextFree: FnRenderContextFree?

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
        self.commandNode = load("mpv_command_node")
        self.freeNodeContents = load("mpv_free_node_contents")
        self.waitEvent = fnWait
        self.errorString = fnErrStr
        self.renderContextCreate = load("mpv_render_context_create")
        self.renderContextRender = load("mpv_render_context_render")
        self.renderContextUpdate = load("mpv_render_context_update")
        self.renderContextReportSwap = load("mpv_render_context_report_swap")
        self.renderContextSetUpdateCallback = load("mpv_render_context_set_update_callback")
        self.renderContextFree = load("mpv_render_context_free")
    }

    deinit {
        dlclose(handle)
    }

    func hasDecoder(_ name: String) -> Bool {
        typealias Lookup = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        guard let symbol = dlsym(handle, "avcodec_find_decoder_by_name") else { return false }
        return name.withCString { unsafeBitCast(symbol, to: Lookup.self)($0) != nil }
    }

    func hasFilter(_ name: String) -> Bool {
        typealias Lookup = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        guard let symbol = dlsym(handle, "avfilter_get_by_name") else { return true }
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
    #if os(iOS) || os(tvOS)
    public private(set) weak var attachedPiPDisplayLayer: AVSampleBufferDisplayLayer?
    private let pipSessionLock = NSLock()
    private nonisolated(unsafe) var _pipRenderSession: MPVPiPRenderSession?
    private static let pipTransitionQueueKey = DispatchSpecificKey<UInt8>()
    private let pipTransitionQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.orbiray.mpv-pip-transition", qos: .userInteractive)
        q.setSpecific(key: DynamicLibMPVDriver.pipTransitionQueueKey, value: 1)
        return q
    }()
    private let pipTransitionLock = NSLock()
    private nonisolated(unsafe) var pipTransitionGen: UInt64 = 0
    private nonisolated(unsafe) var isAppBackgroundedForPiP = false
    private var isPiPTransitioningToSW = false
    private var isExitingPiPRenderMode = false
    private var configuredBaselineHwdec: String = "videotoolbox"
    private var prePiPVid: String = "auto"
    private var prePiPHwdec: String = "videotoolbox"
    private var prePiPVO: String = "gpu-next"
    private var prePiPSwsFast: String = "no"
    private var prePiPSwsScaler: String = "bicubic"
    private var pendingRestoreMetalVOAfterPiP = false
    private var pipRestoreCheckToken: UInt64 = 0
    private var pipRevealPollTask: Task<Void, Never>?
    private var lastKnownSourceAspectRatio: CGFloat?
    private var lastKnownSourceFPS: Double?

    private nonisolated func currentPiPRenderSession() -> MPVPiPRenderSession? {
        pipSessionLock.withLock { _pipRenderSession }
    }

    private nonisolated func swapPiPRenderSession(_ newSession: MPVPiPRenderSession?) -> MPVPiPRenderSession? {
        pipSessionLock.withLock {
            let old = _pipRenderSession
            _pipRenderSession = newSession
            return old
        }
    }

    private nonisolated func drainPiPTransitionQueueIfSafe() {
        if DispatchQueue.getSpecific(key: DynamicLibMPVDriver.pipTransitionQueueKey) == nil {
            pipTransitionQueue.sync {}
        }
    }
    #endif
    public var onPiPDisplayLayerChange: (() -> Void)?
    public var onVideoAspectChange: ((CGFloat) -> Void)?
    public var isPiPRenderModeActive: Bool {
        #if os(iOS) || os(tvOS)
        return currentPiPRenderSession() != nil || isPiPTransitioningToSW
        #else
        return false
        #endif
    }
    public var sourceAspectRatio: CGFloat? { querySourceAspectRatio() }
    public var sourceColorSpace: MPVPiPColorSpace { querySourceColorSpace() }
    private var configuredVO: String = "gpu-next"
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
    public var onTuningChange: ((PlaybackTuning) -> Void)?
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

    private func hasAllLavfiFilters(in graph: String, sym: LibMPVDynamicSymbols) -> Bool {
        guard !graph.isEmpty else { return true }
        let pattern = #"lavfi=\[([^\]]+)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return true }
        let matches = regex.matches(in: graph, range: NSRange(graph.startIndex..., in: graph))
        for match in matches {
            guard let innerRange = Range(match.range(at: 1), in: graph) else { continue }
            let chain = String(graph[innerRange])
            for segment in chain.split(separator: ",") {
                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                let filterName = String(trimmed.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                if !filterName.isEmpty && !sym.hasFilter(filterName) {
                    record("滤镜未编译 · \(filterName)")
                    return false
                }
            }
        }
        return true
    }

    public func apply(_ next: PlaybackTuning, bestEffort: Bool = false) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        var effectiveNext = next
        if effectiveNext.secondary >= 0 {
            guard queryStringProperty("sid") != String(effectiveNext.secondary),
                  parseTrackList(ctx, sym: sym).1.contains(where: { $0.id == effectiveNext.secondary }) else { return false }
        }
        var rollback: [(String, String)] = []
        #if os(macOS)
        let currentSpdif = queryStringProperty("audio-spdif") ?? ""
        if effectiveNext.passthroughCodec == .none && !currentSpdif.isEmpty {
            // 先关闭直通，确保同一次 apply 可以顺利切换到带音频滤镜/EQ 的 PCM 输出。
            guard setProperty(ctx, sym: sym, key: "audio-spdif", value: "") >= 0 else { return false }
            rollback.append(("audio-spdif", currentSpdif))
        } else if !effectiveNext.audioGraph.isEmpty {
            if effectiveNext.passthroughCodec != .none || !currentSpdif.isEmpty {
                if bestEffort {
                    effectiveNext.passthroughCodec = .none
                    if !currentSpdif.isEmpty {
                        _ = setProperty(ctx, sym: sym, key: "audio-spdif", value: "")
                    }
                } else {
                    return false
                }
            }
        }
        #endif

        let videoW = Int(getDoubleProperty(ctx, sym: sym, key: "video-params/w") ?? 0)
        let videoH = Int(getDoubleProperty(ctx, sym: sym, key: "video-params/h") ?? 0)
        let effectiveW = videoW > 0 ? videoW : lastLoadedWidth
        let effectiveH = videoH > 0 ? videoH : lastLoadedHeight

        let oldProps = tuning.resolvedProperties(videoWidth: effectiveW, videoHeight: effectiveH)
        let newProps = effectiveNext.resolvedProperties(videoWidth: effectiveW, videoHeight: effectiveH)

        let fontChanged = tuning.subtitleFontFamily != effectiveNext.subtitleFontFamily
        if fontChanged {
            let oldCustomFont = !tuning.subtitleFontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let newCustomFont = !effectiveNext.subtitleFontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let fallbackProvider = Self.prepareSubtitleFontConfiguration().fontsDirectoryPath == nil ? "auto" : "none"
            let oldProvider = oldCustomFont ? "auto" : fallbackProvider
            let newProvider = newCustomFont ? "auto" : fallbackProvider
            if setProperty(ctx, sym: sym, key: "sub-font-provider", value: newProvider) >= 0 {
                rollback.append(("sub-font-provider", oldProvider))
            }
        }

        var geometryChanged = false
        for (old, new) in zip(oldProps, newProps) where old.1 != new.1 {
            if (new.0 == "vf" || new.0 == "af") && !hasAllLavfiFilters(in: new.1, sym: sym) {
                if bestEffort { continue }
                for (key, value) in rollback.reversed() { _ = setProperty(ctx, sym: sym, key: key, value: value) }
                return false
            }
            guard setProperty(ctx, sym: sym, key: new.0, value: new.1) >= 0 else {
                if bestEffort {
                    record("跳过不支持的调优项 · \(new.0)")
                    continue
                }
                for (key, value) in rollback.reversed() { _ = setProperty(ctx, sym: sym, key: key, value: value) }
                return false
            }
            if new.0 == "video-rotate" || new.0 == "video-crop" {
                geometryChanged = true
            }
            rollback.append(old)
        }

        #if os(macOS)
        let passthroughChanged = tuning.passthroughCodec != effectiveNext.passthroughCodec
        if passthroughChanged && effectiveNext.passthroughCodec != .none {
            let ok = applyPassthroughProperty(effectiveNext.passthroughCodec, audioGraphEmpty: effectiveNext.audioGraph.isEmpty)
            if !ok {
                if bestEffort {
                    effectiveNext.passthroughCodec = .none
                } else {
                    for (key, value) in rollback.reversed() { _ = setProperty(ctx, sym: sym, key: key, value: value) }
                    return false
                }
            }
        }
        let exclusiveChanged = tuning.exclusiveAudioOutput != effectiveNext.exclusiveAudioOutput
        if exclusiveChanged {
            let targetAO = effectiveNext.exclusiveAudioOutput ? "coreaudio_exclusive,coreaudio" : "coreaudio"
            if setProperty(ctx, sym: sym, key: "ao", value: targetAO) >= 0 {
                record(effectiveNext.exclusiveAudioOutput ? "已切换 CoreAudio 独占模式" : "已恢复标准 CoreAudio 输出")
            } else if !bestEffort {
                effectiveNext.exclusiveAudioOutput = tuning.exclusiveAudioOutput
            }
        }
        #endif

        let shadersChanged = tuning.enhancementPreset != effectiveNext.enhancementPreset
            || tuning.projectionMode != effectiveNext.projectionMode
            || tuning.vrYaw != effectiveNext.vrYaw
            || tuning.vrPitch != effectiveNext.vrPitch
            || tuning.vrFOV != effectiveNext.vrFOV
        tuning = effectiveNext
        if shadersChanged {
            let combined = MPVAdvancedConfigStore.shared.enabledShaderPaths + effectiveNext.builtInShaderPaths
            _ = applyGLSLShaders(combined)
        }
        onTuningChange?(effectiveNext)
        if geometryChanged {
            drainPendingEvents(ctx, sym: sym)
            updateVideoAspect()
        }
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
        requestPassthrough(enabled ? .ac3 : .none)
    }

    private func applyPassthroughProperty(_ codec: AudioPassthroughCodec, audioGraphEmpty: Bool) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        if codec != .none {
            guard audioGraphEmpty else { return false }
            if codec == .ac3 {
                guard queryStringProperty("audio-codec-name") == "ac3",
                      DigitalOutput.capabilities(device: queryStringProperty("audio-device") ?? "auto").ac3 else { return false }
            }
        }
        guard setProperty(ctx, sym: sym, key: "audio-spdif", value: codec.mpvSpdifValue) >= 0 else { return false }
        record(codec == .none ? "恢复 PCM 输出" : "请求音频直通 · \(codec.displayName)")
        return true
    }

    public func requestPassthrough(_ codec: AudioPassthroughCodec) -> Bool {
        guard applyPassthroughProperty(codec, audioGraphEmpty: tuning.audioGraph.isEmpty) else { return false }
        if tuning.passthroughCodec != codec {
            tuning.passthroughCodec = codec
            onTuningChange?(tuning)
        }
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
        if let spdif = queryStringProperty("audio-spdif"), !spdif.isEmpty, !requestPassthrough(.none) { return false }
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
        guard playing, !isPiPRenderModeActive else { resetSampling(); return }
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
    private var hasUserSeekPending = false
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
        #if os(iOS) || os(tvOS)
        pipRevealPollTask?.cancel()
        pipTransitionLock.withLock { pipTransitionGen &+= 1 }
        drainPiPTransitionQueueIfSafe()
        swapPiPRenderSession(nil)?.invalidateAndFreeSync()
        #endif
        if let sym = symbols, let h = mpvHandle {
            sym.terminateDestroy(h)
        }
        for file in transcodedSubtitleTempURLs { try? FileManager.default.removeItem(at: file) }
    }

    // SwiftUI can create the Metal view after the load task or an AVPlayer fallback.
    public func waitForSurface() async throws {
        guard !headlessMode, symbols != nil else { return }
        #if os(iOS) || os(tvOS)
        if UIApplication.shared.applicationState == .background || isBackgroundVideoSuspended || isPiPRenderModeActive {
            return
        }
        #endif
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
        #if os(iOS) || os(tvOS)
        let wasInPiPMode = isPiPRenderModeActive
        tearDownPiPRenderSessionBeforeDestroy()
        #endif
        if let existing = mpvHandle {
            sym.terminateDestroy(existing)
            mpvHandle = nil
            cleanupTranscodedSubtitles()
        }
        configuredVO = configuration.vo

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
        for (key, value) in tuning.properties where ["scale","secondary-sid","sub-border-size","deinterlace"].contains(key) {
            _ = setOption(ctx, sym: sym, key: key, value: value)
        }
        _ = setOption(ctx, sym: sym, key: "volume-max", value: "300")
        _ = setOption(ctx, sym: sym, key: "secondary-sub-pos", value: String(min(max(tuning.secondarySubtitlePos, 0), 100)))
        _ = setOption(ctx, sym: sym, key: "sub-margin-y", value: String(min(max(tuning.subtitleMarginY, 0), 120)))
        if isBackgroundVideoSuspended {
            _ = setOption(ctx, sym: sym, key: "vid", value: "no")
        }
        let codecs = PlaybackPolicy.hardwareCodecs
        let baselineHwdec = codecs.isEmpty ? "no" : configuration.hwdec
        #if os(iOS) || os(tvOS)
        configuredBaselineHwdec = baselineHwdec
        lastKnownSourceAspectRatio = nil
        lastKnownSourceFPS = nil
        #endif
        _ = setOption(ctx, sym: sym, key: "hwdec", value: baselineHwdec)
        let allowed = codecs.split(separator: ",").filter {
            UserDefaults.standard.string(forKey: "Orbiray.decoder." + $0) != "software"
        }.joined(separator: ",")
        _ = setOption(ctx, sym: sym, key: "hwdec-codecs", value: allowed.isEmpty ? "none" : allowed)
        _ = setOption(ctx, sym: sym, key: "hwdec-software-fallback", value: "1")
        // Negotiate PCM with the active audio device. Honor persisted multi-channel LPCM layout.
        _ = setOption(ctx, sym: sym, key: "audio-channels", value: AudioOutputChannelLayout.saved.mpvValue)
        #if os(macOS)
        let persistedTuning = PlaybackTuning.loadPersisted()
        if persistedTuning.exclusiveAudioOutput {
            _ = setOption(ctx, sym: sym, key: "ao", value: "coreaudio_exclusive,coreaudio")
        }
        #endif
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
        let configuredFont = tuning.subtitleFontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFont = configuredFont.isEmpty ? resolvedSubFont.familyName : configuredFont
        _ = setOption(ctx, sym: sym, key: "sub-ass", value: "yes")
        // Preserve authored ASS positioning, timing, animation and embedded font choices.
        _ = setOption(ctx, sym: sym, key: "sub-ass-override", value: "no")
        _ = setOption(ctx, sym: sym, key: "sub-font", value: activeFont)
        _ = setOption(ctx, sym: sym, key: "osd-font", value: resolvedSubFont.familyName)
        if let fontsDir = resolvedSubFont.fontsDirectoryPath {
            _ = setOption(ctx, sym: sym, key: "sub-fonts-dir", value: fontsDir)
        }
        // Keep embedded ASS fonts; enable CoreText font provider when user selects a custom system font.
        _ = setOption(ctx, sym: sym, key: "sub-font-provider", value: (resolvedSubFont.fontsDirectoryPath == nil || !configuredFont.isEmpty) ? "auto" : "none")
        _ = setOption(ctx, sym: sym, key: "sub-codepage", value: tuning.subtitleEncoding.mpvCodepage)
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
        _ = setOption(ctx, sym: sym, key: "screenshot-high-bit-depth", value: "yes")
        _ = setOption(ctx, sym: sym, key: "screenshot-tag-colorspace", value: "yes")
        // 应用已启用的自定义 GLSL 着色器 + 内置画质/投影着色器与安全过滤后的自定义 mpv.conf 选项
        let advConfig = MPVAdvancedConfigStore.shared
        let combinedShaders = (advConfig.enabledShaderPaths + tuning.builtInShaderPaths)
            .filter { FileManager.default.fileExists(atPath: $0) }
            .joined(separator: ":")
        if !combinedShaders.isEmpty {
            if setOption(ctx, sym: sym, key: "glsl-shaders", value: combinedShaders) < 0 {
                record("GLSL 着色器配置未生效")
            }
        }
        let customConf = advConfig.resolvedCustomMPVOptions()
        for warn in customConf.warnings {
            record("mpv.conf · " + warn)
        }
        for opt in customConf.options {
            if setOption(ctx, sym: sym, key: opt.key, value: opt.value) < 0 {
                record("mpv.conf 拒绝选项 · \(opt.key)=\(opt.value)")
            }
        }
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
        } else {
            #if os(iOS) || os(tvOS)
            let isAppBg = UIApplication.shared.applicationState == .background
            let deferMetalInit = isBackgroundVideoSuspended || wasInPiPMode || isAppBg
            if deferMetalInit {
                isBackgroundVideoSuspended = true
                pipTransitionLock.withLock { isAppBackgroundedForPiP = isAppBg }
                prePiPVO = configuration.vo.isEmpty ? "gpu-next" : configuration.vo
                prePiPHwdec = configuredBaselineHwdec
                prePiPVid = "auto"
                suspendedVideoTrackID = "auto"
                pendingRestoreMetalVOAfterPiP = true
                (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)
                _ = setOption(ctx, sym: sym, key: "vo", value: "null")
                _ = setOption(ctx, sym: sym, key: "vid", value: "no")
            } else if let layer = attachedMetalLayer {
                pipTransitionLock.withLock { isAppBackgroundedForPiP = false }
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
            #else
            if let layer = attachedMetalLayer {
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
            #endif
        }

        let initRC = sym.initialize(ctx)
        guard initRC >= 0 else {
            let errText = errorDescription(initRC, sym: sym)
            sym.terminateDestroy(ctx)
            throw PlayerError.loadFailed("mpv_initialize failed (\(initRC)): \(errText)")
        }

        self.mpvHandle = ctx
        resetPlaybackTrackingState()
        #if os(macOS)
        (attachedMetalLayer?.superlayer?.delegate as? MetalHostNSView)?.resetVideoAspect()
        #else
        attachedMetalHostUIView?.resetVideoAspect()
        #endif
    }

    public func attachMetalLayer(_ layer: CAMetalLayer) {
        let changed = (attachedMetalLayer !== layer)
        self.attachedMetalLayer = layer
        guard changed, !headlessMode, let sym = symbols, let ctx = mpvHandle else { return }
        #if os(iOS) || os(tvOS)
        if isPiPRenderModeActive { return }
        if pendingRestoreMetalVOAfterPiP {
            if UIApplication.shared.applicationState != .background {
                restoreMetalVOAfterPiP(ctx: ctx, sym: sym, smoothCrossfade: false)
            }
            return
        }
        if isBackgroundVideoSuspended || UIApplication.shared.applicationState == .background {
            return
        }
        pipTransitionLock.withLock { pipTransitionGen &+= 1 }
        drainPiPTransitionQueueIfSafe()
        #endif
        var rawPtr = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        _ = "wid".withCString { keyPtr in
            withUnsafeMutableBytes(of: &rawPtr) { buf in
                sym.setProperty(ctx, keyPtr, MPVFormat.int64.rawValue, buf.baseAddress)
            }
        }
        _ = setProperty(ctx, sym: sym, key: "gpu-context", value: "moltenvk")
        let targetVO = configuredVO.isEmpty ? "gpu-next" : configuredVO
        _ = setProperty(ctx, sym: sym, key: "vo", value: targetVO)
        if getStringProperty(ctx, sym: sym, key: "vid") == "no" {
            _ = setProperty(ctx, sym: sym, key: "vid", value: suspendedVideoTrackID ?? "auto")
            suspendedVideoTrackID = nil
        }
        updateVideoAspect()
    }

    public func detachMetalLayer(_ layer: CAMetalLayer) {
        guard attachedMetalLayer === layer else { return }
        #if os(iOS) || os(tvOS)
        pipRestoreCheckToken &+= 1
        pipRevealPollTask?.cancel()
        pipRevealPollTask = nil
        pipTransitionLock.withLock { pipTransitionGen &+= 1 }
        drainPiPTransitionQueueIfSafe()
        if !headlessMode, !isPiPRenderModeActive, let sym = symbols, let ctx = mpvHandle {
            if suspendedVideoTrackID == nil {
                let currentVid = getStringProperty(ctx, sym: sym, key: "vid") ?? "auto"
                suspendedVideoTrackID = (currentVid == "no" || currentVid.isEmpty) ? "auto" : currentVid
            }
            _ = setProperty(ctx, sym: sym, key: "vid", value: "no")
            _ = setProperty(ctx, sym: sym, key: "vo", value: "null")
            pendingRestoreMetalVOAfterPiP = true
        }
        #else
        if !headlessMode, let sym = symbols, let ctx = mpvHandle {
            _ = setProperty(ctx, sym: sym, key: "vid", value: "no")
            _ = setProperty(ctx, sym: sym, key: "vo", value: "null")
        }
        #endif
        attachedMetalLayer = nil
    }

    #if os(iOS) || os(tvOS)
    /// 在 `didEnterBackground` 同步等待正在进行的 `gpu-next -> libmpv` 切换卸载完 MoltenVK swapchain，
    /// 杜绝后台期间 `gpu-next` 仍向 Metal 提交 CommandBuffer 引发系统看门狗崩溃。
    public func ensureMetalStoppedForBackgroundSync() {
        pipTransitionLock.withLock {
            isAppBackgroundedForPiP = true
        }
        (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)
        if isPiPTransitioningToSW {
            drainPiPTransitionQueueIfSafe()
        }
    }

    private var attachedMetalHostUIView: MetalHostUIView? {
        // metalLayer 位于 MetalHostUIView.metalContainerView.layer 中
        if let containerView = attachedMetalLayer?.superlayer?.delegate as? UIView {
            if let host = containerView as? MetalHostUIView { return host }
            if let host = containerView.superview as? MetalHostUIView { return host }
        }
        return nil
    }

    public func attachPiPDisplayLayer(_ layer: AVSampleBufferDisplayLayer?) {
        guard attachedPiPDisplayLayer !== layer else { return }
        attachedPiPDisplayLayer = layer
        onPiPDisplayLayerChange?()
    }

    /// 切入 MPV 画中画纯 CPU 软渲染模式（`vo=libmpv` + `MPV_RENDER_API_TYPE_SW` + `bgr0` 完整字幕 + `fast-bilinear`）：
    /// - 全程将 MoltenVK 卸载与 `mpv_render_context_create` 移至后台串行 `pipTransitionQueue` 执行，
    ///   主线程零阻塞（<0.2ms 返回），让全屏切小窗的 120Hz 动画丝滑无卡顿；
    /// - 保留前台 `metalContainerView` 最后一帧直至 `pipDisplayLayer` 送出首帧真画面再隐藏，杜绝过渡闪黑。
    @discardableResult
    public func enterPiPSoftwareRenderMode() -> Bool {
        guard let sym = symbols, let ctx = mpvHandle, let pipLayer = attachedPiPDisplayLayer else {
            return false
        }
        if !isExitingPiPRenderMode, let existing = currentPiPRenderSession() {
            existing.updateColorSpace(querySourceColorSpace())
            existing.signalFrameUpdate(force: true)
            return true
        }
        if !isExitingPiPRenderMode && isPiPTransitioningToSW {
            return true
        }

        pipRestoreCheckToken &+= 1
        pipRevealPollTask?.cancel()
        pipRevealPollTask = nil
        isExitingPiPRenderMode = false
        isPiPTransitioningToSW = true

        let currentVid = suspendedVideoTrackID ?? getStringProperty(ctx, sym: sym, key: "vid") ?? "auto"
        prePiPVid = (currentVid == "no" || currentVid.isEmpty) ? "auto" : currentVid
        let currentHwdec = getStringProperty(ctx, sym: sym, key: "hwdec") ?? configuredBaselineHwdec
        if !currentHwdec.isEmpty && currentHwdec != "videotoolbox-copy" {
            prePiPHwdec = currentHwdec
        } else if prePiPHwdec.isEmpty || prePiPHwdec == "videotoolbox-copy" {
            prePiPHwdec = configuredBaselineHwdec
        }
        prePiPVO = configuredVO.isEmpty ? "gpu-next" : configuredVO
        let currentSwsFast = getStringProperty(ctx, sym: sym, key: "sws-fast")
        if let currentSwsFast, currentSwsFast != "yes" || prePiPSwsFast.isEmpty {
            prePiPSwsFast = currentSwsFast
        }
        let currentSwsScaler = getStringProperty(ctx, sym: sym, key: "sws-scaler")
        if let currentSwsScaler, currentSwsScaler != "fast-bilinear" || prePiPSwsScaler.isEmpty {
            prePiPSwsScaler = currentSwsScaler
        }
        pendingRestoreMetalVOAfterPiP = false
        suspendedVideoTrackID = nil
        isBackgroundVideoSuspended = false

        let aspect = querySourceAspectRatio() ?? lastKnownSourceAspectRatio ?? (16.0 / 9.0)
        lastKnownSourceAspectRatio = aspect
        let colorSpace = querySourceColorSpace()
        let liveFPS = getDoubleProperty(ctx, sym: sym, key: "container-fps")
            ?? getDoubleProperty(ctx, sym: sym, key: "estimated-vf-fps")
        let sourceFPS = liveFPS ?? lastKnownSourceFPS ?? 24.0
        if let liveFPS, liveFPS.isFinite, liveFPS > 0 {
            lastKnownSourceFPS = liveFPS
        }
        let targetVid = prePiPVid
        let targetPipHwdec = prePiPHwdec == "no" ? "no" : "videotoolbox-copy"
        let capturedTimebase = pipLayer.controlTimebase

        // 同步停止 Metal 采样，防止后台期间产生任何新的 Metal CommandBuffer。
        (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)

        let token: UInt64 = pipTransitionLock.withLock {
            pipTransitionGen &+= 1
            return pipTransitionGen
        }
        let rawCtxAddr = UInt(bitPattern: ctx)

        pipTransitionQueue.async { [weak self, weak pipLayer] in
            guard let self, let pipLayer else { return }
            guard self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
            guard let mpvPtr = OpaquePointer(bitPattern: rawCtxAddr) else { return }

            func setProp(_ k: String, _ v: String) {
                _ = k.withCString { kp in v.withCString { vp in sym.setPropertyString(mpvPtr, kp, vp) } }
            }

            // 1. 若前一次退出尚未完成（快速退小窗又重新进入），先安全释放残留 render session，再卸载 MoltenVK swapchain
            setProp("vid", "no")
            if let stale = self.swapPiPRenderSession(nil) {
                stale.invalidateAndFreeSync()
            }
            setProp("sws-fast", "yes")
            setProp("sws-scaler", "fast-bilinear")
            setProp("hwdec", targetPipHwdec)
            setProp("vo", "libmpv")

            guard self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }

            let created = MPVPiPRenderSession(
                mpvHandle: mpvPtr,
                symbols: sym,
                displayLayer: pipLayer,
                controlTimebase: capturedTimebase,
                aspectRatio: aspect,
                colorSpace: colorSpace,
                sourceFPS: sourceFPS,
                onFirstFrameRendered: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isPiPRenderModeActive, !self.isExitingPiPRenderMode else { return }
                        self.attachedMetalHostUIView?.setMetalLayerHiddenForPiP(true)
                    }
                }
            )

            guard let session = created else {
                Task { @MainActor [weak self] in
                    guard let self,
                          self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                    self.isPiPTransitioningToSW = false
                    if let ctx = self.mpvHandle, let sym = self.symbols {
                        _ = self.setProperty(ctx, sym: sym, key: "sws-fast", value: self.prePiPSwsFast)
                        _ = self.setProperty(ctx, sym: sym, key: "sws-scaler", value: self.prePiPSwsScaler)
                        let bg = self.pipTransitionLock.withLock { self.isAppBackgroundedForPiP }
                        if !bg && UIApplication.shared.applicationState != .background {
                            self.restoreMetalVOAfterPiP(ctx: ctx, sym: sym, smoothCrossfade: false)
                        } else {
                            self.isBackgroundVideoSuspended = true
                            self.suspendedVideoTrackID = self.prePiPVid
                            self.pendingRestoreMetalVOAfterPiP = true
                        }
                    }
                }
                return
            }

            // 挂载 session 之前再次核对代次，防止在创建期间已被退出/销毁
            let stillValid = self.pipTransitionLock.withLock { self.pipTransitionGen == token }
            guard stillValid else {
                session.invalidateAndFreeSync()
                return
            }

            if let previous = self.swapPiPRenderSession(session) {
                previous.invalidateAndFreeSync()
            }
            setProp("vid", targetVid)
            session.signalFrameUpdate(force: true)

            Task { @MainActor [weak self] in
                guard let self,
                      self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                self.isPiPTransitioningToSW = false
                // 保底 90ms 刷新一次（覆盖暂停态异步首帧解码）并隐藏 metal 层
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
                    guard let self,
                          self.pipTransitionLock.withLock({ self.pipTransitionGen == token }),
                          !self.isExitingPiPRenderMode,
                          let liveSession = self.currentPiPRenderSession() else { return }
                    liveSession.signalFrameUpdate(force: true)
                    self.attachedMetalHostUIView?.setMetalLayerHiddenForPiP(true)
                }
            }
        }
        return true
    }

    /// 退出 MPV 画中画软件渲染模式：
    /// - 全程将 `mpv_render_context_free` 与 MoltenVK `gpu-next` 重建移至 `pipTransitionQueue` 执行，主线程零卡顿；
    /// - 恢复前台期间保持底层 `pipDisplayLayer` 最后一帧画面可见，待 `CAMetalLayer` 首帧真正上屏后再平滑淡入，彻底消除黑屏与闪黑。
    public func exitPiPSoftwareRenderMode(isAppInBackground: Bool) {
        guard currentPiPRenderSession() != nil || isPiPTransitioningToSW else { return }
        isPiPTransitioningToSW = false
        isExitingPiPRenderMode = true
        pipRevealPollTask?.cancel()
        pipRevealPollTask = nil

        guard let sym = symbols, let ctx = mpvHandle else {
            tearDownPiPRenderSessionBeforeDestroy()
            return
        }

        let effectiveBackground = isAppInBackground || UIApplication.shared.applicationState == .background
        let token: UInt64 = pipTransitionLock.withLock {
            pipTransitionGen &+= 1
            if effectiveBackground {
                isAppBackgroundedForPiP = true
            }
            return pipTransitionGen
        }
        let restoreSwsFast = prePiPSwsFast
        let restoreSwsScaler = prePiPSwsScaler
        let restoreHwdec = prePiPHwdec
        let restoreVO = prePiPVO
        let restoreVid = suspendedVideoTrackID ?? prePiPVid
        let rawCtxAddr = UInt(bitPattern: ctx)

        if effectiveBackground {
            isBackgroundVideoSuspended = true
            suspendedVideoTrackID = restoreVid
            pendingRestoreMetalVOAfterPiP = true
            (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)
            attachedMetalHostUIView?.setMetalLayerHiddenForPiP(true)
            pipTransitionQueue.async { [weak self] in
                guard let self,
                      self.pipTransitionLock.withLock({ self.pipTransitionGen == token }),
                      let mpvPtr = OpaquePointer(bitPattern: rawCtxAddr) else { return }
                func setProp(_ k: String, _ v: String) {
                    _ = k.withCString { kp in v.withCString { vp in sym.setPropertyString(mpvPtr, kp, vp) } }
                }
                setProp("vid", "no")
                if let session = self.swapPiPRenderSession(nil) {
                    session.invalidateAndFreeSync()
                }
                setProp("sws-fast", restoreSwsFast)
                setProp("sws-scaler", restoreSwsScaler)
                setProp("hwdec", restoreHwdec)
                setProp("vo", "null")

                Task { @MainActor [weak self] in
                    guard let self,
                          self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                    self.isExitingPiPRenderMode = false
                    // 若用户在后台退小窗执行期间已回到前台，立即衔接恢复 Metal `gpu-next`，杜绝永久黑屏。
                    if !self.isBackgroundVideoSuspended,
                       UIApplication.shared.applicationState != .background,
                       self.pendingRestoreMetalVOAfterPiP,
                       let ctx = self.mpvHandle, let sym = self.symbols {
                        self.restoreMetalVOAfterPiP(ctx: ctx, sym: sym, smoothCrossfade: true)
                    }
                }
            }
            return
        }

        pendingRestoreMetalVOAfterPiP = false
        isBackgroundVideoSuspended = false
        suspendedVideoTrackID = nil
        pipTransitionLock.withLock { isAppBackgroundedForPiP = false }
        pipRestoreCheckToken &+= 1
        let checkToken = pipRestoreCheckToken
        let baselineFrames = presentedFrames ?? 0

        // 先保持 metalContainerView.alpha = 0（底层 pipDisplayLayer 继续显示最后一帧视频），同时恢复 drawableSize
        (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(false)
        attachedMetalHostUIView?.prepareMetalLayerForForegroundRestore(revealImmediately: false)
        let retainedMetalLayer: CAMetalLayer? = attachedMetalLayer

        pipTransitionQueue.async { [weak self] in
            guard let self else { return }
            guard self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
            guard let mpvPtr = OpaquePointer(bitPattern: rawCtxAddr) else { return }

            func setProp(_ k: String, _ v: String) {
                _ = k.withCString { kp in v.withCString { vp in sym.setPropertyString(mpvPtr, kp, vp) } }
            }

            setProp("vid", "no")
            if let session = self.swapPiPRenderSession(nil) {
                session.invalidateAndFreeSync()
            }
            setProp("sws-fast", restoreSwsFast)
            setProp("sws-scaler", restoreSwsScaler)

            let abortedOrBackgrounded = self.pipTransitionLock.withLock {
                self.pipTransitionGen != token || self.isAppBackgroundedForPiP
            }
            if abortedOrBackgrounded {
                if self.pipTransitionLock.withLock({ self.isAppBackgroundedForPiP && self.pipTransitionGen == token }) {
                    setProp("hwdec", restoreHwdec)
                    setProp("vo", "null")
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                        self.isExitingPiPRenderMode = false
                        self.isBackgroundVideoSuspended = true
                        self.suspendedVideoTrackID = restoreVid
                        self.pendingRestoreMetalVOAfterPiP = true
                    }
                }
                return
            }

            guard let metalLayer = retainedMetalLayer else {
                setProp("vo", "null")
                Task { @MainActor [weak self] in
                    guard let self,
                          self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                    self.isExitingPiPRenderMode = false
                    self.suspendedVideoTrackID = restoreVid
                    self.pendingRestoreMetalVOAfterPiP = true
                }
                return
            }

            withExtendedLifetime(metalLayer) {
                var rawPtr = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
                _ = "wid".withCString { keyPtr in
                    withUnsafeMutableBytes(of: &rawPtr) { buf in
                        sym.setProperty(mpvPtr, keyPtr, MPVFormat.int64.rawValue, buf.baseAddress)
                    }
                }
                setProp("gpu-context", "moltenvk")
                setProp("hwdec", restoreHwdec)
                setProp("vo", restoreVO)
                setProp("vid", restoreVid)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) {
                    self.isExitingPiPRenderMode = false
                }
                guard self.pipRestoreCheckToken == checkToken,
                      !self.isPiPRenderModeActive,
                      !self.isBackgroundVideoSuspended else { return }
                self.updateVideoAspect()
                self.scheduleSmoothMetalRevealAfterPiP(checkToken: checkToken, baselineFrames: baselineFrames)
            }
        }
    }

    public func kickPiPRenderFrame() {
        currentPiPRenderSession()?.signalFrameUpdate(force: true)
    }

    private func restoreMetalVOAfterPiP(ctx: OpaquePointer, sym: LibMPVDynamicSymbols, smoothCrossfade: Bool = true) {
        guard UIApplication.shared.applicationState != .background else {
            pendingRestoreMetalVOAfterPiP = true
            isBackgroundVideoSuspended = true
            return
        }
        pendingRestoreMetalVOAfterPiP = false
        isBackgroundVideoSuspended = false
        let restoreVid = suspendedVideoTrackID ?? prePiPVid
        suspendedVideoTrackID = nil
        pipRestoreCheckToken &+= 1
        let checkToken = pipRestoreCheckToken
        let baselineFrames = presentedFrames ?? 0

        (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(false)
        if let host = attachedMetalHostUIView {
            host.prepareMetalLayerForForegroundRestore(revealImmediately: !smoothCrossfade)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            attachedMetalLayer?.isHidden = false
            CATransaction.commit()
        }

        let token: UInt64 = pipTransitionLock.withLock {
            isAppBackgroundedForPiP = false
            pipTransitionGen &+= 1
            return pipTransitionGen
        }
        let restoreHwdec = prePiPHwdec
        let restoreVO = prePiPVO
        let rawCtxAddr = UInt(bitPattern: ctx)
        let retainedMetalLayer: CAMetalLayer? = attachedMetalLayer

        pipTransitionQueue.async { [weak self] in
            guard let self,
                  self.pipTransitionLock.withLock({ self.pipTransitionGen == token && !self.isAppBackgroundedForPiP }),
                  let mpvPtr = OpaquePointer(bitPattern: rawCtxAddr) else { return }
            func setProp(_ k: String, _ v: String) {
                _ = k.withCString { kp in v.withCString { vp in sym.setPropertyString(mpvPtr, kp, vp) } }
            }
            guard let metalLayer = retainedMetalLayer else {
                setProp("vo", "null")
                Task { @MainActor [weak self] in
                    guard let self,
                          self.pipTransitionLock.withLock({ self.pipTransitionGen == token }) else { return }
                    self.suspendedVideoTrackID = restoreVid
                    self.pendingRestoreMetalVOAfterPiP = true
                }
                return
            }
            withExtendedLifetime(metalLayer) {
                var rawPtr = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
                _ = "wid".withCString { keyPtr in
                    withUnsafeMutableBytes(of: &rawPtr) { buf in
                        sym.setProperty(mpvPtr, keyPtr, MPVFormat.int64.rawValue, buf.baseAddress)
                    }
                }
                setProp("gpu-context", "moltenvk")
                setProp("hwdec", restoreHwdec)
                setProp("vo", restoreVO)
                setProp("vid", restoreVid)
            }

            Task { @MainActor [weak self] in
                guard let self,
                      self.pipRestoreCheckToken == checkToken,
                      !self.isPiPRenderModeActive,
                      !self.isBackgroundVideoSuspended else { return }
                self.updateVideoAspect()
                self.scheduleSmoothMetalRevealAfterPiP(checkToken: checkToken, baselineFrames: baselineFrames)
            }
        }
    }

    /// 轮询等待 `CAMetalLayer` 真正输出首帧后平滑淡入顶层 `metalContainerView`（暂停态或长 GOP 超 140ms 自动补一次精确刷新），
    /// 让小窗切全屏过渡零闪黑、零主线程卡顿。
    private func scheduleSmoothMetalRevealAfterPiP(checkToken: UInt64, baselineFrames: Int) {
        pipRevealPollTask?.cancel()
        pipRevealPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var nudgedSeek = false
            @MainActor func nudgeIfSeekable() {
                guard !nudgedSeek,
                      !self.isBackgroundVideoSuspended,
                      let sym = self.symbols, let ctx = self.mpvHandle,
                      self.queryStringProperty("seekable") == "yes",
                      let pos = self.queryCurrentTime(), pos.isFinite else { return }
                nudgedSeek = true
                self.isSeekPending = true
                self.lastSeekUptime = ProcessInfo.processInfo.systemUptime
                _ = self.runCommand(ctx, sym: sym, args: ["seek", String(format: "%.3f", pos), "absolute+exact"])
            }
            if let sym = self.symbols, let ctx = self.mpvHandle, self.getFlagProperty(ctx, sym: sym, key: "pause") {
                nudgeIfSeekable()
            }
            for step in 0..<28 {
                if Task.isCancelled { return }
                guard self.pipRestoreCheckToken == checkToken,
                      !self.isPiPRenderModeActive,
                      !self.isBackgroundVideoSuspended else { return }
                if (self.presentedFrames ?? 0) > baselineFrames {
                    self.attachedMetalHostUIView?.revealMetalLayerSmoothly()
                    self.updateVideoAspect()
                    return
                }
                if step == 9 {
                    nudgeIfSeekable()
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard self.pipRestoreCheckToken == checkToken,
                  !self.isPiPRenderModeActive,
                  !self.isBackgroundVideoSuspended else { return }
            self.attachedMetalHostUIView?.revealMetalLayerSmoothly()
            self.updateVideoAspect()
        }
    }

    private func tearDownPiPRenderSessionBeforeDestroy() {
        pipRestoreCheckToken &+= 1
        pipRevealPollTask?.cancel()
        pipRevealPollTask = nil
        isPiPTransitioningToSW = false
        isExitingPiPRenderMode = false
        pipTransitionLock.withLock { pipTransitionGen &+= 1 }
        drainPiPTransitionQueueIfSafe()
        let session = swapPiPRenderSession(nil)
        if let sym = symbols, let ctx = mpvHandle, session != nil {
            _ = setProperty(ctx, sym: sym, key: "vid", value: "no")
        }
        session?.invalidateAndFreeSync()
        pendingRestoreMetalVOAfterPiP = false
        attachedMetalHostUIView?.setMetalLayerHiddenForPiP(false)
    }
    #endif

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
            let fields = headers.map { "\($0.key): \($0.value)" }
            if !setStringListProperty(ctx, sym: sym, key: "http-header-fields", values: fields) {
                let joined = fields.joined(separator: ",")
                _ = setOption(ctx, sym: sym, key: "http-header-fields", value: joined)
            }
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
        drainPendingEvents(ctx, sym: sym)
        let mpvSeeking = getFlagProperty(ctx, sym: sym, key: "seeking")
        if hasUserSeekPending {
            let elapsedSinceSeek = ProcessInfo.processInfo.systemUptime - lastSeekUptime
            if mpvSeeking || elapsedSinceSeek < 0.45 {
                return lastObservedTimePos
            }
            hasUserSeekPending = false
            isSeekPending = false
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
            hasUserSeekPending = false
        }

        let pausedForCache = getFlagProperty(ctx, sym: sym, key: "paused-for-cache")
        let coreIdle = getFlagProperty(ctx, sym: sym, key: "core-idle")
        let eofReached = getFlagProperty(ctx, sym: sym, key: "eof-reached")
        let idleActive = getFlagProperty(ctx, sym: sym, key: "idle-active")

        let liveTime = getDoubleProperty(ctx, sym: sym, key: "time-pos")
        if let liveTime, liveTime.isFinite, liveTime >= 0,
           !(hasUserSeekPending && (mpvSeeking || (ProcessInfo.processInfo.systemUptime - lastSeekUptime) < 0.45)) {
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

    /// 汇总当前视频帧率与色域/动态范围元数据，供 tvOS `AVDisplayManager.preferredDisplayCriteria` 自动匹配 HDMI 模式。
    public func queryDisplayMatchTarget() -> DisplayMatchTarget? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        let fps = getDoubleProperty(ctx, sym: sym, key: "container-fps")
            ?? getDoubleProperty(ctx, sym: sym, key: "estimated-vf-fps")
            ?? 0
        guard fps > 0 else { return nil }
        let primaries = getStringProperty(ctx, sym: sym, key: "video-params/primaries")
        let gamma = getStringProperty(ctx, sym: sym, key: "video-params/gamma")
        let dvProfile = getDoubleProperty(ctx, sym: sym, key: "video-params/dv-profile").map(Int.init)
            ?? (getStringProperty(ctx, sym: sym, key: "video-params/dolby-vision") == "yes" ? 8 : nil)
        let w = Int32(max(16, Int(getDoubleProperty(ctx, sym: sym, key: "video-params/w") ?? Double(lastLoadedWidth))))
        let h = Int32(max(16, Int(getDoubleProperty(ctx, sym: sym, key: "video-params/h") ?? Double(lastLoadedHeight))))
        return TVDisplayCriteriaPolicy.resolve(
            fps: fps,
            primaries: primaries,
            gamma: gamma,
            dolbyVisionProfile: dvProfile,
            width: w,
            height: h
        )
    }

    private func querySourceAspectRatio() -> CGFloat? {
        guard let sym = symbols, let ctx = mpvHandle else { return nil }
        // 优先读取经裁剪/旋转后的输出画幅比例 `video-out-params/*`
        if let outAspect = getDoubleProperty(ctx, sym: sym, key: "video-out-params/aspect"), outAspect.isFinite, outAspect > 0 {
            return CGFloat(outAspect)
        }
        if let odw = getDoubleProperty(ctx, sym: sym, key: "video-out-params/dw"),
           let odh = getDoubleProperty(ctx, sym: sym, key: "video-out-params/dh"),
           odw > 0, odh > 0 {
            return CGFloat(odw / odh)
        }
        let rotate = Int((getDoubleProperty(ctx, sym: sym, key: "video-params/rotate") ?? 0).rounded())
        let isQuarterTurn = abs(rotate) % 180 == 90
        if let aspect = getDoubleProperty(ctx, sym: sym, key: "video-params/aspect"), aspect.isFinite, aspect > 0 {
            return CGFloat(isQuarterTurn ? (1.0 / aspect) : aspect)
        }
        if let dw = getDoubleProperty(ctx, sym: sym, key: "video-params/dw"),
           let dh = getDoubleProperty(ctx, sym: sym, key: "video-params/dh"),
           dw > 0, dh > 0 {
            return CGFloat(isQuarterTurn ? (dh / dw) : (dw / dh))
        }
        if let size = queryPresentationSize() {
            return size.width / size.height
        }
        return nil
    }

    private func querySourceColorSpace() -> MPVPiPColorSpace {
        guard let sym = symbols, let ctx = mpvHandle else { return .sdr709 }
        let primaries = getStringProperty(ctx, sym: sym, key: "video-params/primaries")
        let gamma = getStringProperty(ctx, sym: sym, key: "video-params/gamma")
        return MPVPiPColorSpace.from(primaries: primaries, gamma: gamma)
    }

    private func updateVideoAspect() {
        guard let aspect = querySourceAspectRatio() else { return }
        #if os(macOS)
        if let view = attachedMetalLayer?.superlayer?.delegate as? MetalHostNSView {
            view.setVideoAspect(aspect)
        }
        #else
        lastKnownSourceAspectRatio = aspect
        if let sym = symbols, let ctx = mpvHandle,
           let fps = getDoubleProperty(ctx, sym: sym, key: "container-fps")
            ?? getDoubleProperty(ctx, sym: sym, key: "estimated-vf-fps"),
           fps.isFinite, fps > 0 {
            lastKnownSourceFPS = fps
        }
        attachedMetalHostUIView?.setVideoAspect(aspect)
        currentPiPRenderSession()?.updateColorSpace(querySourceColorSpace())
        #endif
        onVideoAspectChange?(aspect)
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
                if ev.eventId == MPVEventID.playbackRestart.rawValue {
                    isSeekPending = false
                    hasUserSeekPending = false
                }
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

    private var suspendedVideoTrackID: String?
    private var isBackgroundVideoSuspended: Bool = false

    /// iOS / tvOS 进入后台前暂停 MPV 视频渲染（`vid=no`），避免后台提交 Metal CommandBuffer 导致系统终止或回前台黑屏；
    /// 若已进入纯 CPU 画中画软渲染模式，则保持视频帧推送到 `AVSampleBufferDisplayLayer`，仅挂起 Metal 层采样。
    public func setVideoOutputSuspended(_ suspended: Bool) {
        #if os(iOS) || os(tvOS)
        if !suspended && UIApplication.shared.applicationState == .background {
            return
        }
        pipTransitionLock.withLock {
            isAppBackgroundedForPiP = suspended
        }
        if suspended {
            pipRevealPollTask?.cancel()
            pipRevealPollTask = nil
            if isPiPRenderModeActive {
                (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)
                return
            }
            if isExitingPiPRenderMode {
                isBackgroundVideoSuspended = true
                pendingRestoreMetalVOAfterPiP = true
                (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(true)
                return
            }
            pipRestoreCheckToken &+= 1
            pipTransitionLock.withLock { pipTransitionGen &+= 1 }
        } else {
            if isPiPRenderModeActive {
                // 仍在系统画中画中回到前台，维持软渲染直至 PiP 真正退出
                return
            }
            if isExitingPiPRenderMode {
                // 后台退小窗尚未完成时回到前台：清除挂起标记，由退出完成回调无缝恢复 Metal `gpu-next`。
                isBackgroundVideoSuspended = false
                return
            }
        }
        #endif
        isBackgroundVideoSuspended = suspended
        (attachedMetalLayer as? PlaybackMetalLayer)?.setBackgroundSuspended(suspended)
        guard let sym = symbols, let ctx = mpvHandle else { return }
        if suspended {
            guard suspendedVideoTrackID == nil else { return }
            let currentVid = getStringProperty(ctx, sym: sym, key: "vid") ?? "auto"
            guard currentVid != "no" else {
                suspendedVideoTrackID = "auto"
                return
            }
            suspendedVideoTrackID = currentVid
            _ = setProperty(ctx, sym: sym, key: "vid", value: "no")
        } else {
            #if os(iOS) || os(tvOS)
            if pendingRestoreMetalVOAfterPiP {
                restoreMetalVOAfterPiP(ctx: ctx, sym: sym)
                return
            }
            #endif
            let restoreVid = suspendedVideoTrackID ?? "auto"
            suspendedVideoTrackID = nil
            let wasVidDisabled = getStringProperty(ctx, sym: sym, key: "vid") == "no"
            if wasVidDisabled {
                _ = setProperty(ctx, sym: sym, key: "vid", value: restoreVid)
            }
            #if os(iOS) || os(tvOS)
            attachedMetalHostUIView?.setMetalLayerHiddenForPiP(false)
            if wasVidDisabled,
               getFlagProperty(ctx, sym: sym, key: "pause"),
               queryStringProperty("seekable") == "yes",
               let livePos = getDoubleProperty(ctx, sym: sym, key: "time-pos"),
               livePos.isFinite, livePos >= 0 {
                _ = runCommand(ctx, sym: sym, args: ["seek", String(format: "%.3f", livePos), "absolute+exact"])
            }
            #else
            attachedMetalLayer?.isHidden = false
            #endif
            updateVideoAspect()
        }
    }

    private func resetPlaybackTrackingState() {
        currentPlaylistEntryId = 0
        pendingEndFileEvent = nil
        isSeekPending = false
        hasUserSeekPending = false
        lastSeekUptime = 0
        lastObservedTimePos = nil
        lastObservedDuration = nil
        suspendedVideoTrackID = isBackgroundVideoSuspended ? "auto" : nil
    }

    public func setPaused(_ paused: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        resetSampling()
        _ = setProperty(ctx, sym: sym, key: "pause", value: paused ? "yes" : "no")
    }

    public func seek(to seconds: Double, exact: Bool) {
        guard seconds.isFinite, let sym = symbols, let ctx = mpvHandle else { return }
        resetSampling()
        pendingEndFileEvent = nil
        // 先排空旧事件，防止上一次 seek 残留的 PLAYBACK_RESTART 提前清除本次 seek 保护。
        drainPendingEvents(ctx, sym: sym)
        let mode = exact ? "absolute+exact" : "absolute+keyframes"
        let rc = runCommand(ctx, sym: sym, args: ["seek", String(format: "%.3f", max(0, seconds)), mode])
        if rc >= 0 {
            isSeekPending = true
            hasUserSeekPending = true
            lastSeekUptime = ProcessInfo.processInfo.systemUptime
            lastObservedTimePos = max(0, seconds)
        }
    }

    public func setRate(_ rate: Float) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "speed", value: String(format: "%.3f", rate))
    }

    public func queryIsBuffering() -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        let pausedForCache = getFlagProperty(ctx, sym: sym, key: "paused-for-cache")
        let paused = getFlagProperty(ctx, sym: sym, key: "pause")
        let eofReached = getFlagProperty(ctx, sym: sym, key: "eof-reached")
        let idleActive = getFlagProperty(ctx, sym: sym, key: "idle-active")
        return pausedForCache && !paused && !eofReached && !idleActive
    }

    public func queryChapters() -> [MediaChapter] {
        guard let sym = symbols, let ctx = mpvHandle,
              let countStr = getStringProperty(ctx, sym: sym, key: "chapter-list/count"),
              let count = Int(countStr), count > 0 else {
            return []
        }
        let capped = min(count, 256)
        var raw: [(title: String, start: Double)] = []
        raw.reserveCapacity(capped)
        for idx in 0..<capped {
            guard let time = getDoubleProperty(ctx, sym: sym, key: "chapter-list/\(idx)/time"),
                  time.isFinite, time >= 0 else { continue }
            let rawTitle = getStringProperty(ctx, sym: sym, key: "chapter-list/\(idx)/title")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false) ? rawTitle! : uiText("章节 \(idx + 1)", "Chapter \(idx + 1)")
            raw.append((title, time))
        }
        raw.sort { $0.start < $1.start }
        let totalDuration = lastObservedDuration
        return raw.enumerated().map { idx, item in
            let nextStart = idx + 1 < raw.count ? raw[idx + 1].start : totalDuration
            return MediaChapter(id: idx, title: item.title, startTime: item.start, endTime: nextStart)
        }
    }

    public func setVideoAspectMode(_ mode: VideoAspectMode) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "panscan", value: "0")
        _ = setProperty(ctx, sym: sym, key: "keepaspect", value: mode == .stretch ? "no" : "yes")
        _ = setProperty(ctx, sym: sym, key: "video-aspect-override", value: mode.mpvAspectOverride)
        #if os(macOS)
        if let view = attachedMetalLayer?.superlayer?.delegate as? MetalHostNSView {
            view.setAspectMode(mode)
        }
        #else
        attachedMetalHostUIView?.setAspectMode(mode)
        #endif
    }

    public func frameStep() {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = runCommand(ctx, sym: sym, args: ["frame-step"])
    }

    public func frameBackStep() {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = runCommand(ctx, sym: sym, args: ["frame-back-step"])
    }

    @discardableResult
    public func seekSubtitle(delta: Int) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle, delta != 0 else { return false }
        let ok = runCommand(ctx, sym: sym, args: ["sub-seek", String(delta)]) >= 0
        if ok {
            resetSampling()
            pendingEndFileEvent = nil
            isSeekPending = true
            hasUserSeekPending = false
            lastSeekUptime = ProcessInfo.processInfo.systemUptime
            drainPendingEvents(ctx, sym: sym)
            if !getFlagProperty(ctx, sym: sym, key: "seeking"),
               let live = getDoubleProperty(ctx, sym: sym, key: "time-pos"),
               live.isFinite, live >= 0 {
                lastObservedTimePos = live
            }
        }
        return ok
    }

    public func queryTracks() -> (audio: [MediaTrack], subtitles: [MediaTrack]) {
        guard let sym = symbols, let ctx = mpvHandle else { return ([], []) }
        return parseTrackList(ctx, sym: sym)
    }

    public func queryCurrentSubtitleWindow() -> (text: String, start: Double, end: Double)? {
        guard let sym = symbols, let ctx = mpvHandle,
              let text = getStringProperty(ctx, sym: sym, key: "sub-text")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              let start = getDoubleProperty(ctx, sym: sym, key: "sub-start"),
              let end = getDoubleProperty(ctx, sym: sym, key: "sub-end"),
              start.isFinite, end.isFinite, end > start else {
            return nil
        }
        return (text, max(0, start), end)
    }

    public func queryDiscTitles() -> [DiscTitleItem] {
        guard let sym = symbols, let ctx = mpvHandle,
              let countStr = getStringProperty(ctx, sym: sym, key: "disc-titles/count"),
              let count = Int(countStr), count > 0 else {
            return []
        }
        let capped = min(count, 128)
        return (0..<capped).map { idx in
            let len = getDoubleProperty(ctx, sym: sym, key: "disc-titles/\(idx)/length") ?? 0
            return DiscTitleItem(id: idx, duration: len)
        }
    }

    @discardableResult
    public func selectDiscTitle(index: Int) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle, index >= 0 else { return false }
        return setProperty(ctx, sym: sym, key: "disc-title", value: String(index)) >= 0
    }

    public func queryMediaContext(url: URL) -> PlaybackMediaContext {
        guard let sym = symbols, let ctx = mpvHandle else {
            return PlaybackMediaContext(width: 0, height: 0, fps: 0, isHDR: false, fileExtension: url.pathExtension, filename: url.lastPathComponent)
        }
        let w = Int(getDoubleProperty(ctx, sym: sym, key: "video-params/w") ?? Double(lastLoadedWidth))
        let h = Int(getDoubleProperty(ctx, sym: sym, key: "video-params/h") ?? Double(lastLoadedHeight))
        let fps = getDoubleProperty(ctx, sym: sym, key: "container-fps") ?? 0
        let gamma = (getStringProperty(ctx, sym: sym, key: "video-params/gamma") ?? "").lowercased()
        let isHDR = gamma == "pq" || gamma == "st2084" || gamma == "hlg" || gamma == "arib-std-b67"
        return PlaybackMediaContext(width: w, height: h, fps: fps, isHDR: isHDR, fileExtension: url.pathExtension, filename: url.lastPathComponent)
    }

    private struct MPVNodeRaw {
        var value: UInt = 0
        var format: Int32 = 0
    }

    private struct MPVNodeListRaw {
        var count: Int32 = 0
        var values: UnsafeMutablePointer<MPVNodeRaw>?
        var keys: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    }

    public private(set) var lastScreenshotError: String?
    public private(set) var lastCapturedScreenshotInfo: ScreenshotImageInfo?

    private static func parseMPVCropRect(_ raw: String?) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        // 标准 mpv video-crop 语法：`WxH+X+Y`
        let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let dims = parts[0].split(separator: "x")
        guard dims.count == 2,
              let w = Int(dims[0]), let h = Int(dims[1]),
              let x = Int(parts[1]), let y = Int(parts[2]),
              w > 0, h > 0, x >= 0, y >= 0 else {
            return nil
        }
        return (x, y, w, h)
    }

    private func invokeScreenshotRawNode(
        ctx: OpaquePointer,
        sym: LibMPVDynamicSymbols,
        fnCmdNode: LibMPVDynamicSymbols.FnCommandNode,
        fnFreeNode: LibMPVDynamicSymbols.FnFreeNodeContents,
        flag: String,
        pixelFormat: String?,
        colorSpace: CGColorSpace,
        rotateDegrees: Int,
        cropRect: (x: Int, y: Int, w: Int, h: Int)?
    ) -> (rc: Int32, image: CGImage?, format: String, width: Int, height: Int) {
        var rawArgs = ["screenshot-raw", flag]
        if let pixelFormat {
            rawArgs.append(pixelFormat)
        }
        let cStrings: [UnsafeMutablePointer<CChar>?] = rawArgs.map { strdup($0) }
        defer {
            for p in cStrings where p != nil { Darwin.free(p) }
        }
        var elements: [MPVNodeRaw] = cStrings.map {
            MPVNodeRaw(value: UInt(bitPattern: $0), format: 1) // MPV_FORMAT_STRING
        }
        var result = MPVNodeRaw()
        let rc: Int32 = elements.withUnsafeMutableBufferPointer { elemBuf in
            var list = MPVNodeListRaw(count: Int32(elemBuf.count), values: elemBuf.baseAddress, keys: nil)
            return withUnsafeMutablePointer(to: &list) { listPtr in
                var argsNode = MPVNodeRaw(value: UInt(bitPattern: listPtr), format: 7) // MPV_FORMAT_NODE_ARRAY
                return withUnsafeMutablePointer(to: &argsNode) { argsPtr in
                    withUnsafeMutablePointer(to: &result) { resPtr in
                        fnCmdNode(ctx, UnsafeMutableRawPointer(argsPtr), UnsafeMutableRawPointer(resPtr))
                    }
                }
            }
        }
        defer {
            withUnsafeMutablePointer(to: &result) { resPtr in
                fnFreeNode(UnsafeMutableRawPointer(resPtr))
            }
        }
        guard rc >= 0 else {
            return (rc, nil, "", 0, 0)
        }
        let parsed = withUnsafePointer(to: &result) { resPtr in
            FrameProbe.makeCGImage(
                from: UnsafeRawPointer(resPtr),
                colorSpace: colorSpace,
                rotateDegrees: rotateDegrees,
                cropRect: cropRect
            )
        }
        return (rc, parsed.image, parsed.format, parsed.width, parsed.height)
    }

    /// 通过 `mpv_command_node(["screenshot-raw", flags, "rgba64"])` 无损读取 16-bit 原始帧为 `CGImage`：
    /// - 强制优先 `rgba64`（每通道 16-bit）保留全部 10-bit/12-bit/YCbCr 解码精度；
    /// - 对 HDR（PQ/HLG）与广色域（BT.2020/Display P3）源自动启用 `screenshot-sw=yes` 绕过 `gpu-next` SDR 色调映射与色域裁切，
    ///   并附加无插值像素置换旋转与裁剪，最后精确标注原生 `CGColorSpace`（生成标准 `cICP` + ICC 元数据）；
    /// - 对 Dolby Vision（`colormatrix=dolbyvision`）使用 `gpu-next` 重塑以避免紫绿偏色。
    public func captureRawScreenshot(includeSubtitles: Bool) -> CGImage? {
        lastScreenshotError = nil
        lastCapturedScreenshotInfo = nil
        guard let sym = symbols, let ctx = mpvHandle,
              let fnCmdNode = sym.commandNode,
              let fnFreeNode = sym.freeNodeContents else {
            lastScreenshotError = "MPV 未就绪或缺少 screenshot-raw 符号"
            return nil
        }

        let primaries = getStringProperty(ctx, sym: sym, key: "video-out-params/primaries")
            ?? getStringProperty(ctx, sym: sym, key: "video-params/primaries")
        let gamma = getStringProperty(ctx, sym: sym, key: "video-out-params/gamma")
            ?? getStringProperty(ctx, sym: sym, key: "video-params/gamma")
        let colormatrix = getStringProperty(ctx, sym: sym, key: "video-out-params/colormatrix")
            ?? getStringProperty(ctx, sym: sym, key: "video-params/colormatrix")
        let rotate = Int((getDoubleProperty(ctx, sym: sym, key: "video-out-params/rotate")
            ?? getDoubleProperty(ctx, sym: sym, key: "video-params/rotate") ?? 0).rounded())
        let activeCropRaw = getStringProperty(ctx, sym: sym, key: "video-crop")

        let lowerP = primaries?.lowercased() ?? ""
        let lowerG = gamma?.lowercased() ?? ""
        let lowerM = colormatrix?.lowercased() ?? ""
        let isDolbyVision = lowerM == "dolbyvision"
        let isHDR = lowerG == "pq" || lowerG == "st2084" || lowerG == "hlg" || lowerG == "arib-std-b67"
        let isWideGamut = lowerP == "bt.2020" || lowerP == "display-p3" || lowerP == "dci-p3"
            || lowerP == "adobe" || lowerP == "v-gamut" || lowerP == "s-gamut" || lowerP == "prophoto"
        let useSoftwareCapture = headlessMode || (!isDolbyVision && (isHDR || isWideGamut))

        let previousSW = getStringProperty(ctx, sym: sym, key: "screenshot-sw")
        let targetSW = useSoftwareCapture ? "yes" : "no"
        var didChangeSW = false
        if previousSW != targetSW {
            didChangeSW = setProperty(ctx, sym: sym, key: "screenshot-sw", value: targetSW) >= 0
        }
        defer {
            if didChangeSW, let previousSW {
                _ = setProperty(ctx, sym: sym, key: "screenshot-sw", value: previousSW)
            }
        }

        // 若在 software HDR/广色域模式下启用了 video-crop，mpv 的 sw 截帧会缩放而非裁切；
        // 临时清空 video-crop 读取 1:1 原始像素再做无损子区域切片，确保零缩放损失。
        let softwareCropRect: (x: Int, y: Int, w: Int, h: Int)?
        var didTemporarilyClearCrop = false
        if useSoftwareCapture, let parsedCrop = Self.parseMPVCropRect(activeCropRaw) {
            if setProperty(ctx, sym: sym, key: "video-crop", value: "") >= 0 {
                didTemporarilyClearCrop = true
                softwareCropRect = parsedCrop
            } else {
                softwareCropRect = nil
            }
        } else {
            softwareCropRect = nil
        }
        defer {
            if didTemporarilyClearCrop, let activeCropRaw {
                _ = setProperty(ctx, sym: sym, key: "video-crop", value: activeCropRaw)
            }
        }

        let softwareRotate = useSoftwareCapture ? rotate : 0
        let flagOrder = includeSubtitles ? ["subtitles", "video", "window"] : ["video", "window"]
        let formatOrder: [String?] = ["rgba64", nil]

        for flag in flagOrder {
            let colorSpace = ScreenshotImageHelper.resolveMPVColorSpace(
                primaries: primaries,
                gamma: gamma,
                colormatrix: colormatrix,
                usedSoftwareCapture: useSoftwareCapture,
                flag: flag
            )
            let effectiveRotate = flag == "window" ? 0 : softwareRotate
            let effectiveCrop = flag == "window" ? nil : softwareCropRect

            for requestedFormat in formatOrder {
                let attempt = invokeScreenshotRawNode(
                    ctx: ctx,
                    sym: sym,
                    fnCmdNode: fnCmdNode,
                    fnFreeNode: fnFreeNode,
                    flag: flag,
                    pixelFormat: requestedFormat,
                    colorSpace: colorSpace,
                    rotateDegrees: effectiveRotate,
                    cropRect: effectiveCrop
                )
                if attempt.rc >= 0 {
                    if let image = attempt.image {
                        lastCapturedScreenshotInfo = ScreenshotImageInfo(image: image)
                        return image
                    }
                    let msg = "screenshot-raw(\(flag),\(requestedFormat ?? "default")) 像素转换失败 · format=\(attempt.format) \(attempt.width)x\(attempt.height)"
                    lastScreenshotError = msg
                    record(msg)
                } else {
                    let msg = "screenshot-raw(\(flag),\(requestedFormat ?? "default")) 失败 · \(errorDescription(attempt.rc, sym: sym))"
                    lastScreenshotError = msg
                    record(msg)
                }
            }
        }
        return nil
    }

    @discardableResult
    public func saveScreenshot(to url: URL, includeSubtitles: Bool, format: ScreenshotFormat) -> Bool {
        lastScreenshotError = nil
        lastCapturedScreenshotInfo = nil
        guard let sym = symbols, let ctx = mpvHandle else {
            lastScreenshotError = "MPV 未就绪"
            return false
        }
        let effectiveFormat = format.effectiveWritableFormat
        // 优先走 screenshot-raw(rgba64) + 系统原生 ImageIO（16-bit 无损原色域 PNG，不依赖 FFmpeg 编码器）
        if let cgImage = captureRawScreenshot(includeSubtitles: includeSubtitles) {
            do {
                try ScreenshotImageHelper.write(cgImage, to: url, format: effectiveFormat)
                if FileManager.default.fileExists(atPath: url.path) {
                    lastCapturedScreenshotInfo = ScreenshotImageInfo(image: cgImage)
                    return true
                }
                lastScreenshotError = "截图文件未生成"
            } catch {
                let msg = "截屏编码写盘失败 · \(error.localizedDescription)"
                lastScreenshotError = msg
                record(msg)
            }
        }
        // 兜底：若外置 libmpv 含完整编码器则尝试原生 screenshot-to-file
        _ = setProperty(ctx, sym: sym, key: "screenshot-format", value: effectiveFormat.mpvFormatValue)
        _ = setProperty(ctx, sym: sym, key: "screenshot-high-bit-depth", value: "yes")
        _ = setProperty(ctx, sym: sym, key: "screenshot-tag-colorspace", value: "yes")
        let flags = includeSubtitles ? "subtitles" : "video"
        let rc = runCommand(ctx, sym: sym, args: ["screenshot-to-file", url.path, flags])
        if rc >= 0 && FileManager.default.fileExists(atPath: url.path) {
            lastScreenshotError = nil
            return true
        }
        if lastScreenshotError == nil {
            lastScreenshotError = "screenshot-to-file 失败 (\(errorDescription(rc, sym: sym)))"
        }
        return false
    }

    public func setABLoop(a: Double?, b: Double?) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "ab-loop-a", value: a.map { String(format: "%.3f", max(0, $0)) } ?? "no")
        _ = setProperty(ctx, sym: sym, key: "ab-loop-b", value: b.map { String(format: "%.3f", max(0, $0)) } ?? "no")
    }

    public func setSingleFileLoop(_ enabled: Bool) {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = setProperty(ctx, sym: sym, key: "loop-file", value: enabled ? "inf" : "no")
    }

    @discardableResult
    public func applyGLSLShaders(_ paths: [String]) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        let joined = paths.filter { FileManager.default.fileExists(atPath: $0) }.joined(separator: ":")
        let rc = setProperty(ctx, sym: sym, key: "glsl-shaders", value: joined)
        if rc < 0 { record("动态应用 GLSL 着色器失败") }
        return rc >= 0
    }

    private static let commandPrefixes: Set<String> = [
        "no-osd", "osd-auto", "osd-bar", "osd-msg", "osd-msg-bar",
        "raw", "expand-properties", "repeatable", "async", "sync", "nonscalable"
    ]

    private static let allowedPluginMPVCommands: Set<String> = [
        "seek", "revert-seek", "frame-step", "frame-back-step",
        "cycle", "add", "multiply", "set", "show-text",
        "sub-reload", "sub-seek", "ab-loop"
    ]

    @discardableResult
    public func executeMPVCommand(_ args: [String]) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle, !args.isEmpty else { return false }
        // 剥离所有 mpv 命令前缀后以严格白名单校验，彻底阻断 `async run` / `load-script` / `change-list scripts` 等逃逸。
        var idx = 0
        while idx < args.count && Self.commandPrefixes.contains(args[idx].lowercased()) {
            idx += 1
        }
        guard idx < args.count else { return false }
        let cmd = args[idx].lowercased()
        guard Self.allowedPluginMPVCommands.contains(cmd) else {
            record("已阻止受限 mpv 命令 · \(cmd)")
            return false
        }
        if ["set", "add", "cycle", "multiply"].contains(cmd) {
            guard idx + 1 < args.count else { return false }
            let prop = args[idx + 1]
            if MPVConfParser.isBlockedKey(prop) {
                record("已阻止受限 mpv 属性命令 · \(cmd) \(prop)")
                return false
            }
        }
        return runCommand(ctx, sym: sym, args: args) >= 0
    }

    @discardableResult
    public func setMPVStringProperty(_ key: String, value: String) -> Bool {
        guard let sym = symbols, let ctx = mpvHandle else { return false }
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, !MPVConfParser.isBlockedKey(lower) else { return false }
        return setProperty(ctx, sym: sym, key: lower, value: value) >= 0
    }

    public func reloadSubtitles() {
        guard let sym = symbols, let ctx = mpvHandle else { return }
        _ = runCommand(ctx, sym: sym, args: ["sub-reload"])
    }

    private func setStringListProperty(_ ctx: OpaquePointer, sym: LibMPVDynamicSymbols, key: String, values: [String]) -> Bool {
        let cStrings: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
        defer { for p in cStrings where p != nil { Darwin.free(p) } }
        var elements: [MPVNodeRaw] = cStrings.map {
            MPVNodeRaw(value: UInt(bitPattern: $0), format: 1) // MPV_FORMAT_STRING
        }
        let rc: Int32 = elements.withUnsafeMutableBufferPointer { elemBuf in
            var list = MPVNodeListRaw(count: Int32(elemBuf.count), values: elemBuf.baseAddress, keys: nil)
            return withUnsafeMutablePointer(to: &list) { listPtr in
                var arrayNode = MPVNodeRaw(value: UInt(bitPattern: listPtr), format: 7) // MPV_FORMAT_NODE_ARRAY
                return key.withCString { keyPtr in
                    withUnsafeMutablePointer(to: &arrayNode) { nodePtr in
                        sym.setProperty(ctx, keyPtr, MPVFormat.node.rawValue, UnsafeMutableRawPointer(nodePtr))
                    }
                }
            }
        }
        return rc >= 0
    }

    public func setFillScreen(_ fill: Bool) {
        setVideoAspectMode(fill ? .fill : .fit)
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
            if tuning.secondary != -1 {
                tuning.secondary = -1
                onTuningChange?(tuning)
            }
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

    public func addTrack(_ url: URL, audio: Bool, displayTitle: String? = nil) -> ([MediaTrack], [MediaTrack])? {
        guard url.isFileURL, let sym = symbols, let ctx = mpvHandle else { return nil }
        let file = audio ? url : prepareUTF8SubtitleIfNeeded(url)
        let mode = audio || queryStringProperty("sid") == "no" ? "select" : "auto"
        let label = "外挂 · " + (displayTitle ?? url.lastPathComponent)
        guard runCommand(ctx, sym: sym, args: [audio ? "audio-add" : "sub-add", file.path, mode, label]) >= 0 else { return nil }
        return parseTrackList(ctx, sym: sym)
    }

    public func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) {
        replaceExternalSubtitle(url: url, displayTitle: nil)
    }

    public func replaceExternalSubtitle(url: URL, displayTitle: String?) -> (tracks: [MediaTrack], loaded: Bool) {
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
        let label = "外挂 · " + (displayTitle ?? url.lastPathComponent)
        let status = runCommand(ctx, sym: sym, args: ["sub-add", target, "select", label])
        if status >= 0 {
            let selected = getStringProperty(ctx, sym: sym, key: "sid")
            if previous.contains(String(tuning.secondary)) {
                _ = setProperty(ctx, sym: sym, key: "secondary-sid", value: "no")
                if tuning.secondary != -1 {
                    tuning.secondary = -1
                    onTuningChange?(tuning)
                }
            }
            for id in previous where id != selected {
                _ = runCommand(ctx, sym: sym, args: ["sub-remove", id])
            }
        }
        return (parseTrackList(ctx, sym: sym).1, status >= 0)
    }

    public func stop() {
        defer { cleanupTranscodedSubtitles() }
        #if os(iOS) || os(tvOS)
        tearDownPiPRenderSessionBeforeDestroy()
        #endif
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
    public func prepareUTF8SubtitleIfNeeded(_ url: URL, forcedEncoding: SubtitleEncodingOption? = nil) -> URL {
        let effectiveEncoding = forcedEncoding ?? tuning.subtitleEncoding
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
        let isASS = ["ass", "ssa"].contains(url.pathExtension.lowercased())

        if effectiveEncoding == .auto {
            #if os(macOS)
            if !isASS, !hasNullByte, String(data: rawData, encoding: .utf8) != nil { return url }
            #else
            if !hasNullByte, String(data: rawData, encoding: .utf8) != nil { return url }
            #endif
        }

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
        if let forced = effectiveEncoding.swiftStringEncoding {
            candidateEncodings.append(forced)
        }
        if hasUTF16LEBOM || hasUTF16BEBOM {
            candidateEncodings.append(.utf16)
        } else if hasNullByte {
            candidateEncodings.append(rawData.first == 0 ? .utf16BigEndian : .utf16LittleEndian)
        }
        candidateEncodings.append(contentsOf: [.utf8, gb18030, big5, .shiftJIS, .windowsCP1252, .isoLatin1])
        guard var decoded = candidateEncodings.lazy.compactMap({ String(data: rawData, encoding: $0) }).first else {
            return url
        }
        #if os(macOS)
        if isASS {
            let preferredFont = tuning.subtitleFontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
            let family = preferredFont.isEmpty ? Self.prepareSubtitleFontConfiguration().familyName : preferredFont
            decoded = ASSFontFallback.applying(to: decoded, family: family)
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
            let channels = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/demux-channel-count").flatMap(Int.init)
            let channelLayout = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/demux-channels")
            let isDefault = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/default") == "yes"
            let isSelected = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/selected") == "yes"
            let isForced = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/forced") == "yes"
            let isHearingImpaired = getStringProperty(ctx, sym: sym, key: "track-list/\(idx)/hearing-impaired") == "yes"
            let isExternal = getFlagProperty(ctx, sym: sym, key: "track-list/\(idx)/external")
            let displayTitle = title ?? lang ?? "Track \(trackId)"

            if typeStr == "audio" {
                audio.append(
                    MediaTrack(
                        id: trackId,
                        kind: .audio,
                        title: displayTitle,
                        language: lang,
                        codec: codec,
                        channels: channels,
                        channelLayout: channelLayout,
                        isDefault: isDefault,
                        isSelected: isSelected,
                        isForced: isForced,
                        isHearingImpaired: isHearingImpaired,
                        isExternal: isExternal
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
                        isSelected: getStringProperty(ctx, sym: sym, key: "sid") == idStr,
                        isForced: isForced,
                        isHearingImpaired: isHearingImpaired,
                        isExternal: isExternal
                    )
                )
            }
        }
        return (audio, subs)
    }

    /// Prefer the shipped font on every Apple platform. CoreText may return
    /// protected PingFang files that libass cannot open even on macOS.
    nonisolated public static func prepareSubtitleFontConfiguration() -> (familyName: String, fontsDirectoryPath: String?) {
        guard let font = Bundle.main.url(forResource: "NotoSansCJKsc-Regular", withExtension: "otf", subdirectory: "SubtitleFonts")
        else { return ("PingFang SC", nil) }
        return ("Noto Sans CJK SC", font.deletingLastPathComponent().path)
    }
}
