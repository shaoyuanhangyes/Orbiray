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

/// 隔离动态加载 LGPL libmpv 的底层驱动协议。
/// 经 `apple/Scripts/verify_lgpl_xcframework.sh` 验证为动态库（MH_DYLIB）后，接入真实 C ABI 驱动实现。
@MainActor
public protocol MPVEngineDriver: AnyObject {
    var isDynamicLibraryAvailable: Bool { get }
    var unavailableReason: String? { get }

    func configure(_ configuration: MPVConfiguration) throws
    func attachMetalLayer(_ layer: CAMetalLayer)
    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata
    func setPaused(_ paused: Bool)
    func seek(to seconds: Double, exact: Bool)
    func setRate(_ rate: Float)
    func setAudioTrack(id: Int)
    func setSubtitleTrack(id: Int)
    func setSubtitleDelay(_ seconds: Double)
    func setAudioDelay(_ seconds: Double)
    func addExternalSubtitle(url: URL)
    func stop()

    /// 可选实时时钟与结束查询（提供默认实现以兼容所有轻量 mock driver）。
    func queryCurrentTime() -> Double?
    func queryDuration() -> Double?
    func queryDidReachEnd() -> Bool
}

public extension MPVEngineDriver {
    func queryCurrentTime() -> Double? { nil }
    func queryDuration() -> Double? { nil }
    func queryDidReachEnd() -> Bool { false }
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
    public func addExternalSubtitle(url: URL) {}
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
    public private(set) var audioTracks: [MediaTrack] = []
    public private(set) var subtitleTracks: [MediaTrack] = []
    public private(set) var subtitleDelay: Double = 0
    public private(set) var audioDelay: Double = 0
    public private(set) var externalSubtitleURLs: [URL] = []

    public var onStateChange: ((PlayerState) -> Void)?
    public var onTimeUpdate: ((Double, Double) -> Void)?
    public var onTracksChange: (([MediaTrack], [MediaTrack]) -> Void)?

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
        state = .loading
        currentTime = max(0, startPosition)
        duration = 0
        externalSubtitleURLs = []

        do {
            try driver.configure(configuration)
            let metadata = try await driver.load(url: url, startPosition: startPosition, headers: headers)
            duration = metadata.duration
            if let liveTime = driver.queryCurrentTime(), liveTime.isFinite, liveTime >= 0 {
                currentTime = liveTime
            }
            audioTracks = metadata.audioTracks
            subtitleTracks = metadata.subtitleTracks
            state = .ready
            onTracksChange?(audioTracks, subtitleTracks)
            onTimeUpdate?(currentTime, duration)
        } catch {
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
        if state != .idle && state != .ended {
            state = .paused
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        driver.seek(to: clamped, exact: exact)
        currentTime = clamped
        onTimeUpdate?(currentTime, duration)
    }

    public func setRate(_ rate: Float) {
        let clamped = max(0.25, min(rate, 4.0))
        playbackRate = clamped
        driver.setRate(clamped)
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

    public func loadExternalSubtitle(url: URL) {
        driver.addExternalSubtitle(url: url)
        if !externalSubtitleURLs.contains(url) {
            externalSubtitleURLs.append(url)
            let nextId = (subtitleTracks.map(\.id).max() ?? 0) + 1
            subtitleTracks.append(
                MediaTrack(
                    id: nextId,
                    kind: .subtitle,
                    title: url.lastPathComponent,
                    codec: url.pathExtension.lowercased(),
                    isDefault: false,
                    isSelected: true
                )
            )
            onTracksChange?(audioTracks, subtitleTracks)
        }
    }

    public func stop() {
        stopClockPolling()
        driver.stop()
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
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
        if driver.queryDidReachEnd() {
            if duration > 0 {
                currentTime = max(currentTime, duration)
                onTimeUpdate?(currentTime, duration)
            }
            stopClockPolling()
            if state != .ended && state != .idle {
                state = .ended
            }
        }
        return currentTime
    }
}
