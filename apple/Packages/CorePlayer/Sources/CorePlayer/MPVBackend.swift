import Foundation
import QuartzCore

/// libmpv 渲染与硬解配置（对齐 design.md Metal + MoltenVK + VideoToolbox 规范）
public struct MPVConfiguration: Equatable, Sendable {
    public var hwdec: String
    public var vo: String
    public var gpuContext: String
    public var targetPeakAuto: Bool
    public var enableHDR: Bool
    public var cacheSeconds: Double

    public init(
        hwdec: String = "videotoolbox",
        vo: String = "gpu-next",
        gpuContext: String = "moltenvk",
        targetPeakAuto: Bool = true,
        enableHDR: Bool = true,
        cacheSeconds: Double = 30
    ) {
        self.hwdec = hwdec
        self.vo = vo
        self.gpuContext = gpuContext
        self.targetPeakAuto = targetPeakAuto
        self.enableHDR = enableHDR
        self.cacheSeconds = cacheSeconds
    }

    public static let `default` = MPVConfiguration()
}

/// libmpv 播放终止状态（区分自然播完、外部停止、播放/提前 EOF 错误与活跃播放）。
public enum MPVPlaybackTerminalState: Equatable, Sendable {
    case active
    case ended
    case stopped
    case failed(String)
}

/// 对应 `client.h` 中的 `enum mpv_end_file_reason`。
public enum MPVEndFileReason: Int32, Equatable, Sendable {
    case eof = 0
    case stop = 2
    case quit = 3
    case error = 4
    case redirect = 5
}

/// 对应 `client.h` 中的 `struct mpv_event_end_file` 解析结果。
public struct MPVEndFileEvent: Equatable, Sendable {
    public let reason: MPVEndFileReason?
    public let rawReason: Int32
    public let errorCode: Int32
    public let playlistEntryId: Int64
    public let errorMessage: String?

    public init(
        reason: MPVEndFileReason?,
        rawReason: Int32? = nil,
        errorCode: Int32 = 0,
        playlistEntryId: Int64 = 0,
        errorMessage: String? = nil
    ) {
        self.reason = reason
        self.rawReason = rawReason ?? reason?.rawValue ?? -1
        self.errorCode = errorCode
        self.playlistEntryId = playlistEntryId
        self.errorMessage = errorMessage
    }
}

/// 单次轮询时从 libmpv 采集的终止判定快照。
public struct MPVPlaybackSignalSnapshot: Equatable, Sendable {
    public let currentPlaylistEntryId: Int64
    public let endFileEvent: MPVEndFileEvent?
    public let isSeekPending: Bool
    public let isMPVSeeking: Bool
    public let isPausedForCache: Bool
    public let isCoreIdle: Bool
    public let isEOFReachedProperty: Bool
    public let isIdleActive: Bool
    public let timePos: Double?
    public let duration: Double?

    public init(
        currentPlaylistEntryId: Int64 = 0,
        endFileEvent: MPVEndFileEvent? = nil,
        isSeekPending: Bool = false,
        isMPVSeeking: Bool = false,
        isPausedForCache: Bool = false,
        isCoreIdle: Bool = false,
        isEOFReachedProperty: Bool = false,
        isIdleActive: Bool = false,
        timePos: Double? = nil,
        duration: Double? = nil
    ) {
        self.currentPlaylistEntryId = currentPlaylistEntryId
        self.endFileEvent = endFileEvent
        self.isSeekPending = isSeekPending
        self.isMPVSeeking = isMPVSeeking
        self.isPausedForCache = isPausedForCache
        self.isCoreIdle = isCoreIdle
        self.isEOFReachedProperty = isEOFReachedProperty
        self.isIdleActive = isIdleActive
        self.timePos = timePos
        self.duration = duration
    }
}

/// 纯函数终止状态判定器：区分正常到尾、截断/断流提前 EOF、加载/解码失败、外部停止和 seek 期间瞬时 EOF。
public enum MPVTerminalStateEvaluator {
    /// 判断 `timePos` 是否已接近媒体尾部（允许容器声明时长与流尾 PTS 存在少量误差，同时拒绝中段截断）。
    public static func isPositionNearEnd(timePos: Double?, duration: Double?) -> Bool {
        guard let duration, duration.isFinite, duration > 0 else {
            return true
        }
        guard let timePos, timePos.isFinite, timePos >= 0 else {
            return false
        }
        let baseTolerance = min(max(2.0, duration * 0.05), 5.0)
        let effectiveTolerance = min(baseTolerance, duration * 0.5)
        return (duration - timePos) <= effectiveTolerance
    }

    public static func evaluate(_ snapshot: MPVPlaybackSignalSnapshot) -> MPVPlaybackTerminalState {
        // 1. 优先处理 MPV_EVENT_END_FILE（忽略旧 playlist_entry_id 和 redirect）
        if let endEvent = snapshot.endFileEvent {
            let isStaleEntry = snapshot.currentPlaylistEntryId != 0
                && endEvent.playlistEntryId != 0
                && endEvent.playlistEntryId != snapshot.currentPlaylistEntryId

            if !isStaleEntry {
                switch endEvent.reason {
                case .error:
                    let msg = endEvent.errorMessage ?? "mpv playback error (\(endEvent.errorCode))"
                    return .failed(msg)
                case .stop, .quit:
                    return .stopped
                case .redirect:
                    break
                case .eof:
                    if endEvent.errorCode < 0 {
                        let msg = endEvent.errorMessage ?? "mpv EOF with error (\(endEvent.errorCode))"
                        return .failed(msg)
                    }
                    if isPositionNearEnd(timePos: snapshot.timePos, duration: snapshot.duration) {
                        return .ended
                    }
                    return .failed(prematureEOFMessage(timePos: snapshot.timePos, duration: snapshot.duration))
                case nil:
                    return .failed(endEvent.errorMessage ?? "mpv ended with unknown reason (\(endEvent.rawReason))")
                }
            }
        }

        // 2. 无文件加载（已停止进入 idle-active），绝不误判为播完
        if snapshot.isIdleActive {
            return .stopped
        }

        // 3. keep-open=yes 路径下的 eof-reached 属性判定
        guard snapshot.isEOFReachedProperty else {
            return .active
        }

        // seek、缓冲或解码核心仍在推进期间的瞬时 eof-reached 不视为终止
        if snapshot.isSeekPending || snapshot.isMPVSeeking || snapshot.isPausedForCache || !snapshot.isCoreIdle {
            return .active
        }

        // 已静止在 EOF：靠近片尾为正常播完；远小于片长则为截断/断流提前 EOF，保留实际进度并报失败
        if isPositionNearEnd(timePos: snapshot.timePos, duration: snapshot.duration) {
            return .ended
        }
        return .failed(prematureEOFMessage(timePos: snapshot.timePos, duration: snapshot.duration))
    }

    private static func prematureEOFMessage(timePos: Double?, duration: Double?) -> String {
        if let t = timePos, let d = duration, t.isFinite, d.isFinite, d > 0 {
            return String(format: "Playback stopped at premature EOF (%.1fs / %.1fs)", max(0, t), d)
        }
        return "Playback stopped at premature EOF before reaching end of media"
    }
}

/// 隔离动态加载 LGPL libmpv 的底层驱动协议。
/// 经 `apple/Scripts/verify_lgpl_xcframework.sh` 验证为动态库（MH_DYLIB）后，接入真实 C ABI 驱动实现。
@MainActor
public protocol MPVEngineDriver: AnyObject {
    var isDynamicLibraryAvailable: Bool { get }
    var unavailableReason: String? { get }

    func waitForSurface() async throws
    func configure(_ configuration: MPVConfiguration) throws
    func attachMetalLayer(_ layer: CAMetalLayer)
    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata
    func setPaused(_ paused: Bool)
    func seek(to seconds: Double, exact: Bool)
    func setRate(_ rate: Float)
    func setVolume(_ volume: Float)
    func setMuted(_ muted: Bool)
    func setAudioTrack(id: Int)
    func setSubtitleTrack(id: Int)
    func setSubtitleDelay(_ seconds: Double)
    func setAudioDelay(_ seconds: Double)
    func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool)
    func stop()

    /// 可选实时时钟与终止状态查询（提供默认实现以兼容所有轻量 mock driver）。
    func queryPresentationSize() -> CGSize?
    func queryCurrentTime() -> Double?
    func queryDuration() -> Double?
    func queryDidReachEnd() -> Bool
    func queryTerminalState() -> MPVPlaybackTerminalState
}

public extension MPVEngineDriver {
    func waitForSurface() async throws {}
    func setVolume(_ volume: Float) {}
    func setMuted(_ muted: Bool) {}
    func queryPresentationSize() -> CGSize? { nil }
    func queryCurrentTime() -> Double? { nil }
    func queryDuration() -> Double? { nil }
    func queryDidReachEnd() -> Bool { false }
    func queryTerminalState() -> MPVPlaybackTerminalState {
        queryDidReachEnd() ? .ended : .active
    }
}

public struct MPVLoadedMetadata: Equatable, Sendable {
    public let duration: Double
    public let audioTracks: [MediaTrack]
    public let subtitleTracks: [MediaTrack]

    public init(duration: Double, audioTracks: [MediaTrack] = [], subtitleTracks: [MediaTrack] = []) {
        self.duration = duration
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
    }
}

/// 默认未链接动态库时的安全占位驱动：明确说明 M0 审计拦截原因，绝不静默降级或链接静态库。
@MainActor
public final class UnlinkedLGPLMPVDriver: MPVEngineDriver {
    public let isDynamicLibraryAvailable = false
    public let unavailableReason: String? =
        "LGPL dynamic Libmpv.xcframework not linked yet (upstream MPVKit 1.1.1 prebuilt slices are static archives and blocked by M0 LGPL gate)."

    public init() {}

    public func configure(_ configuration: MPVConfiguration) throws {
        throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "Unavailable")
    }

    public func attachMetalLayer(_ layer: CAMetalLayer) {}

    public func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        throw PlayerError.dynamicBackendUnavailable(unavailableReason ?? "Unavailable")
    }

    public func setPaused(_ paused: Bool) {}
    public func seek(to seconds: Double, exact: Bool) {}
    public func setRate(_ rate: Float) {}
    public func setAudioTrack(id: Int) {}
    public func setSubtitleTrack(id: Int) {}
    public func setSubtitleDelay(_ seconds: Double) {}
    public func setAudioDelay(_ seconds: Double) {}
    public func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) { ([], false) }
    public func stop() {}
}

@MainActor
public final class MPVBackend: PlayerProtocol {
    public let backendType: PlayerBackendType = .mpv
    public let configuration: MPVConfiguration
    public let driver: MPVEngineDriver

    public private(set) var state: PlayerState = .idle {
        didSet { onStateChange?(state) }
    }
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var playbackRate: Float = 1.0
    public private(set) var volume: Float = 1.0
    public private(set) var isMuted: Bool = false
    public private(set) var audioTracks: [MediaTrack] = []
    public private(set) var subtitleTracks: [MediaTrack] = []
    public private(set) var subtitleDelay: Double = 0
    public private(set) var audioDelay: Double = 0
    public private(set) var externalSubtitleURLs: [URL] = []

    public var onStateChange: ((PlayerState) -> Void)?
    public var onTimeUpdate: ((Double, Double) -> Void)?
    public var onTracksChange: (([MediaTrack], [MediaTrack]) -> Void)?

    private var loadRevision: UInt64 = 0
    private var clockPollingTask: Task<Void, Never>?

    public var isAvailable: Bool {
        driver.isDynamicLibraryAvailable
    }

    public init(
        configuration: MPVConfiguration = .default,
        driver: MPVEngineDriver? = nil
    ) {
        self.configuration = configuration
        if let driver {
            self.driver = driver
        } else {
            let dynamic = DynamicLibMPVDriver()
            self.driver = dynamic.isDynamicLibraryAvailable ? dynamic : UnlinkedLGPLMPVDriver()
        }
    }

    deinit {
        clockPollingTask?.cancel()
    }

    public func attachMetalLayer(_ layer: CAMetalLayer) {
        #if os(macOS)
        layer.wantsExtendedDynamicRangeContent = configuration.enableHDR
        #endif
        driver.attachMetalLayer(layer)
    }

    public func load(url: URL, startPosition: Double = 0, headers: [String: String]? = nil) async throws {
        stopClockPolling()
        loadRevision &+= 1
        let revision = loadRevision
        state = .loading
        currentTime = max(0, startPosition)
        duration = 0
        externalSubtitleURLs = []

        do {
            try await driver.waitForSurface()
            guard revision == loadRevision else { throw CancellationError() }
            try Task.checkCancellation()
            var options = configuration
            let matroska = url.pathExtension.lowercased() == "mkv"
            let high10 = #"(?i)(?:hi10p|(?:[hx]\.?264|avc)[ ._\-]*10[ ._\-]*bit)"#
            if matroska && url.lastPathComponent.range(of: high10, options: .regularExpression) != nil {
                options.hwdec = "no"
            }
            try driver.configure(options)
            let metadata: MPVLoadedMetadata
            do {
                metadata = try await driver.load(url: url, startPosition: startPosition, headers: headers)
            } catch PlayerError.loadFailed where matroska && options.hwdec != "no" {
                guard revision == loadRevision else { throw CancellationError() }
                try Task.checkCancellation()
                options.hwdec = "no"
                try driver.configure(options)
                metadata = try await driver.load(url: url, startPosition: startPosition, headers: headers)
            }
            guard revision == loadRevision else { throw CancellationError() }
            duration = metadata.duration
            if let liveTime = driver.queryCurrentTime(), liveTime.isFinite, liveTime >= 0 {
                currentTime = liveTime
            }
            audioTracks = metadata.audioTracks
            subtitleTracks = metadata.subtitleTracks
            if let id = MediaLanguage.audio.preferred(audioTracks) { selectAudioTrack(id: id) }
            if let id = MediaLanguage.subtitles.preferred(subtitleTracks) { selectSubtitleTrack(id: id) }
            state = .ready
            onTracksChange?(audioTracks, subtitleTracks)
            onTimeUpdate?(currentTime, duration)
        } catch {
            guard revision == loadRevision else { throw CancellationError() }
            if error is CancellationError { stop(); throw error }
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    public func play() {
        guard isAvailable else { return }
        driver.setPaused(false)
        state = .playing
        startClockPolling()
    }

    public func pause() {
        stopClockPolling()
        // 暂停前先读取 driver 最新实际 time-pos，避免暂停保存进度时拿到旧时钟
        refreshClockFromDriver()
        driver.setPaused(true)
        refreshClockFromDriver()
        switch state {
        case .idle, .ended, .failed:
            break
        default:
            state = .paused
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        driver.seek(to: clamped, exact: exact)
        currentTime = clamped
        if state == .ended {
            state = .paused
        }
        onTimeUpdate?(currentTime, duration)
    }

    public func setRate(_ rate: Float) {
        let clamped = max(0.25, min(rate, 4.0))
        playbackRate = clamped
        driver.setRate(clamped)
    }

    public func setVolume(_ volume: Float) {
        let clamped = max(0.0, min(volume, 1.0))
        self.volume = clamped
        driver.setVolume(clamped)
        if clamped > 0 && isMuted {
            isMuted = false
            driver.setMuted(false)
        }
    }

    public func setMuted(_ muted: Bool) {
        self.isMuted = muted
        driver.setMuted(muted)
    }

    public func selectAudioTrack(id: Int) {
        driver.setAudioTrack(id: id)
        for idx in audioTracks.indices {
            audioTracks[idx].isSelected = (audioTracks[idx].id == id)
        }
        onTracksChange?(audioTracks, subtitleTracks)
    }

    public func selectSubtitleTrack(id: Int) {
        driver.setSubtitleTrack(id: id)
        for idx in subtitleTracks.indices {
            subtitleTracks[idx].isSelected = (subtitleTracks[idx].id == id)
        }
        onTracksChange?(audioTracks, subtitleTracks)
    }

    public func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
        driver.setSubtitleDelay(seconds)
    }

    public func setAudioDelay(_ seconds: Double) {
        audioDelay = seconds
        driver.setAudioDelay(seconds)
    }

    public func appendExternalTrack(_ url: URL, audio: Bool) -> Bool {
        guard let driver = driver as? DynamicLibMPVDriver,
              let tracks = driver.addTrack(url, audio: audio) else { return false }
        audioTracks = tracks.0
        subtitleTracks = tracks.1
        if !audio { externalSubtitleURLs.append(url) }
        onTracksChange?(audioTracks, subtitleTracks)
        return true
    }

    public func loadExternalSubtitle(url: URL) {
        let result = driver.replaceExternalSubtitle(url: url)
        if result.loaded { externalSubtitleURLs = [url] }
        subtitleTracks = result.tracks
        onTracksChange?(audioTracks, subtitleTracks)
    }

    public func stop() {
        loadRevision &+= 1
        stopClockPolling()
        driver.stop()
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        externalSubtitleURLs = []
        state = .idle
    }

    // MARK: - Playback Clock Sampling

    private func startClockPolling() {
        stopClockPolling()
        clockPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { break }
                guard self.state == .playing else { break }
                self.refreshClockFromDriver()
            }
        }
    }

    private func stopClockPolling() {
        clockPollingTask?.cancel()
        clockPollingTask = nil
    }

    @discardableResult
    public func refreshClockFromDriver() -> Double {
        if let latestDuration = driver.queryDuration(), latestDuration.isFinite, latestDuration > 0 {
            duration = latestDuration
        }
        if let latestTime = driver.queryCurrentTime(), latestTime.isFinite, latestTime >= 0 {
            currentTime = duration > 0 ? min(latestTime, duration) : latestTime
            onTimeUpdate?(currentTime, duration)
        }
        switch driver.queryTerminalState() {
        case .active:
            break
        case .ended:
            if duration > 0 {
                currentTime = max(currentTime, duration)
                onTimeUpdate?(currentTime, duration)
            }
            stopClockPolling()
            if state != .ended && state != .idle {
                state = .ended
            }
        case .stopped:
            stopClockPolling()
            if state != .idle {
                state = .idle
            }
        case .failed(let message):
            stopClockPolling()
            // 截断/断流/解码错误时保留实际播放进度，绝不改写为片长或标为 .ended
            if state != .idle {
                state = .failed(message)
            }
        }
        return currentTime
    }
}
