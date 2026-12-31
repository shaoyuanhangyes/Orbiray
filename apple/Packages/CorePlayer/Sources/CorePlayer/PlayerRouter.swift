import Combine
import Foundation
#if os(iOS) || os(tvOS)
import UIKit
#endif

public struct SubtitleChoice: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    let resolve: @Sendable () async -> URL?

    public init(name: String, resolve: @escaping @Sendable () async -> URL?) {
        self.name = name
        self.resolve = resolve
    }

    public init(url: URL) {
        self.init(name: url.lastPathComponent) { url }
    }
}

/// 播放内核路由策略与会话控制器：
/// 1. 按容器/HDR/设备输出能力与可用性选择最优内核
/// 2. 主内核加载或播放失败时，保留当前进度自动回退至备选内核
public struct StablePlaybackTracker {
    public private(set) var accumulated: TimeInterval = 0
    private var lastUptime: TimeInterval?
    private var lastMediaTime: Double?
    public let thresholdSeconds: TimeInterval

    public init(thresholdSeconds: TimeInterval = 10.0) {
        self.thresholdSeconds = thresholdSeconds
    }

    public mutating func reset() {
        accumulated = 0
        lastUptime = nil
        lastMediaTime = nil
    }

    public mutating func beginPlaying(uptime: TimeInterval) {
        if lastUptime == nil {
            lastUptime = uptime
        }
    }

    /// Returns `true` when continuous real forward playback reaches `thresholdSeconds`.
    @discardableResult
    public mutating func recordProgress(mediaTime: Double, uptime: TimeInterval) -> Bool {
        if let prevMedia = lastMediaTime, let prevUptime = lastUptime {
            let dt = uptime - prevUptime
            let mediaDelta = mediaTime - prevMedia
            if dt > 2.0 || dt < 0 || mediaDelta <= 0.001 || mediaDelta > 5.0 {
                accumulated = 0
            } else {
                accumulated += dt
            }
        }
        lastMediaTime = mediaTime
        lastUptime = uptime
        if accumulated >= thresholdSeconds {
            accumulated = 0
            return true
        }
        return false
    }
}

@MainActor
public final class PlayerSessionController: ObservableObject {
    @Published public private(set) var activeBackendType: PlayerBackendType
    @Published public private(set) var state: PlayerState = .idle
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var playbackRate: Float = 1.0
    @Published public private(set) var volume: Float = 1.0
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var audioTracks: [MediaTrack] = []
    @Published public private(set) var subtitleTracks: [MediaTrack] = []
    @Published public private(set) var subtitleDelay: Double = 0
    @Published public private(set) var audioDelay: Double = 0
    @Published public private(set) var lastFallbackNotice: String?
    @Published public private(set) var currentMediaURL: URL?
    @Published public private(set) var videoAspectMode: VideoAspectMode = .fit
    @Published public private(set) var chapters: [MediaChapter] = []
    @Published public private(set) var detectedSegments: [MediaSegment] = []
    @Published public private(set) var tuning: PlaybackTuning = .loadPersisted()
    @Published public private(set) var loopMode: PlaybackLoopMode = .load()
    @Published public private(set) var abLoopA: Double?
    @Published public private(set) var abLoopB: Double?
    @Published public var screenshotPreferences: ScreenshotPreferences = .load() {
        didSet { screenshotPreferences.save() }
    }
    /// 字幕浏览器条目、单句复读、连续截屏、蓝光原盘标题与自动配置方案状态。
    @Published public private(set) var activeSubtitleCues: [SubtitleCue] = []
    @Published public private(set) var sentenceRepeatCue: SubtitleCue?
    @Published public private(set) var isContinuousScreenshotActive: Bool = false
    @Published public private(set) var continuousScreenshotCount: Int = 0
    @Published public private(set) var discTitles: [DiscTitleItem] = []
    @Published public private(set) var currentDiscTitleIndex: Int = 0
    @Published public private(set) var lastAppliedAutoProfiles: [String] = []
    @Published public private(set) var isUsingNativeDolbyRemux: Bool = false
    @Published public private(set) var nativeDolbyRemuxProbe: NativeDolbyMediaProbe?
    @Published public var audioOutputChannelLayout: AudioOutputChannelLayout = AudioOutputChannelLayout.saved
    private var activeNativeRemuxSession: NativeDolbyRemuxSession?
    private var userAudioDelay: Double = 0
    private var audioRouteCancellable: AnyCancellable?
    public var currentIntroOutroScopeCandidates: [String] = [] {
        didSet { recomputeDetectedSegments() }
    }
    /// 插件与扩展钩子：在加载、暂停、恢复、跳转、结束等时机分发只读事件。
    public var onPlaybackEvent: ((String, [String: Any]) -> Void)?
    private var lastABLoopJumpUptime: TimeInterval = 0
    private var lastSentenceRepeatJumpUptime: TimeInterval = 0
    private var continuousScreenshotTask: Task<Void, Never>?
    private var continuousScreenshotToken: UInt64 = 0
    private nonisolated(unsafe) var archiveCleanupDirectories: [URL] = []
    private var didAutoSkipIntroForCurrentMedia = false

    public let thumbnailGenerator = VideoThumbnailGenerator()
    public let reconnectPolicy = StreamReconnectPolicy()
    @Published public var subtitleScalePercent: Int = 100
    @Published public var subtitleColorHex: String = "#FFFFFF"
    @Published public var subtitleBorderSize: Int = 3
    @Published public var subtitleOverrideASS: Bool = false
    @Published public var subtitlePositionPercent: Int = 100
    @Published public var subtitleBackOpacityPercent: Int = 0
    @Published public var subtitleShadowOffset: Int = 0
    @Published public var subtitleBold: Bool = false
    @Published public var audioBoostPercent: Int = 100
    private var lastNonZeroVolume: Float = 0.8
    private var pendingRelativeSeekTarget: Double?
    private var pendingRelativeSeekUptime: TimeInterval = 0
    #if os(macOS)
    private nonisolated(unsafe) var sleepActivityToken: NSObjectProtocol?
    #else
    private var didDisableIdleTimer = false
    #endif
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var lastRoutingHints: MediaRoutingHints?
    private var isRoutingInProgress = false
    private var playbackGeneration: UInt64 = 0
    private var stablePlaybackTracker = StablePlaybackTracker(thresholdSeconds: 10.0)
    /// Optional structured error classifier supplied by the app layer (e.g. LocalHTTPStreamProxy auth errors).
    public var structuredErrorClassifier: (() -> StreamReconnectPolicy.ErrorKind?)?

    public func evaluateReconnect(attempt: Int, error: StreamReconnectPolicy.ErrorKind) -> StreamReconnectPolicy.Decision {
        reconnectPolicy.evaluate(attempt: attempt, error: error, lastPositionSeconds: currentTime)
    }

    nonisolated public static func classifyReconnectError(_ message: String) -> StreamReconnectPolicy.ErrorKind {
        let lower = message.lowercased()
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("permission") || lower.contains("鉴权") {
            return .authenticationDenied
        }
        if lower.contains("cancel") || lower.contains("取消") {
            return .cancelled
        }
        if lower.contains("404") || lower.contains("not found") {
            return .notFound
        }
        return .transientNetwork
    }

    public func setSubtitleScalePercent(_ percent: Int) {
        applySubtitleStyle(size: percent)
    }

    public var supportsSubtitleStyling: Bool {
        if activeBackendType == .avPlayer {
            return avBackend.avPlayer.currentItem != nil
        }
        return activeBackendType == .mpv && (mpvBackend.driver as? DynamicLibMPVDriver) != nil
    }

    public var supportsDelayAdjustment: Bool {
        activeBackendType == .mpv && (mpvBackend.driver as? DynamicLibMPVDriver) != nil
    }

    public var supportsExternalSubtitleImport: Bool {
        mpvBackend.isAvailable
    }

    public var supportsMPVTuning: Bool {
        activeBackendType == .mpv && (mpvBackend.driver as? DynamicLibMPVDriver) != nil
    }

    public func setVideoAspectMode(_ mode: VideoAspectMode) {
        videoAspectMode = mode
        mpvBackend.setVideoAspectMode(mode)
    }

    public func cycleVideoAspectMode() {
        let all = VideoAspectMode.allCases
        if let idx = all.firstIndex(of: videoAspectMode) {
            setVideoAspectMode(all[(idx + 1) % all.count])
        } else {
            setVideoAspectMode(.fit)
        }
    }

    public func currentChapter(at time: Double? = nil) -> MediaChapter? {
        let t = time ?? currentTime
        guard !chapters.isEmpty else { return nil }
        return chapters.last(where: { $0.startTime <= t + 0.25 })
    }

    @discardableResult
    public func nextChapter() -> MediaChapter? {
        guard let target = chapters.first(where: { $0.startTime > currentTime + 0.5 }) else { return nil }
        seek(to: target.startTime, exact: true)
        return target
    }

    @discardableResult
    public func previousChapter() -> MediaChapter? {
        guard !chapters.isEmpty else { return nil }
        guard let idx = chapters.lastIndex(where: { $0.startTime <= currentTime + 0.25 }) else {
            seek(to: 0, exact: true)
            return nil
        }
        let current = chapters[idx]
        if currentTime - current.startTime > 3.0 {
            seek(to: current.startTime, exact: true)
            return current
        }
        let prev = chapters[max(0, idx - 1)]
        seek(to: prev.startTime, exact: true)
        return prev
    }

    public func activeSegment(at time: Double? = nil) -> MediaSegment? {
        let t = time ?? currentTime
        return detectedSegments.first { t >= $0.startTime && t < $0.endTime - 1.0 }
    }

    public func setLoopMode(_ mode: PlaybackLoopMode) {
        loopMode = mode
        mode.save()
        mpvBackend.setSingleFileLoop(mode == .single)
    }

    @discardableResult
    public func cycleLoopMode() -> PlaybackLoopMode {
        let next = loopMode.next
        setLoopMode(next)
        return next
    }

    public func setABLoopA(_ time: Double?) {
        abLoopA = time.map { max(0, $0) }
        if let a = abLoopA, let b = abLoopB, b <= a + 0.1 {
            abLoopB = nil
        }
        mpvBackend.setABLoop(a: abLoopA, b: abLoopB)
    }

    public func setABLoopB(_ time: Double?) {
        guard let time else {
            abLoopB = nil
            mpvBackend.setABLoop(a: abLoopA, b: nil)
            return
        }
        let clamped = max(0, time)
        if let a = abLoopA {
            if clamped < a {
                abLoopA = clamped
                abLoopB = a
            } else {
                abLoopB = clamped
            }
        } else {
            abLoopA = 0
            abLoopB = clamped
        }
        mpvBackend.setABLoop(a: abLoopA, b: abLoopB)
    }

    public func clearABLoop() {
        abLoopA = nil
        abLoopB = nil
        mpvBackend.setABLoop(a: nil, b: nil)
    }

    /// IINA 风格一键循环：首次设 A 点 → 再次设 B 点并启用 A-B 循环 → 第三次清除。
    @discardableResult
    public func cycleABLoop() -> String {
        if abLoopA == nil {
            setABLoopA(currentTime)
            return uiText("A-B 循环：已设起点 A", "A-B Loop: Point A set")
        } else if abLoopB == nil {
            let now = currentTime
            if let a = abLoopA, abs(now - a) < 0.25 {
                clearABLoop()
                return uiText("A-B 循环已关闭", "A-B Loop Off")
            }
            setABLoopB(now)
            return uiText("A-B 循环已开启", "A-B Loop Active")
        } else {
            clearABLoop()
            return uiText("A-B 循环已关闭", "A-B Loop Off")
        }
    }

    @discardableResult
    public func rotateVideoClockwise() -> Int {
        var next = tuning
        next.videoRotation = PlaybackTuning.normalizedRotation(next.videoRotation + 90)
        _ = applyTuning(next, persist: false)
        return tuning.videoRotation
    }

    @discardableResult
    public func toggleFlipHorizontal() -> Bool {
        var next = tuning
        next.flipHorizontal.toggle()
        _ = applyTuning(next, persist: false)
        return tuning.flipHorizontal
    }

    @discardableResult
    public func toggleFlipVertical() -> Bool {
        var next = tuning
        next.flipVertical.toggle()
        _ = applyTuning(next, persist: false)
        return tuning.flipVertical
    }

    @discardableResult
    public func setVideoCrop(_ preset: VideoCropPreset, custom: String? = nil) -> Bool {
        var next = tuning
        next.videoCrop = preset
        if let custom { next.customCrop = custom }
        return applyTuning(next, persist: false)
    }

    @discardableResult
    public func setVideoZoom(_ zoom: Double) -> Bool {
        var next = tuning
        next.videoZoom = PlaybackTuning.clampedZoom(zoom)
        return applyTuning(next, persist: false)
    }

    @discardableResult
    public func adjustVideoZoom(by delta: Double) -> Double {
        _ = setVideoZoom(tuning.videoZoom + delta)
        return tuning.videoZoom
    }

    @discardableResult
    public func setVideoPan(x: Double, y: Double) -> Bool {
        var next = tuning
        next.videoPanX = PlaybackTuning.clampedPan(x)
        next.videoPanY = PlaybackTuning.clampedPan(y)
        return applyTuning(next, persist: false)
    }

    public func resetVideoGeometry() {
        var next = tuning
        next.resetVideoGeometry()
        _ = applyTuning(next, persist: false)
        setVideoAspectMode(.fit)
    }

    public func resetVideoColorEQ() {
        var next = tuning
        next.resetVideoColorEQ()
        _ = applyTuning(next, persist: true)
    }

    @discardableResult
    public func applyAudioEQPreset(_ preset: AudioEQPreset) -> Bool {
        var next = tuning
        next.applyEQPreset(preset)
        return applyTuning(next, persist: true)
    }

    @discardableResult
    public func applyGLSLShaders(_ paths: [String]? = nil) -> Bool {
        guard activeBackendType == .mpv else { return false }
        let userPaths = paths ?? MPVAdvancedConfigStore.shared.enabledShaderPaths
        return mpvBackend.applyGLSLShaders(userPaths + tuning.builtInShaderPaths)
    }

    // MARK: - PotPlayer 对标增强控制（字幕导航复读 / 连续截屏 / 4 档跳转 / 画质补帧 / 3D VR / 声道变调 / 原盘标题）

    @discardableResult
    public func seekSubtitle(delta: Int) -> Bool {
        guard delta != 0 else { return false }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        if activeBackendType == .mpv, mpvBackend.seekSubtitle(delta: delta) {
            currentTime = mpvBackend.currentTime
            return true
        }
        guard !activeSubtitleCues.isEmpty else { return false }
        let now = currentTime
        let target: SubtitleCue?
        if delta > 0 {
            target = activeSubtitleCues.first { $0.startTime > now + 0.15 }
        } else {
            target = activeSubtitleCues.last { $0.startTime < now - 0.5 }
        }
        guard let target else { return false }
        seek(to: target.startTime, exact: true)
        return true
    }

    public func currentSubtitleCue(at time: Double? = nil) -> SubtitleCue? {
        let t = time ?? currentTime
        if let hit = activeSubtitleCues.first(where: { t >= $0.startTime - 0.05 && t <= $0.endTime + 0.15 }) {
            return hit
        }
        return activeSubtitleCues.last(where: { $0.startTime <= t })
    }

    public func loadSubtitleBrowserCues(from url: URL) {
        guard url.isFileURL else { return }
        let ext = url.pathExtension.lowercased()
        guard ["srt", "vtt", "ass", "ssa"].contains(ext) else { return }
        let parsed = SubtitleDocumentParser.parse(fileURL: url, forcedEncoding: tuning.subtitleEncoding)
        if !parsed.isEmpty {
            activeSubtitleCues = parsed
        }
    }

    public func setSubtitleBrowserCues(_ cues: [SubtitleCue]) {
        activeSubtitleCues = cues
    }

    @discardableResult
    public func toggleSentenceRepeat() -> SubtitleCue? {
        if sentenceRepeatCue != nil {
            sentenceRepeatCue = nil
            return nil
        }
        if let cue = currentSubtitleCue() ?? activeSubtitleCues.first {
            sentenceRepeatCue = cue
            seek(to: cue.startTime, exact: true)
            return cue
        }
        if activeBackendType == .mpv, let win = mpvBackend.queryCurrentSubtitleWindow() {
            let liveCue = SubtitleCue(id: -1, startTime: win.start, endTime: win.end, text: win.text)
            sentenceRepeatCue = liveCue
            seek(to: liveCue.startTime, exact: true)
            return liveCue
        }
        return nil
    }

    public func repeatSubtitleCue(_ cue: SubtitleCue?) {
        sentenceRepeatCue = cue
        if let cue {
            seek(to: cue.startTime, exact: true)
            if !state.isPlaying { play() }
        }
    }

    @discardableResult
    public func setSubtitleSpeed(_ speed: Double) -> Bool {
        var next = tuning
        next.subtitleSpeed = PlaybackTuning.clampedSubtitleSpeed(speed)
        return applyTuning(next, persist: false)
    }

    public func seekTier(_ tier: SeekTier, forward: Bool) {
        let prefs = SeekStepPreferences.load()
        let delta = prefs.seconds(for: tier) * (forward ? 1.0 : -1.0)
        seekBy(delta: delta, exact: !prefs.preferKeyframeSeek)
    }

    public func startContinuousScreenshot(intervalSeconds: Double = 2.0, maxFrames: Int = 60) {
        stopContinuousScreenshot()
        guard currentMediaURL != nil else { return }
        let safeInterval = intervalSeconds.isFinite ? min(max(intervalSeconds, 0.5), 60.0) : 2.0
        let safeMax = min(max(maxFrames, 1), 300)
        isContinuousScreenshotActive = true
        continuousScreenshotCount = 0
        continuousScreenshotToken &+= 1
        let capturedToken = continuousScreenshotToken
        let capturedGen = playbackGeneration
        continuousScreenshotTask = Task { @MainActor [weak self] in
            while let self,
                  !Task.isCancelled,
                  self.playbackGeneration == capturedGen,
                  self.continuousScreenshotToken == capturedToken,
                  self.isContinuousScreenshotActive {
                guard self.continuousScreenshotCount < safeMax else { break }
                if (try? await self.captureScreenshot(copyToClipboard: false)) != nil {
                    self.continuousScreenshotCount += 1
                }
                do {
                    try await Task.sleep(for: .milliseconds(Int((safeInterval * 1000).rounded())))
                } catch {
                    break
                }
            }
            if let self,
               self.playbackGeneration == capturedGen,
               self.continuousScreenshotToken == capturedToken {
                self.isContinuousScreenshotActive = false
                self.continuousScreenshotTask = nil
            }
        }
    }

    public func stopContinuousScreenshot() {
        continuousScreenshotToken &+= 1
        continuousScreenshotTask?.cancel()
        continuousScreenshotTask = nil
        isContinuousScreenshotActive = false
    }

    @discardableResult
    public func selectDiscTitle(index: Int) -> Bool {
        guard activeBackendType == .mpv, discTitles.indices.contains(index) else { return false }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        let ok = mpvBackend.selectDiscTitle(index: index)
        if ok {
            currentDiscTitleIndex = index
            syncStateFromActivePlayer()
        }
        return ok
    }

    @discardableResult
    public func setMotionInterpolation(_ enabled: Bool) -> Bool {
        var next = tuning
        next.motionInterpolation = enabled
        return applyTuning(next, persist: true)
    }

    @discardableResult
    public func setEnhancementPreset(_ preset: BuiltInEnhancementPreset) -> Bool {
        var next = tuning
        next.enhancementPreset = preset
        return applyTuning(next, persist: true)
    }

    @discardableResult
    public func setProjectionMode(_ mode: VideoProjectionMode) -> Bool {
        var next = tuning
        next.projectionMode = mode
        if !mode.isVRInteractive {
            next.vrYaw = 0
            next.vrPitch = 0
            next.vrFOV = 90
        }
        return applyTuning(next, persist: false)
    }

    public func adjustVRViewport(deltaYaw: Double, deltaPitch: Double, deltaFOV: Double = 0) {
        guard tuning.projectionMode.isVRInteractive else { return }
        let safeDY = deltaYaw.isFinite ? deltaYaw : 0
        let safeDP = deltaPitch.isFinite ? deltaPitch : 0
        let safeDF = deltaFOV.isFinite ? deltaFOV : 0
        var next = tuning
        next.vrYaw = PlaybackTuning.clampedVRYaw(next.vrYaw + safeDY)
        next.vrPitch = PlaybackTuning.clampedVRPitch(next.vrPitch + safeDP)
        next.vrFOV = PlaybackTuning.clampedVRFOV(next.vrFOV + safeDF)
        _ = applyTuning(next, persist: false)
    }

    public func resetVRViewport() {
        guard tuning.projectionMode.isVRInteractive else { return }
        var next = tuning
        next.vrYaw = 0
        next.vrPitch = 0
        next.vrFOV = 90
        _ = applyTuning(next, persist: false)
    }

    @discardableResult
    public func setAudioChannelMode(_ mode: AudioChannelMode) -> Bool {
        var next = tuning
        next.audioChannelMode = mode
        return applyTuning(next, persist: true)
    }

    @discardableResult
    public func setDialogueEnhancement(_ enabled: Bool) -> Bool {
        var next = tuning
        next.dialogueEnhancement = enabled
        return applyTuning(next, persist: true)
    }

    @discardableResult
    public func setExclusiveAudioOutput(_ enabled: Bool) -> Bool {
        var next = tuning
        next.exclusiveAudioOutput = enabled
        return applyTuning(next, persist: true)
    }

    public func setAudioOutputChannelLayout(_ layout: AudioOutputChannelLayout) {
        audioOutputChannelLayout = layout
        AudioOutputChannelLayout.saved = layout
        PlaybackAudioSession.applyChannelLayout(layout)
        _ = (mpvBackend.driver as? DynamicLibMPVDriver)?.selectAudio(channels: layout.mpvValue)
    }

    public func setBluetoothAudioDelayOffset(_ offset: Double) {
        AudioRouteLatencyManager.shared.bluetoothDelayOffset = offset
        applyEffectiveAudioDelay(bluetoothOffsetOverride: offset)
    }

    private func applyEffectiveAudioDelay(
        isBluetoothOverride: Bool? = nil,
        bluetoothOffsetOverride: Double? = nil
    ) {
        let mgr = AudioRouteLatencyManager.shared
        let effective = BluetoothAudioDelaySettings.effectiveAudioDelay(
            baseDelay: userAudioDelay,
            isBluetoothActive: isBluetoothOverride ?? mgr.isBluetoothOutputActive,
            bluetoothOffset: bluetoothOffsetOverride ?? mgr.bluetoothDelayOffset
        )
        if activeBackendType == .mpv {
            mpvBackend.setAudioDelay(effective)
        }
    }

    private func syncTVDisplayCriteriaIfNeeded() {
        if activeBackendType == .avPlayer {
            TVDisplayCriteriaManager.shared.applyFromAVPlayerItem(avBackend.avPlayer.currentItem)
        } else if let target = (mpvBackend.driver as? DynamicLibMPVDriver)?.queryDisplayMatchTarget() {
            TVDisplayCriteriaManager.shared.apply(target: target)
        }
    }

    /// 针对 MKV/M2TS 尝试切换到原生 CMAF-HLS `AVPlayer` 管线（解锁 AirPlay 2 原生视频投屏、杜比视界与空间音频）。
    @discardableResult
    public func switchToNativeAirPlayRemuxIfPossible() async -> Bool {
        guard let mediaURL = currentMediaURL else { return false }
        if activeBackendType == .avPlayer { return true }
        let capturedGen = playbackGeneration
        let resumePos = currentTime
        let wasPlaying = state.isPlaying
        let savedHeaders = currentHeaders
        let savedVolume = volume
        let savedMuted = isMuted
        let savedRate = playbackRate
        let ext = (lastRoutingHints?.containerExtension ?? mediaURL.pathExtension).lowercased()
        let nativeContainers: Set<String> = ["mp4", "mov", "m4v", "m3u8"]
        let playbackURL: URL
        var newRemux: NativeDolbyRemuxSession?
        if nativeContainers.contains(ext) {
            playbackURL = mediaURL
        } else if let remux = await NativeDolbyRemuxSession.start(url: mediaURL, headers: savedHeaders, requireDolbyOrAtmos: false) {
            guard playbackGeneration == capturedGen, !Task.isCancelled else {
                remux.stop()
                return false
            }
            newRemux = remux
            playbackURL = remux.playlistURL
        } else {
            return false
        }
        guard playbackGeneration == capturedGen, !Task.isCancelled else {
            newRemux?.stop()
            return false
        }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        isRoutingInProgress = true
        defer {
            if playbackGeneration == capturedGen {
                isRoutingInProgress = false
            }
        }
        mpvBackend.pause()
        mpvBackend.stop()
        activeNativeRemuxSession?.stop()
        activeNativeRemuxSession = newRemux
        isUsingNativeDolbyRemux = (newRemux != nil)
        nativeDolbyRemuxProbe = newRemux?.probe
        activeBackendType = .avPlayer
        do {
            try await avBackend.load(url: playbackURL, startPosition: resumePos, headers: newRemux == nil ? savedHeaders : nil)
            guard playbackGeneration == capturedGen, !Task.isCancelled else {
                newRemux?.stop()
                return false
            }
            avBackend.setVolume(savedVolume)
            avBackend.setMuted(savedMuted)
            avBackend.setRate(savedRate)
            syncStateFromActivePlayer()
            syncTVDisplayCriteriaIfNeeded()
            if wasPlaying { play() }
            return true
        } catch {
            newRemux?.stop()
            guard playbackGeneration == capturedGen else { return false }
            activeNativeRemuxSession = nil
            isUsingNativeDolbyRemux = false
            nativeDolbyRemuxProbe = nil
            activeBackendType = .mpv
            try? await mpvBackend.load(url: mediaURL, startPosition: resumePos, headers: savedHeaders, container: ext)
            guard playbackGeneration == capturedGen else { return false }
            mpvBackend.setVolume(savedVolume)
            mpvBackend.setMuted(savedMuted)
            mpvBackend.setRate(savedRate)
            applyEffectiveAudioDelay()
            syncStateFromActivePlayer()
            if wasPlaying { play() }
            return false
        }
    }

    @discardableResult
    public func setAudioPitch(correction: Bool? = nil, semitones: Double? = nil) -> Bool {
        var next = tuning
        if let correction { next.audioPitchCorrection = correction }
        if let semitones { next.audioPitchSemitones = PlaybackTuning.clampedPitchSemitones(semitones) }
        return applyTuning(next, persist: true)
    }

    public func recomputeDetectedSegments() {
        var merged = Self.detectSegments(from: chapters, duration: duration)
        var scopes = currentIntroOutroScopeCandidates
        if let url = currentMediaURL {
            scopes.append(url.deletingPathExtension().lastPathComponent)
            if url.isFileURL {
                scopes.append(url.deletingLastPathComponent().lastPathComponent)
            }
        }
        let customSegments = IntroOutroSkipRuleStore.shared.synthesizedSegments(for: scopes, duration: duration)
        for seg in customSegments where !merged.contains(where: { $0.kind == seg.kind }) {
            merged.append(seg)
        }
        detectedSegments = merged
    }

    private func cleanupExtractedArchives() {
        for dir in archiveCleanupDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        archiveCleanupDirectories.removeAll()
    }

    @discardableResult
    public func executeMPVCommand(_ args: [String]) -> Bool {
        guard activeBackendType == .mpv else { return false }
        return mpvBackend.executeMPVCommand(args)
    }

    @discardableResult
    public func setMPVStringProperty(_ key: String, value: String) -> Bool {
        guard activeBackendType == .mpv else { return false }
        return mpvBackend.setMPVStringProperty(key, value: value)
    }

    public func queryMPVStringProperty(_ key: String) -> String? {
        guard activeBackendType == .mpv else { return nil }
        return mpvBackend.queryMPVStringProperty(key)
    }

    /// 跨内核视频截图（MPV 通过 `screenshot-raw` + 系统原生 ImageIO 编码，支持含字幕/纯画面与 10-bit/HDR；AVPlayer 通过实时解码帧/抽帧），并支持自动复制剪贴板。
    public func captureScreenshot(
        includeSubtitles: Bool? = nil,
        format: ScreenshotFormat? = nil,
        directory: URL? = nil,
        copyToClipboard: Bool? = nil
    ) async throws -> ScreenshotResult {
        guard let mediaURL = currentMediaURL else {
            throw PlayerError.unsupportedFeature(uiText("当前没有正在播放的视频", "No active video to capture"))
        }
        let prefs = ScreenshotPreferences.load()
        if screenshotPreferences != prefs {
            screenshotPreferences = prefs
        }
        let useSubtitles = includeSubtitles ?? prefs.includeSubtitles
        let requestedFormat = format ?? prefs.format
        let effectiveFormat = requestedFormat.effectiveWritableFormat
        let useCopy = copyToClipboard ?? prefs.copyToClipboard
        let destDir = directory ?? prefs.resolvedDirectoryURL()
        let destURL = try ScreenshotImageHelper.makeDestinationURL(
            in: destDir,
            mediaName: mediaURL.lastPathComponent,
            timestampSeconds: currentTime,
            format: effectiveFormat
        )

        let capturedInfo: ScreenshotImageInfo?
        if activeBackendType == .mpv {
            let ok = mpvBackend.saveScreenshot(to: destURL, includeSubtitles: useSubtitles, format: effectiveFormat)
            guard ok else {
                let detail = mpvBackend.lastScreenshotError
                throw PlayerError.loadFailed(
                    detail ?? uiText("MPV 截图失败，请稍后重试", "MPV screenshot failed")
                )
            }
            capturedInfo = mpvBackend.lastCapturedScreenshotInfo
        } else {
            let frame = try await avBackend.captureCurrentFrame()
            try ScreenshotImageHelper.write(frame, to: destURL, format: effectiveFormat)
            capturedInfo = ScreenshotImageInfo(image: frame)
        }

        let copied = useCopy ? ScreenshotImageHelper.copyFileToClipboard(destURL) : false
        return ScreenshotResult(
            fileURL: destURL,
            copiedToClipboard: copied,
            format: effectiveFormat,
            width: capturedInfo?.width ?? 0,
            height: capturedInfo?.height ?? 0,
            bitsPerComponent: capturedInfo?.bitsPerComponent ?? 0,
            colorSpaceName: capturedInfo?.colorSpaceName
        )
    }

    public func frameStep() {
        guard activeBackendType == .mpv else { return }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        if state.isPlaying { pause() }
        mpvBackend.frameStep()
        currentTime = mpvBackend.currentTime
    }

    public func frameBackStep() {
        guard activeBackendType == .mpv else { return }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        if state.isPlaying { pause() }
        mpvBackend.frameBackStep()
        currentTime = mpvBackend.currentTime
    }

    public static func detectSegments(from chapters: [MediaChapter], duration: Double) -> [MediaSegment] {
        guard !chapters.isEmpty else { return [] }
        let introRegex = try? NSRegularExpression(
            pattern: #"(?i)^(?:opening(?:\s+credits?)?|intro(?:duction)?|op(?:\s*\d+)?|title\s*sequence|片头(?:曲)?|开场|主题曲)$"#
        )
        let outroRegex = try? NSRegularExpression(
            pattern: #"(?i)^(?:ending(?:\s+credits?)?|outro|end\s*credits?|credits?|ed(?:\s*\d+)?|片尾(?:曲)?|演职员表)$"#
        )
        var result: [MediaSegment] = []
        for (idx, chapter) in chapters.enumerated() {
            let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            let rawEnd = chapter.endTime ?? (idx + 1 < chapters.count ? chapters[idx + 1].startTime : duration)
            let end = duration > 0 ? min(rawEnd, duration) : rawEnd
            guard end.isFinite, end > chapter.startTime else { continue }
            let span = end - chapter.startTime
            guard span >= 15 && span <= 360 else { continue }
            if let introRegex, introRegex.firstMatch(in: trimmed, range: range) != nil,
               duration <= 0 || chapter.startTime < max(duration * 0.45, 600) {
                result.append(MediaSegment(kind: .intro, startTime: chapter.startTime, endTime: end))
            } else if let outroRegex, outroRegex.firstMatch(in: trimmed, range: range) != nil,
                      duration > 0 && chapter.startTime >= duration * 0.55 && chapter.startTime < duration {
                result.append(MediaSegment(kind: .outro, startTime: chapter.startTime, endTime: end))
            }
        }
        return result
    }

    #if os(iOS) || os(tvOS)
    @MainActor private static var activeIdleTimerAssertions: Int = 0
    @MainActor private static func acquireIdleTimerAssertion() {
        activeIdleTimerAssertions += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }
    @MainActor private static func releaseIdleTimerAssertion() {
        activeIdleTimerAssertions = max(0, activeIdleTimerAssertions - 1)
        if activeIdleTimerAssertions == 0 {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
    #endif

    private func updateIdleSleepAssertion(playing: Bool) {
        #if os(macOS)
        if playing {
            if sleepActivityToken == nil {
                sleepActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .userInitiated],
                    reason: "Orbiray Video Playback"
                )
            }
        } else if let token = sleepActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivityToken = nil
        }
        #elseif os(iOS) || os(tvOS)
        if playing {
            if !didDisableIdleTimer {
                Self.acquireIdleTimerAssertion()
                didDisableIdleTimer = true
            }
        } else if didDisableIdleTimer {
            Self.releaseIdleTimerAssertion()
            didDisableIdleTimer = false
        }
        #endif
    }

    private enum RestoredSubtitleIntent: Equatable {
        case none
        case disabled
        case embeddedMatched
        case pendingMatch(externalFilename: String?, preference: PlaybackTrackPreference)
    }

    private struct PendingContinuityState {
        let generation: UInt64
        let preference: PlaybackTrackPreference
        var needsAudio: Bool
        var needsSubtitle: Bool
        var externalSubtitles: [URL]
    }

    @Published public private(set) var didExplicitlyDisableSubtitle: Bool = false
    @Published public var isPictureInPictureActive: Bool = false
    /// 当用户修改音轨、字幕、倍速或延迟时触发，供上层持久化每片播放偏好。
    public var onPreferenceChanged: ((PlaybackTrackPreference) -> Void)?
    private var restoredSubtitleIntent: RestoredSubtitleIntent = .none
    private var activeExternalSubtitleURLs: [URL] = []
    private var pendingContinuity: PendingContinuityState?
    private var pendingUserAudioSelection: (id: Int, generation: UInt64)?
    private var pendingUserSubtitleSelection: (id: Int, generation: UInt64)?

    private func resetPerMediaDefaults() {
        stopContinuousScreenshot()
        sentenceRepeatCue = nil
        activeSubtitleCues = []
        discTitles = []
        currentDiscTitleIndex = 0
        lastAppliedAutoProfiles = []
        didAutoSkipIntroForCurrentMedia = false
        pendingUserAudioSelection = nil
        pendingUserSubtitleSelection = nil
        pendingContinuity = nil
        didExplicitlyDisableSubtitle = false
        restoredSubtitleIntent = .none
        activeExternalSubtitleURLs = []
        manualChoice = false
        // 恢复用户持久化基线调优参数，确保上一部影片命中的 Auto-Profile 不会跨片泄漏污染下一部影片。
        var baseline = PlaybackTuning.loadPersisted()
        baseline.secondary = -1
        baseline.secondarySubtitleDelay = 0
        baseline.subtitleSpeed = 1.0
        baseline.projectionMode = .flat2D
        baseline.vrYaw = 0
        baseline.vrPitch = 0
        baseline.vrFOV = 90
        baseline.audioPitchSemitones = 0
        baseline.resetVideoGeometry()
        tuning = baseline
        mpvBackend.desiredTuning = baseline
        avBackend.desiredSubtitleTuning = baseline
        syncPublishedTuningFields(from: baseline)
        abLoopA = nil
        abLoopB = nil
        mpvBackend.setABLoop(a: nil, b: nil)
        mpvBackend.setRate(1.0)
        avBackend.setRate(1.0)
        mpvBackend.setSubtitleDelay(0)
        avBackend.setSubtitleDelay(0)
        mpvBackend.setAudioDelay(0)
        avBackend.setAudioDelay(0)
        playbackRate = 1.0
        subtitleDelay = 0
        audioDelay = 0
        userAudioDelay = 0
    }

    private static func extractedExternalSubtitleFilename(from title: String?) -> String? {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        for prefix in ["外挂 · ", "External · "] {
            if raw.hasPrefix(prefix) {
                let name = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : name
            }
        }
        let ext = URL(fileURLWithPath: raw).pathExtension.lowercased()
        if ["srt", "ass", "ssa", "vtt", "sub", "sup", "idx", "smi", "sami"].contains(ext) {
            return URL(fileURLWithPath: raw).lastPathComponent
        }
        return nil
    }

    private static func matchesExternalSubtitleChoice(_ choiceName: String, savedFilename: String) -> Bool {
        if choiceName.caseInsensitiveCompare(savedFilename) == .orderedSame {
            return true
        }
        let choiceLeaf = URL(fileURLWithPath: choiceName).lastPathComponent
        let savedLeaf = URL(fileURLWithPath: savedFilename).lastPathComponent
        return choiceLeaf.caseInsensitiveCompare(savedLeaf) == .orderedSame
    }

    public func currentTrackPreference() -> PlaybackTrackPreference {
        let selectedAudio = audioTracks.first(where: \.isSelected)
        let selectedSub = subtitleTracks.first(where: \.isSelected)
        // 严格区分“未选择/无偏好”与“用户显式关闭字幕”：只有显式关闭才记录 subtitleDisabled = true。
        let subDisabled = selectedSub == nil && didExplicitlyDisableSubtitle
        return PlaybackTrackPreference(
            audioTrackId: selectedAudio?.id,
            audioLanguage: selectedAudio?.language,
            audioTitle: selectedAudio?.title,
            subtitleDisabled: subDisabled,
            subtitleTrackId: subDisabled ? nil : selectedSub?.id,
            subtitleLanguage: subDisabled ? nil : selectedSub?.language,
            subtitleTitle: subDisabled ? nil : selectedSub?.title,
            playbackRate: Double(playbackRate),
            subtitleDelay: supportsDelayAdjustment ? subtitleDelay : nil,
            audioDelay: supportsDelayAdjustment ? audioDelay : nil,
            updated: Date()
        )
    }

    /// 按已保存的每片偏好恢复倍速、延迟（仅在支持内核时）、音轨与字幕（含显式关闭 `-1`）。
    public func applySavedPreference(_ pref: PlaybackTrackPreference) {
        if let rate = pref.playbackRate, rate.isFinite, rate >= 0.25, rate <= 8.0,
           abs(Double(playbackRate) - rate) > 0.01 {
            activePlayer.setRate(Float(rate))
            playbackRate = activePlayer.playbackRate
        }
        if supportsDelayAdjustment {
            if let subDelay = pref.subtitleDelay, subDelay.isFinite, abs(subtitleDelay - subDelay) > 0.005 {
                activePlayer.setSubtitleDelay(subDelay)
                subtitleDelay = activePlayer.subtitleDelay
            }
            if let audDelay = pref.audioDelay, audDelay.isFinite, abs(audioDelay - audDelay) > 0.005 {
                userAudioDelay = audDelay
                audioDelay = audDelay
                applyEffectiveAudioDelay()
            }
        }
        if let audioId = pref.matchedAudioTrackId(in: audioTracks) {
            let currentId = audioTracks.first(where: \.isSelected)?.id
            if currentId != audioId {
                activePlayer.selectAudioTrack(id: audioId)
                audioTracks = activePlayer.audioTracks
            }
        }
        // 严格区分“显式关闭 / 已匹配内嵌 / 待恢复外挂或延迟到达内嵌”：
        // - 显式关闭：立即生效并禁止后续 offerSubtitles 自动挂载任何外挂字幕；
        // - 内嵌已匹配：立即选中并锁定，防止 offerSubtitles 抢占；
        // - 未匹配到当前内嵌轨：记为待恢复状态，等待 offerSubtitles 按原文件名精确恢复外挂，若外挂不存在则放行同名字幕自动加载。
        if pref.subtitleDisabled {
            didExplicitlyDisableSubtitle = true
            restoredSubtitleIntent = .disabled
            manualChoice = true
            if subtitleTracks.contains(where: \.isSelected) {
                activePlayer.selectSubtitleTrack(id: -1)
                subtitleTracks = activePlayer.subtitleTracks
            }
        } else if pref.hasSubtitlePreference {
            didExplicitlyDisableSubtitle = false
            if let subId = pref.matchedSubtitleTrackId(in: subtitleTracks), subId >= 0 {
                restoredSubtitleIntent = .embeddedMatched
                manualChoice = true
                let currentId = subtitleTracks.first(where: \.isSelected)?.id
                if currentId != subId {
                    activePlayer.selectSubtitleTrack(id: subId)
                    subtitleTracks = activePlayer.subtitleTracks
                }
            } else {
                let extFilename = Self.extractedExternalSubtitleFilename(from: pref.subtitleTitle)
                if let extFilename,
                   let matchedChoice = subtitleChoices.first(where: { Self.matchesExternalSubtitleChoice($0.name, savedFilename: extFilename) }) {
                    restoredSubtitleIntent = .embeddedMatched
                    choose(matchedChoice)
                } else {
                    restoredSubtitleIntent = .pendingMatch(externalFilename: extFilename, preference: pref)
                }
            }
        }
    }

    @discardableResult
    public func applyTuning(_ next: PlaybackTuning, persist: Bool = true) -> Bool {
        var sanitized = next
        sanitized.videoRotation = PlaybackTuning.normalizedRotation(sanitized.videoRotation)
        sanitized.videoZoom = PlaybackTuning.clampedZoom(sanitized.videoZoom)
        sanitized.videoPanX = PlaybackTuning.clampedPan(sanitized.videoPanX)
        sanitized.videoPanY = PlaybackTuning.clampedPan(sanitized.videoPanY)
        sanitized.brightness = PlaybackTuning.clampedColor(sanitized.brightness)
        sanitized.contrast = PlaybackTuning.clampedColor(sanitized.contrast)
        sanitized.saturation = PlaybackTuning.clampedColor(sanitized.saturation)
        sanitized.gamma = PlaybackTuning.clampedColor(sanitized.gamma)
        sanitized.hue = PlaybackTuning.clampedColor(sanitized.hue)
        sanitized.eqBands = PlaybackTuning.normalizedEQBands(sanitized.eqBands)
        sanitized.subtitleSize = min(max(sanitized.subtitleSize, 50), 200)
        sanitized.border = min(max(sanitized.border, 0), 8)
        sanitized.subtitlePos = min(max(sanitized.subtitlePos, 50), 100)
        sanitized.subtitleMarginY = min(max(sanitized.subtitleMarginY, 0), 120)
        sanitized.subtitleBackOpacity = min(max(sanitized.subtitleBackOpacity, 0), 100)
        sanitized.subtitleShadow = min(max(sanitized.subtitleShadow, 0), 4)
        sanitized.subtitleHDRPeak = PlaybackTuning.clampedSubtitleHDRPeak(sanitized.subtitleHDRPeak)
        sanitized.subtitleGauss = PlaybackTuning.clampedSubtitleGauss(sanitized.subtitleGauss)
        sanitized.secondarySubtitleDelay = min(max(sanitized.secondarySubtitleDelay, -60), 60)
        sanitized.secondarySubtitlePos = min(max(sanitized.secondarySubtitlePos, 0), 100)
        sanitized.audioBoostPercent = min(max(sanitized.audioBoostPercent, 100), 300)
        sanitized.audioPitchSemitones = PlaybackTuning.clampedPitchSemitones(sanitized.audioPitchSemitones)
        sanitized.subtitleSpeed = PlaybackTuning.clampedSubtitleSpeed(sanitized.subtitleSpeed)
        sanitized.vrYaw = PlaybackTuning.clampedVRYaw(sanitized.vrYaw)
        sanitized.vrPitch = PlaybackTuning.clampedVRPitch(sanitized.vrPitch)
        sanitized.vrFOV = PlaybackTuning.clampedVRFOV(sanitized.vrFOV)

        let encodingChanged = sanitized.subtitleEncoding != tuning.subtitleEncoding
        let applied: Bool
        if activeBackendType == .mpv {
            guard let driver = mpvBackend.driver as? DynamicLibMPVDriver else { return false }
            applied = driver.apply(sanitized)
        } else {
            guard avBackend.avPlayer.currentItem != nil else { return false }
            // AVPlayer 仅支持基础字幕样式；若修改了 MPV 专属参数（几何、调色、EQ/滤镜等）则明确返回 false，不误报成功。
            if sanitized.hasMPVOnlyDifference(from: tuning) {
                return false
            }
            avBackend.applySubtitleTuning(sanitized)
            applied = true
        }
        if applied {
            tuning = sanitized
            mpvBackend.desiredTuning = sanitized
            avBackend.desiredSubtitleTuning = sanitized
            syncPublishedTuningFields(from: sanitized)
            if persist {
                sanitized.savePersisted()
            }
            // 若用户强制切换了字幕编码：重挂载所有外挂字幕（保留主副轨），或对内嵌字幕执行 sub-reload。
            if encodingChanged, activeBackendType == .mpv {
                if !activeExternalSubtitleURLs.isEmpty {
                    let prevExternal = activeExternalSubtitleURLs
                    let prevPrimaryTitle = subtitleTracks.first(where: \.isSelected)?.title
                    for (idx, subURL) in prevExternal.enumerated() {
                        let displayName = wrappedSubtitleDisplayNames[subURL]
                        if idx == 0 {
                            mpvBackend.loadExternalSubtitle(url: subURL, displayTitle: displayName)
                        } else {
                            _ = mpvBackend.appendExternalTrack(subURL, audio: false, displayTitle: displayName)
                        }
                    }
                    activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
                    if let prevPrimaryTitle,
                       let matched = mpvBackend.subtitleTracks.first(where: { $0.title == prevPrimaryTitle }),
                       !matched.isSelected {
                        mpvBackend.selectSubtitleTrack(id: matched.id)
                    }
                    subtitleTracks = mpvBackend.subtitleTracks
                    if let firstExternal = activeExternalSubtitleURLs.first {
                        loadSubtitleBrowserCues(from: firstExternal)
                    }
                } else {
                    mpvBackend.reloadSubtitles()
                }
            }
        }
        return applied
    }

    private func syncPublishedTuningFields(from t: PlaybackTuning) {
        subtitleScalePercent = t.subtitleSize
        subtitleColorHex = t.subtitleColor
        subtitleBorderSize = t.border
        subtitleOverrideASS = t.overrideASS
        subtitlePositionPercent = t.subtitlePos
        subtitleBackOpacityPercent = t.subtitleBackOpacity
        subtitleShadowOffset = t.subtitleShadow
        subtitleBold = t.subtitleBold
        audioBoostPercent = t.audioBoostPercent
    }

    @discardableResult
    public func applySubtitleStyle(
        size: Int? = nil,
        color: String? = nil,
        border: Int? = nil,
        overrideASS: Bool? = nil,
        position: Int? = nil,
        backOpacity: Int? = nil,
        shadow: Int? = nil,
        bold: Bool? = nil,
        fontFamily: String? = nil,
        encoding: SubtitleEncodingOption? = nil,
        marginY: Int? = nil,
        secondaryDelay: Double? = nil,
        secondaryPos: Int? = nil,
        hdrPeak: Int? = nil,
        useMargins: Bool? = nil,
        grayscale: Bool? = nil,
        gauss: Double? = nil,
        scaleByWindow: Bool? = nil
    ) -> Bool {
        var next = tuning
        if let size { next.subtitleSize = min(max(size, 50), 200) }
        if let color { next.subtitleColor = color }
        if let border { next.border = min(max(border, 0), 8) }
        if let overrideASS { next.overrideASS = overrideASS }
        if let position { next.subtitlePos = min(max(position, 50), 100) }
        if let backOpacity { next.subtitleBackOpacity = min(max(backOpacity, 0), 100) }
        if let shadow { next.subtitleShadow = min(max(shadow, 0), 4) }
        if let bold { next.subtitleBold = bold }
        if let fontFamily { next.subtitleFontFamily = fontFamily }
        if let encoding { next.subtitleEncoding = encoding }
        if let marginY { next.subtitleMarginY = min(max(marginY, 0), 120) }
        if let secondaryDelay { next.secondarySubtitleDelay = min(max(secondaryDelay, -60), 60) }
        if let secondaryPos { next.secondarySubtitlePos = min(max(secondaryPos, 0), 100) }
        if let hdrPeak { next.subtitleHDRPeak = PlaybackTuning.clampedSubtitleHDRPeak(hdrPeak) }
        if let useMargins { next.subtitleUseMargins = useMargins }
        if let grayscale { next.subtitleGrayscale = grayscale }
        if let gauss { next.subtitleGauss = PlaybackTuning.clampedSubtitleGauss(gauss) }
        if let scaleByWindow { next.subtitleScaleByWindow = scaleByWindow }
        return applyTuning(next, persist: true)
    }

    public func resetSubtitleStyle() {
        if activeBackendType == .mpv {
            applySubtitleStyle(
                size: 100,
                color: "#FFFFFF",
                border: 3,
                overrideASS: false,
                position: 100,
                backOpacity: 0,
                shadow: 0,
                bold: false,
                fontFamily: "",
                encoding: .auto,
                marginY: 22,
                secondaryDelay: 0,
                secondaryPos: 0,
                hdrPeak: 0,
                useMargins: false,
                grayscale: false,
                gauss: 0.0,
                scaleByWindow: true
            )
        } else {
            // AVPlayer 仅还原其支持的 6 项字幕样式，不触碰已持久化的 MPV 专属字段。
            applySubtitleStyle(
                size: 100,
                color: "#FFFFFF",
                border: 3,
                backOpacity: 0,
                shadow: 0,
                bold: false
            )
        }
    }

    @discardableResult
    public func setAudioBoostPercent(_ percent: Int) -> Bool {
        var next = tuning
        next.audioBoostPercent = min(max(percent, 100), 300)
        return applyTuning(next, persist: true)
    }

    @Published public private(set) var subtitleChoices: [SubtitleChoice] = []
    @Published public private(set) var fetchingChoice: UUID?
    private var importedDirectory: URL?

    public func importSubtitle(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let ext = url.pathExtension.lowercased()
        let limit = ["sub", "sup"].contains(ext) ? 128 : 10
        guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= limit * 1024 * 1024
        else { throw CocoaError(.fileReadCorruptFile) }
        let root = importedDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        importedDirectory = root
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: file)
        // Copy VobSub .sub/.idx companion file when present so MPV can decode bitmap subtitles.
        if ext == "sub" || ext == "idx" {
            let pairExt = ext == "sub" ? "idx" : "sub"
            let pairURL = url.deletingPathExtension().appendingPathExtension(pairExt)
            if FileManager.default.fileExists(atPath: pairURL.path) {
                let dstPair = dir.appendingPathComponent(pairURL.lastPathComponent)
                try? FileManager.default.copyItem(at: pairURL, to: dstPair)
            }
        }
        subtitleChoices.removeAll { $0.name == file.lastPathComponent }
        subtitleChoices.append(SubtitleChoice(url: file))
        if activeBackendType == .mpv && !activeExternalSubtitleURLs.isEmpty {
            appendExternalTrack(file, audio: false, selectSubtitle: true)
            return
        }
        loadExternalSubtitle(url: file)
    }

    /// 统一追加外挂音频或字幕轨（保留已有外挂字幕、支持 `.sup` PGS 封装并记录以便重连恢复）。
    @discardableResult
    public func appendExternalTrack(_ url: URL, audio: Bool, selectSubtitle: Bool = false) -> Bool {
        guard activeBackendType == .mpv, mpvBackend.isAvailable else { return false }
        if !audio && url.isFileURL && url.pathExtension.lowercased() == "sup" {
            subtitleJob?.cancel()
            subtitleJob = Task { [weak self] in
                do {
                    let output = try await Task.detached(priority: .userInitiated) {
                        let input = try Data(contentsOf: url, options: .mappedIfSafe)
                        let data = try PGSSubtitle.wrap(input)
                        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mks")
                        try data.write(to: path, options: .atomic)
                        return path
                    }.value
                    guard !Task.isCancelled, let self, self.activeBackendType == .mpv else {
                        try? FileManager.default.removeItem(at: output)
                        return
                    }
                    let originalName = url.lastPathComponent
                    if self.mpvBackend.appendExternalTrack(output, audio: false, displayTitle: originalName) {
                        self.wrappedSubtitles.append(output)
                        self.wrappedSubtitleDisplayNames[output] = originalName
                        self.activeExternalSubtitleURLs = self.mpvBackend.externalSubtitleURLs
                        self.subtitleTracks = self.mpvBackend.subtitleTracks
                        if selectSubtitle, let added = self.mpvBackend.subtitleTracks.last {
                            self.selectSubtitleTrack(id: added.id)
                        } else {
                            self.onPreferenceChanged?(self.currentTrackPreference())
                        }
                    } else {
                        try? FileManager.default.removeItem(at: output)
                    }
                } catch {
                    if !Task.isCancelled { self?.subtitleError = "PGS 字幕加载失败，请检查文件完整性。" }
                }
            }
            return true
        }
        guard mpvBackend.appendExternalTrack(url, audio: audio) else { return false }
        audioTracks = mpvBackend.audioTracks
        subtitleTracks = mpvBackend.subtitleTracks
        if !audio {
            activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
            didExplicitlyDisableSubtitle = false
            restoredSubtitleIntent = .embeddedMatched
            if selectSubtitle || activeSubtitleCues.isEmpty {
                loadSubtitleBrowserCues(from: url)
            }
            if selectSubtitle, let added = mpvBackend.subtitleTracks.last {
                selectSubtitleTrack(id: added.id)
                return true
            }
        }
        onPreferenceChanged?(currentTrackPreference())
        return true
    }

    private var choiceJob: Task<Void, Never>?
    private var manualChoice = false

    public func offerSubtitles(_ choices: [SubtitleChoice]) {
        subtitleChoices = choices
        switch restoredSubtitleIntent {
        case .disabled, .embeddedMatched:
            return
        case .pendingMatch(let externalFilename, let pref):
            if let externalFilename,
               let savedChoice = choices.first(where: { Self.matchesExternalSubtitleChoice($0.name, savedFilename: externalFilename) }) {
                restoredSubtitleIntent = .embeddedMatched
                choose(savedChoice)
                return
            }
            if let subId = pref.matchedSubtitleTrackId(in: subtitleTracks), subId >= 0 {
                restoredSubtitleIntent = .embeddedMatched
                manualChoice = true
                if subtitleTracks.first(where: \.isSelected)?.id != subId {
                    activePlayer.selectSubtitleTrack(id: subId)
                    subtitleTracks = activePlayer.subtitleTracks
                }
                return
            }
            // 上次保存的外挂字幕已不存在且无匹配内嵌轨：放行当前同名字幕/语言偏好匹配，避免下次重开无字幕。
            restoredSubtitleIntent = .none
        case .none:
            break
        }
        guard !manualChoice, !didExplicitlyDisableSubtitle else { return }
        let preference = MediaLanguage.subtitles.selection
        guard preference != "off" else { return }
        if preference == "auto" {
            let videoStem = currentMediaURL?.deletingPathExtension().lastPathComponent.lowercased()
            let exactMatch = videoStem.flatMap { stem in
                choices.first { choice in
                    URL(fileURLWithPath: choice.name).deletingPathExtension().lastPathComponent.lowercased() == stem
                }
            }
            if let preferred = exactMatch ?? choices.first { choose(preferred) }
        } else if let match = choices.first(where: { MediaLanguage.matchesFilename($0.name, preference) }) {
            choose(match)
        }
    }

    private func cancelChoice() {
        choiceJob?.cancel()
        choiceJob = nil
        fetchingChoice = nil
        manualChoice = true
    }

    public func choose(_ choice: SubtitleChoice) {
        cancelChoice()
        subtitleJob?.cancel()
        fetchingChoice = choice.id
        subtitleError = nil
        choiceJob = Task { [weak self] in
            let url = await choice.resolve()
            guard !Task.isCancelled, let self else { return }
            self.fetchingChoice = nil
            self.choiceJob = nil
            guard let url else {
                self.subtitleError = "无法读取外挂字幕，请检查文件或网络后重试。"
                return
            }
            self.loadExternalSubtitle(url: url)
        }
    }

    private var subtitleJob: Task<Void, Never>?
    private var switchingToMPV: Task<Void, Never>?
    private var queuedSubtitle: URL?
    private var wrappedSubtitles: [URL] = []
    private var wrappedSubtitleDisplayNames: [URL: String] = [:]
    private var reconnectToken: UInt64 = 0
    @Published public private(set) var subtitleError: String?
    @Published public private(set) var avDisplayLayerVersion: UInt64 = 0
    @Published public private(set) var mpvPiPLayerVersion: UInt64 = 0
    @Published public private(set) var videoAspectVersion: UInt64 = 0

    public func dismissSubtitleError() { subtitleError = nil }

    private func clearSubtitleJob() {
        cancelChoice()
        manualChoice = false
        subtitleChoices = []
        if let importedDirectory { try? FileManager.default.removeItem(at: importedDirectory) }
        importedDirectory = nil
        subtitleJob?.cancel()
        subtitleJob = nil
        switchingToMPV?.cancel()
        switchingToMPV = nil
        queuedSubtitle = nil
        subtitleError = nil
        for file in wrappedSubtitles { try? FileManager.default.removeItem(at: file) }
        wrappedSubtitles.removeAll()
        wrappedSubtitleDisplayNames.removeAll()
    }

    private var currentHeaders: [String: String]?

    public let mpvBackend: MPVBackend
    public let avBackend: AVBackend

    public var activePlayer: PlayerProtocol {
        switch activeBackendType {
        case .mpv:
            return mpvBackend
        case .avPlayer:
            return avBackend
        }
    }

    public init(
        mpvBackend: MPVBackend? = nil,
        avBackend: AVBackend? = nil
    ) {
        let resolvedMPV = mpvBackend ?? MPVBackend()
        let resolvedAV = avBackend ?? AVBackend()
        self.mpvBackend = resolvedMPV
        self.avBackend = resolvedAV
        self.activeBackendType = resolvedMPV.isAvailable ? .mpv : .avPlayer
        let savedTuning = PlaybackTuning.loadPersisted()
        self.tuning = savedTuning
        resolvedMPV.desiredTuning = savedTuning
        resolvedMPV.desiredSingleFileLoop = (self.loopMode == .single)
        resolvedAV.desiredSubtitleTuning = savedTuning
        syncPublishedTuningFields(from: savedTuning)
        #if os(macOS)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "Orbiray.player.volume") != nil {
            let savedVol = max(0, min(defaults.float(forKey: "Orbiray.player.volume"), 1))
            let savedMute = defaults.bool(forKey: "Orbiray.player.muted")
            self.volume = savedVol
            self.isMuted = savedMute
            if savedVol > 0.01 { self.lastNonZeroVolume = savedVol }
            resolvedMPV.setVolume(savedVol)
            resolvedMPV.setMuted(savedMute)
            resolvedAV.setVolume(savedVol)
            resolvedAV.setMuted(savedMute)
        }
        #endif
        bindCallbacks(for: resolvedMPV)
        bindCallbacks(for: resolvedAV)
        audioRouteCancellable = AudioRouteLatencyManager.shared.$isBluetoothOutputActive
            .combineLatest(AudioRouteLatencyManager.shared.$bluetoothDelayOffset)
            .dropFirst()
            .sink { [weak self] isBT, offset in
                self?.applyEffectiveAudioDelay(isBluetoothOverride: isBT, bluetoothOffsetOverride: offset)
            }
    }

    deinit {
        activeNativeRemuxSession?.stop()
        for dir in archiveCleanupDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        #if os(macOS)
        if let token = sleepActivityToken {
            ProcessInfo.processInfo.endActivity(token)
        }
        #elseif os(iOS) || os(tvOS)
        if didDisableIdleTimer {
            Task { @MainActor in
                PlayerSessionController.releaseIdleTimerAssertion()
            }
        }
        #endif
    }

    public static func recommendedBackend(
        for hints: MediaRoutingHints,
        mpvAvailable: Bool
    ) -> PlayerBackendType {
        guard mpvAvailable else {
            return .avPlayer
        }

        let nativeContainers: Set<String> = ["mp4", "mov", "m4v", "m3u8"]
        let isNativeContainer = hints.containerExtension.map { nativeContainers.contains($0.lowercased()) } ?? false

        // Apple 原生容器（MP4/MOV/M4V/HLS）：当开启原生杜比模式时优先 AVPlayer，关闭时交给 libmpv。
        if isNativeContainer {
            return hints.preferNativeDolbyMode ? .avPlayer : .mpv
        }

        return .mpv
    }

    public func load(
        url inputURL: URL,
        startPosition: Double = 0,
        headers: [String: String]? = nil,
        hints: MediaRoutingHints? = nil,
        autoPlay: Bool = true
    ) async throws {
        // 先递增代次占位，避免并发 load(archive) 竞态导致旧解压覆盖新媒体。
        playbackGeneration &+= 1
        let loadGen = playbackGeneration
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0

        // 若传入本地压缩包（.zip/.cbz/.rar/.7z），自动免手动解压至受控临时目录并附带同名外挂字幕。
        var url = inputURL
        var extractedArchiveSubtitles: [URL] = []
        var newArchiveDir: URL?
        if inputURL.isFileURL && ArchiveMediaExtractor.isSupportedArchive(inputURL) {
            let extracted = try await Task.detached(priority: .userInitiated) {
                try ArchiveMediaExtractor.extractPlayableMedia(from: inputURL)
            }.value
            guard !Task.isCancelled, playbackGeneration == loadGen else {
                try? FileManager.default.removeItem(at: extracted.cleanupDirectory)
                throw CancellationError()
            }
            newArchiveDir = extracted.cleanupDirectory
            url = extracted.videoURL
            extractedArchiveSubtitles = extracted.subtitleURLs
        }

        let isNewMedia = (currentMediaURL != url)
        let continuityPref: PlaybackTrackPreference?
        let continuityExternalSubtitles: [URL]
        let continuityVolume: Float
        let continuityMuted: Bool
        if isNewMedia {
            cleanupExtractedArchives()
            if let newArchiveDir {
                archiveCleanupDirectories.append(newArchiveDir)
            }
            clearSubtitleJob()
            continuityPref = nil
            continuityExternalSubtitles = []
            continuityVolume = volume
            continuityMuted = isMuted
        } else {
            if let newArchiveDir {
                archiveCleanupDirectories.append(newArchiveDir)
            }
            // 同一流重连/重载：保留现有倍速、音轨、字幕（含显式关闭与可用外挂）及音量静音状态，仅取消在途异步任务。
            let capturedPref = pendingContinuity?.preference ?? currentTrackPreference()
            let explicitSubOff = didExplicitlyDisableSubtitle || capturedPref.subtitleDisabled
            continuityPref = capturedPref
            if explicitSubOff {
                // 显式关闭字幕时绝不重新打开上次外挂字幕。
                continuityExternalSubtitles = []
            } else {
                let rawExternals = pendingContinuity?.externalSubtitles.isEmpty == false
                    ? (pendingContinuity?.externalSubtitles ?? [])
                    : activeExternalSubtitleURLs
                continuityExternalSubtitles = rawExternals.filter { !$0.isFileURL || FileManager.default.fileExists(atPath: $0.path) }
            }
            continuityVolume = volume
            continuityMuted = isMuted
            choiceJob?.cancel()
            choiceJob = nil
            fetchingChoice = nil
            subtitleJob?.cancel()
            subtitleJob = nil
            switchingToMPV?.cancel()
            switchingToMPV = nil
            queuedSubtitle = nil
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        if isNewMedia {
            reconnectAttempt = 0
            stablePlaybackTracker.reset()
            resetPerMediaDefaults()
            currentTime = max(0, startPosition.isFinite ? startPosition : 0)
            duration = 0
            chapters = []
            detectedSegments = []
            let generator = thumbnailGenerator
            Task { await generator.clear() }
        }
        lastFallbackNotice = nil
        currentMediaURL = url
        currentHeaders = headers
        lastRoutingHints = hints
        let resolvedHints = hints ?? MediaRoutingHints.inferred(from: url)
        if resolvedHints.containerExtension?.lowercased() == "avs2",
           !((mpvBackend.driver as? DynamicLibMPVDriver)?.supportsAVS2 ?? false) {
            activePlayer.stop()
            let error = PlayerError.unsupportedFeature("当前内核没有 AVS2 解码器，请使用兼容版本或由媒体服务器转码")
            state = .failed(error.localizedDescription)
            throw error
        }
        let container = resolvedHints.containerExtension?.lowercased() ?? url.pathExtension.lowercased()
        let matroska = container == "mkv" || url.pathExtension.lowercased() == "mkv"
        let remuxCandidate = matroska || container == "m2ts" || container == "ts"
        let keepMPVForExternalSubtitles = !isNewMedia && !continuityExternalSubtitles.isEmpty && mpvBackend.isAvailable

        // 释放上一条原生杜比封装会话；若开启原生杜比模式且为 MKV/M2TS（含杜比视界 Profile 5/7/8 或 E-AC-3 Atmos），
        // 自动启动零转码 CMAF-HLS（Profile 7 -> 8.1 RPU）直连 AVPlayer，解锁系统杜比视界/全景声/空间音频。
        activeNativeRemuxSession?.stop()
        activeNativeRemuxSession = nil
        isUsingNativeDolbyRemux = false
        nativeDolbyRemuxProbe = nil

        var nativeRemuxSession: NativeDolbyRemuxSession?
        if resolvedHints.preferNativeDolbyMode && remuxCandidate && !keepMPVForExternalSubtitles {
            nativeRemuxSession = await NativeDolbyRemuxSession.start(
                url: url,
                headers: headers,
                requireDolbyOrAtmos: true
            )
            guard !Task.isCancelled, playbackGeneration == loadGen else {
                nativeRemuxSession?.stop()
                throw CancellationError()
            }
        }

        let primary: PlayerBackendType
        if nativeRemuxSession != nil {
            primary = .avPlayer
        } else {
            primary = (matroska || keepMPVForExternalSubtitles)
                ? .mpv
                : Self.recommendedBackend(for: resolvedHints, mpvAvailable: mpvBackend.isAvailable)
        }
        let fallback: PlayerBackendType = (primary == .avPlayer) ? .mpv : .avPlayer
        activeNativeRemuxSession = nativeRemuxSession
        isUsingNativeDolbyRemux = (nativeRemuxSession != nil)
        nativeDolbyRemuxProbe = nativeRemuxSession?.probe

        // 停止另一个引擎避免双音频输出
        reconnectTask?.cancel()
        reconnectTask = nil
        stablePlaybackTracker.reset()
        isRoutingInProgress = true
        defer {
            if playbackGeneration == loadGen {
                isRoutingInProgress = false
            }
        }

        avBackend.honorDecoderPreferences = primary == .avPlayer && mpvBackend.isAvailable
        backend(for: fallback).stop()
        activeBackendType = primary

        if !isNewMedia, let continuityPref {
            pendingContinuity = PendingContinuityState(
                generation: loadGen,
                preference: continuityPref,
                needsAudio: continuityPref.hasAudioPreference,
                needsSubtitle: continuityExternalSubtitles.isEmpty && (continuityPref.hasSubtitlePreference || continuityPref.subtitleDisabled),
                externalSubtitles: continuityExternalSubtitles
            )
        } else {
            pendingContinuity = nil
        }

        do {
            if primary == .mpv {
                try await mpvBackend.load(url: url, startPosition: startPosition, headers: headers, container: container)
            } else {
                let avTargetURL = nativeRemuxSession?.playlistURL ?? url
                let avHeaders = nativeRemuxSession == nil ? headers : nil
                try await avBackend.load(url: avTargetURL, startPosition: startPosition, headers: avHeaders)
            }
            if isNewMedia {
                activePlayer.setRate(1.0)
                activePlayer.setSubtitleDelay(0)
                userAudioDelay = 0
                audioDelay = 0
                applyEffectiveAudioDelay()
                activePlayer.setVolume(continuityVolume)
                activePlayer.setMuted(continuityMuted)
            } else {
                activePlayer.setVolume(continuityVolume)
                activePlayer.setMuted(continuityMuted)
                applyEffectiveAudioDelay()
            }
            syncStateFromActivePlayer()
            syncTVDisplayCriteriaIfNeeded()
            if !isNewMedia {
                applyContinuityIfNeeded()
            } else {
                applyPostLoadEnhancements(for: url, extractedArchiveSubtitles: extractedArchiveSubtitles)
            }
            onPlaybackEvent?("file-loaded", ["url": url.absoluteString, "duration": duration])
            if autoPlay {
                play()
            }
        } catch let primaryError {
            if primaryError is CancellationError || Task.isCancelled {
                activeNativeRemuxSession?.stop()
                activeNativeRemuxSession = nil
                isUsingNativeDolbyRemux = false
                nativeDolbyRemuxProbe = nil
                throw CancellationError()
            }
            guard playbackGeneration == loadGen else {
                activeNativeRemuxSession?.stop()
                activeNativeRemuxSession = nil
                isUsingNativeDolbyRemux = false
                nativeDolbyRemuxProbe = nil
                throw CancellationError()
            }
            let usedNativeRemux = (nativeRemuxSession != nil)
            if usedNativeRemux {
                activeNativeRemuxSession?.stop()
                activeNativeRemuxSession = nil
                isUsingNativeDolbyRemux = false
                nativeDolbyRemuxProbe = nil
            }
            if !url.isFileURL {
                let isUnsupported: Bool
                if case PlayerError.unsupportedFeature = primaryError {
                    isUnsupported = true
                } else {
                    isUnsupported = false
                }
                // Only an explicit native codec incompatibility or local remux failure warrants falling back to MPV.
                guard primary == .avPlayer, (isUnsupported || usedNativeRemux) else {
                    backend(for: primary).stop()
                    state = .failed(primaryError.localizedDescription)
                    scheduleReconnectIfNeeded(
                        message: primaryError.localizedDescription,
                        url: url,
                        resumeOverride: startPosition
                    )
                    throw primaryError
                }
            }
            if primary == .mpv && url.isFileURL &&
               (url.hasDirectoryPath || ["mkv","iso","bdmv","mpls","vvc","266","h266"].contains(url.pathExtension.lowercased())) {
                mpvBackend.stop()
                state = .failed(primaryError.localizedDescription)
                throw primaryError
            }
            let canFallback = (fallback == .avPlayer) || mpvBackend.isAvailable
            guard canFallback else {
                state = .failed(primaryError.localizedDescription)
                throw primaryError
            }

            let preservedPosition = max(startPosition, backend(for: primary).currentTime)
            reconnectTask?.cancel()
            reconnectTask = nil
            backend(for: primary).stop()
            if fallback == .mpv {
                activeNativeRemuxSession?.stop()
                activeNativeRemuxSession = nil
                isUsingNativeDolbyRemux = false
                nativeDolbyRemuxProbe = nil
            }
            activeBackendType = fallback
            lastFallbackNotice = "Switched from \(primary.rawValue) to \(fallback.rawValue) at \(Int(preservedPosition))s: \(primaryError.localizedDescription)"

            do {
                if fallback == .mpv {
                    try await mpvBackend.load(url: url, startPosition: preservedPosition, headers: headers, container: container)
                } else {
                    try await avBackend.load(url: url, startPosition: preservedPosition, headers: headers)
                }
                if isNewMedia {
                    activePlayer.setRate(1.0)
                    activePlayer.setSubtitleDelay(0)
                    userAudioDelay = 0
                    audioDelay = 0
                    applyEffectiveAudioDelay()
                    activePlayer.setVolume(continuityVolume)
                    activePlayer.setMuted(continuityMuted)
                } else {
                    activePlayer.setVolume(continuityVolume)
                    activePlayer.setMuted(continuityMuted)
                    applyEffectiveAudioDelay()
                }
                syncStateFromActivePlayer()
                syncTVDisplayCriteriaIfNeeded()
                if !isNewMedia {
                    applyContinuityIfNeeded()
                } else {
                    applyPostLoadEnhancements(for: url, extractedArchiveSubtitles: extractedArchiveSubtitles)
                }
                onPlaybackEvent?("file-loaded", ["url": url.absoluteString, "duration": duration])
                if autoPlay {
                    play()
                }
            } catch let fallbackError {
                if fallbackError is CancellationError || Task.isCancelled { throw CancellationError() }
                if playbackGeneration == loadGen {
                    state = .failed(fallbackError.localizedDescription)
                    if !url.isFileURL {
                        scheduleReconnectIfNeeded(
                            message: fallbackError.localizedDescription,
                            url: url,
                            resumeOverride: preservedPosition
                        )
                    }
                }
                throw fallbackError
            }
        }
    }

    public func togglePlayPause() {
        if state.isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        activePlayer.play()
        syncStateFromActivePlayer()
    }

    public func pause() {
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        activePlayer.pause()
        syncStateFromActivePlayer()
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        guard seconds.isFinite else { return }
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        activePlayer.seek(to: seconds, exact: exact)
        currentTime = activePlayer.currentTime
        onPlaybackEvent?("seek", ["time": currentTime])
    }

    public func seekBy(delta seconds: Double, exact: Bool = false) {
        guard seconds.isFinite, seconds != 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let baseTime: Double
        if let pending = pendingRelativeSeekTarget, (now - pendingRelativeSeekUptime) <= 0.85 {
            baseTime = pending
        } else {
            baseTime = currentTime
        }
        let rawTarget = baseTime + seconds
        let clamped = max(0, duration > 0 ? min(rawTarget, duration) : rawTarget)
        // 短步长快进快退（≤20s，如左右方向键 ±5s / ±10s）必须使用精确帧定位：
        // 在长 GOP（8~12s 关键帧间隔）视频中，若使用 absolute+keyframes，+5s 会向后吸附回上一个关键帧，导致卡在同一时间点反复循环。
        let effectiveExact = exact || abs(seconds) <= 20.0
        if effectiveExact {
            pendingRelativeSeekTarget = clamped
            pendingRelativeSeekUptime = now
        } else {
            // 非精确关键帧大跳实际落点可能早于目标，不保留为下一次短跳基点，避免随后按 -5s 反而向前跳。
            pendingRelativeSeekTarget = nil
            pendingRelativeSeekUptime = 0
        }
        activePlayer.seek(to: clamped, exact: effectiveExact)
        currentTime = activePlayer.currentTime
        onPlaybackEvent?("seek", ["time": currentTime])
    }

    public func setRate(_ rate: Float, persist: Bool = true) {
        activePlayer.setRate(rate)
        playbackRate = activePlayer.playbackRate
        if persist {
            onPreferenceChanged?(currentTrackPreference())
        }
    }

    public func setVolume(_ volume: Float) {
        activePlayer.setVolume(volume)
        self.volume = activePlayer.volume
        self.isMuted = activePlayer.isMuted
        if self.volume > 0.01 {
            lastNonZeroVolume = self.volume
        }
        #if os(macOS)
        UserDefaults.standard.set(self.volume, forKey: "Orbiray.player.volume")
        UserDefaults.standard.set(self.isMuted, forKey: "Orbiray.player.muted")
        #endif
    }

    public func setMuted(_ muted: Bool) {
        if !muted && volume <= 0.001 {
            let restored = max(0.25, lastNonZeroVolume)
            activePlayer.setVolume(restored)
            self.volume = activePlayer.volume
        }
        activePlayer.setMuted(muted)
        self.isMuted = activePlayer.isMuted
        #if os(macOS)
        UserDefaults.standard.set(self.volume, forKey: "Orbiray.player.volume")
        UserDefaults.standard.set(self.isMuted, forKey: "Orbiray.player.muted")
        #endif
    }

    public func toggleMute() {
        if isMuted || volume <= 0.001 {
            setMuted(false)
        } else {
            setMuted(true)
        }
    }

    public func selectAudioTrack(id: Int) {
        let gen = playbackGeneration
        pendingUserAudioSelection = nil
        pendingContinuity?.needsAudio = false
        activePlayer.selectAudioTrack(id: id)
        audioTracks = activePlayer.audioTracks
        if audioTracks.first(where: \.isSelected)?.id == id {
            onPreferenceChanged?(currentTrackPreference())
        } else if audioTracks.contains(where: { $0.id == id }) {
            // 异步轨道切换（如 AVPlayer）：等真实切换到目标轨道后再保存偏好，防止记录旧轨 ID。
            pendingUserAudioSelection = (id: id, generation: gen)
        }
    }

    public func selectSubtitleTrack(id: Int) {
        cancelChoice()
        subtitleJob?.cancel()
        queuedSubtitle = nil
        subtitleError = nil
        let gen = playbackGeneration
        pendingUserSubtitleSelection = nil
        pendingContinuity?.needsSubtitle = false
        pendingContinuity?.externalSubtitles = []
        didExplicitlyDisableSubtitle = (id < 0)
        restoredSubtitleIntent = (id < 0) ? .disabled : .embeddedMatched
        if id < 0 {
            activeExternalSubtitleURLs = []
        } else if let target = subtitleTracks.first(where: { $0.id == id }),
                  !target.title.hasPrefix("外挂 · ") && !target.title.hasPrefix("External · ") {
            activeExternalSubtitleURLs = []
        }
        if id < 0 || id == tuning.secondary {
            if tuning.secondary != -1 {
                tuning.secondary = -1
            }
            mpvBackend.desiredTuning.secondary = -1
        }
        activePlayer.selectSubtitleTrack(id: id)
        subtitleTracks = activePlayer.subtitleTracks
        if id < 0 {
            if subtitleTracks.allSatisfy({ !$0.isSelected }) {
                onPreferenceChanged?(currentTrackPreference())
            } else {
                pendingUserSubtitleSelection = (id: -1, generation: gen)
            }
        } else if subtitleTracks.first(where: \.isSelected)?.id == id {
            onPreferenceChanged?(currentTrackPreference())
        } else if subtitleTracks.contains(where: { $0.id == id }) {
            pendingUserSubtitleSelection = (id: id, generation: gen)
        }
    }

    public func setSubtitleDelay(_ seconds: Double) {
        guard supportsDelayAdjustment else { return }
        activePlayer.setSubtitleDelay(seconds)
        subtitleDelay = activePlayer.subtitleDelay
        onPreferenceChanged?(currentTrackPreference())
    }

    public func setAudioDelay(_ seconds: Double) {
        guard supportsDelayAdjustment else { return }
        userAudioDelay = seconds
        audioDelay = seconds
        applyEffectiveAudioDelay()
        onPreferenceChanged?(currentTrackPreference())
    }

    public func loadExternalSubtitle(url: URL, preserveExistingBrowserCues: Bool = false) {
        cancelChoice()
        subtitleJob?.cancel()
        subtitleError = nil
        guard mpvBackend.isAvailable else {
            subtitleError = "当前没有可用的 MPV 引擎，无法加载外挂字幕。"
            return
        }
        guard url.isFileURL, url.pathExtension.lowercased() == "sup" else {
            if !preserveExistingBrowserCues {
                loadSubtitleBrowserCues(from: url)
            }
            attachSubtitleOrSwitch(url)
            return
        }
        subtitleJob = Task { [weak self] in
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    let input = try Data(contentsOf: url, options: .mappedIfSafe)
                    let data = try PGSSubtitle.wrap(input)
                    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mks")
                    try data.write(to: path, options: .atomic)
                    return path
                }.value
                guard !Task.isCancelled, let self else {
                    try? FileManager.default.removeItem(at: output)
                    return
                }
                self.wrappedSubtitles.append(output)
                self.wrappedSubtitleDisplayNames[output] = url.lastPathComponent
                self.attachSubtitleOrSwitch(output)
            } catch {
                if !Task.isCancelled { self?.subtitleError = "PGS 字幕加载失败，请检查文件完整性。" }
            }
        }
    }

    public func enableAdvancedPlayback() {
        guard activeBackendType == .avPlayer, mpvBackend.isAvailable else { return }
        attachSubtitleOrSwitch(nil)
    }

    private func attachSubtitleOrSwitch(_ url: URL?) {
        if switchingToMPV != nil {
            if let url { queuedSubtitle = url }
            return
        }
        if activeBackendType == .avPlayer, mpvBackend.isAvailable, let mediaURL = currentMediaURL {
            // AVFoundation 无法直接渲染外挂 .srt/.ass，自动保留当前进度、倍速、音轨与字幕偏好无缝切到 MPV。
            let resumePos = currentTime
            let wasPlaying = (state == .playing || state == .buffering)
            let savedHeaders = currentHeaders
            let preservedPref = currentTrackPreference()
            let preservedVolume = volume
            let preservedMuted = isMuted
            let preservedABLoop = (abLoopA, abLoopB)
            let switchGen = playbackGeneration
            queuedSubtitle = url
            switchingToMPV = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self,
                      self.currentMediaURL == mediaURL,
                      self.playbackGeneration == switchGen else { return }
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.reconnectToken &+= 1
                self.isRoutingInProgress = true
                defer {
                    if self.playbackGeneration == switchGen {
                        self.isRoutingInProgress = false
                    }
                    if !Task.isCancelled {
                        self.switchingToMPV = nil
                        self.queuedSubtitle = nil
                    }
                }
                self.avBackend.pause()
                self.activeBackendType = .mpv
                let hasNewExternal = (self.queuedSubtitle != nil)
                self.pendingContinuity = PendingContinuityState(
                    generation: switchGen,
                    preference: preservedPref,
                    needsAudio: preservedPref.hasAudioPreference,
                    needsSubtitle: !hasNewExternal && (preservedPref.hasSubtitlePreference || preservedPref.subtitleDisabled),
                    externalSubtitles: []
                )
                do {
                    let container = self.lastRoutingHints?.containerExtension?.lowercased() ?? mediaURL.pathExtension.lowercased()
                    try await self.mpvBackend.load(url: mediaURL, startPosition: resumePos, headers: savedHeaders, container: container)
                    guard !Task.isCancelled,
                          self.currentMediaURL == mediaURL,
                          self.playbackGeneration == switchGen else { return }
                    self.avBackend.stop()
                    self.activeNativeRemuxSession?.stop()
                    self.activeNativeRemuxSession = nil
                    self.isUsingNativeDolbyRemux = false
                    self.nativeDolbyRemuxProbe = nil
                    self.mpvBackend.setVolume(preservedVolume)
                    self.mpvBackend.setMuted(preservedMuted)
                    self.mpvBackend.setABLoop(a: preservedABLoop.0, b: preservedABLoop.1)
                    if let latest = self.queuedSubtitle {
                        self.mpvBackend.loadExternalSubtitle(url: latest, displayTitle: self.wrappedSubtitleDisplayNames[latest])
                        self.checkSubtitle(latest)
                        if self.mpvBackend.externalSubtitleURLs.contains(latest) {
                            self.activeExternalSubtitleURLs = self.mpvBackend.externalSubtitleURLs
                            self.didExplicitlyDisableSubtitle = false
                            self.restoredSubtitleIntent = .embeddedMatched
                            self.subtitleTracks = self.mpvBackend.subtitleTracks
                            self.onPreferenceChanged?(self.currentTrackPreference())
                        }
                        self.pendingContinuity?.needsSubtitle = false
                    }
                    self.syncStateFromActivePlayer()
                    self.applyContinuityIfNeeded()
                    if wasPlaying {
                        self.play()
                    }
                } catch {
                    guard !Task.isCancelled, self.playbackGeneration == switchGen else { return }
                    self.pendingContinuity = nil
                    self.mpvBackend.stop()
                    self.activeBackendType = .avPlayer
                    self.syncStateFromActivePlayer()
                    if wasPlaying { self.play() }
                    self.lastFallbackNotice = "切换 MPV 内核失败：\(error.localizedDescription)"
                }
            }
            return
        }
        guard let url else { return }
        if activeBackendType == .mpv {
            mpvBackend.loadExternalSubtitle(url: url, displayTitle: wrappedSubtitleDisplayNames[url])
        } else {
            activePlayer.loadExternalSubtitle(url: url)
        }
        checkSubtitle(url)
        subtitleTracks = activePlayer.subtitleTracks
        if activeBackendType == .mpv, mpvBackend.externalSubtitleURLs.contains(url) {
            activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
            didExplicitlyDisableSubtitle = false
            restoredSubtitleIntent = .embeddedMatched
            onPreferenceChanged?(currentTrackPreference())
        }
    }

    private func applyContinuityIfNeeded() {
        guard var cont = pendingContinuity, cont.generation == playbackGeneration else {
            if pendingContinuity != nil { pendingContinuity = nil }
            return
        }

        // 先计算本次待恢复动作并立刻消费写回 pendingContinuity，防止后端同步触发 onTracksChange 导致重入、递归或重复挂载外挂字幕。
        let audioToSelect: Int?
        if cont.needsAudio, !audioTracks.isEmpty {
            if let audioId = cont.preference.matchedAudioTrackId(in: audioTracks),
               audioTracks.first(where: \.isSelected)?.id != audioId {
                audioToSelect = audioId
            } else {
                audioToSelect = nil
            }
            cont.needsAudio = false
        } else {
            audioToSelect = nil
        }

        let externalsToAttach: [URL]
        var subtitleIdToSelect: Int? = nil
        var shouldEnforceExplicitOff = false
        if cont.preference.subtitleDisabled || didExplicitlyDisableSubtitle {
            // 显式关闭字幕时绝不重新挂回外挂字幕。
            cont.externalSubtitles = []
            externalsToAttach = []
            shouldEnforceExplicitOff = true
            if !subtitleTracks.isEmpty {
                cont.needsSubtitle = false
            }
        } else if !cont.externalSubtitles.isEmpty, activeBackendType == .mpv {
            externalsToAttach = cont.externalSubtitles.filter { !$0.isFileURL || FileManager.default.fileExists(atPath: $0.path) }
            cont.externalSubtitles = []
            cont.needsSubtitle = false
        } else if cont.needsSubtitle, !subtitleTracks.isEmpty {
            externalsToAttach = []
            if let subId = cont.preference.matchedSubtitleTrackId(in: subtitleTracks), subId >= 0,
               subtitleTracks.first(where: \.isSelected)?.id != subId {
                subtitleIdToSelect = subId
            }
            cont.needsSubtitle = false
        } else {
            externalsToAttach = []
        }

        if !cont.needsAudio && !cont.needsSubtitle && cont.externalSubtitles.isEmpty {
            pendingContinuity = nil
        } else {
            pendingContinuity = cont
        }

        // 无条件重放倍速与延迟（避免底层内核重载后把 speed/delay 复位为默认而包装属性仍缓存旧值）。
        if let rate = cont.preference.playbackRate, rate.isFinite, rate >= 0.25, rate <= 8.0 {
            activePlayer.setRate(Float(rate))
            playbackRate = activePlayer.playbackRate
        }
        if supportsDelayAdjustment {
            if let subDelay = cont.preference.subtitleDelay, subDelay.isFinite {
                activePlayer.setSubtitleDelay(subDelay)
                subtitleDelay = activePlayer.subtitleDelay
            }
            if let audDelay = cont.preference.audioDelay, audDelay.isFinite {
                userAudioDelay = audDelay
                audioDelay = audDelay
                applyEffectiveAudioDelay()
            }
        }
        if let audioToSelect {
            activePlayer.selectAudioTrack(id: audioToSelect)
            audioTracks = activePlayer.audioTracks
        }
        if shouldEnforceExplicitOff {
            didExplicitlyDisableSubtitle = true
            restoredSubtitleIntent = .disabled
            activeExternalSubtitleURLs = []
            if subtitleTracks.contains(where: \.isSelected) {
                activePlayer.selectSubtitleTrack(id: -1)
                subtitleTracks = activePlayer.subtitleTracks
            }
        } else if !externalsToAttach.isEmpty, activeBackendType == .mpv {
            for (idx, subURL) in externalsToAttach.enumerated() {
                let displayName = wrappedSubtitleDisplayNames[subURL]
                if idx == 0 {
                    mpvBackend.loadExternalSubtitle(url: subURL, displayTitle: displayName)
                } else {
                    _ = mpvBackend.appendExternalTrack(subURL, audio: false, displayTitle: displayName)
                }
            }
            activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
            if !activeExternalSubtitleURLs.isEmpty {
                didExplicitlyDisableSubtitle = false
                restoredSubtitleIntent = .embeddedMatched
            }
            if externalsToAttach.count > 1,
               let preferredId = cont.preference.matchedSubtitleTrackId(in: mpvBackend.subtitleTracks),
               preferredId >= 0,
               mpvBackend.subtitleTracks.first(where: \.isSelected)?.id != preferredId {
                mpvBackend.selectSubtitleTrack(id: preferredId)
            }
            subtitleTracks = activePlayer.subtitleTracks
        } else if let subtitleIdToSelect {
            activePlayer.selectSubtitleTrack(id: subtitleIdToSelect)
            subtitleTracks = activePlayer.subtitleTracks
        }
    }

    private func checkSubtitle(_ url: URL) {
        if !mpvBackend.externalSubtitleURLs.contains(url) {
            subtitleError = "无法加载所选字幕，请检查格式或文件是否完整。"
        }
    }

    public func stop() {
        stopContinuousScreenshot()
        cleanupExtractedArchives()
        updateIdleSleepAssertion(playing: false)
        clearSubtitleJob()
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        stablePlaybackTracker.reset()
        isRoutingInProgress = false
        playbackGeneration &+= 1
        pendingRelativeSeekTarget = nil
        pendingRelativeSeekUptime = 0
        lastRoutingHints = nil
        mpvBackend.stop()
        avBackend.stop()
        activeNativeRemuxSession?.stop()
        activeNativeRemuxSession = nil
        isUsingNativeDolbyRemux = false
        nativeDolbyRemuxProbe = nil
        TVDisplayCriteriaManager.shared.reset()
        isPictureInPictureActive = false
        let generator = thumbnailGenerator
        Task { await generator.clear() }
        resetPerMediaDefaults()
        currentMediaURL = nil
        currentHeaders = nil
        state = .idle
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        chapters = []
        detectedSegments = []
    }

    // MARK: - Private

    private func backend(for type: PlayerBackendType) -> PlayerProtocol {
        switch type {
        case .mpv: return mpvBackend
        case .avPlayer: return avBackend
        }
    }

    private func scheduleReconnectIfNeeded(message: String, url: URL, resumeOverride: Double? = nil) {
        guard !url.isFileURL, reconnectTask == nil else { return }
        stablePlaybackTracker.reset()
        let structuredKind = structuredErrorClassifier?()
        let kind = structuredKind ?? Self.classifyReconnectError(message)
        let resumePos = max(currentTime, resumeOverride ?? 0)
        let decision = reconnectPolicy.evaluate(attempt: reconnectAttempt, error: kind, lastPositionSeconds: resumePos)
        guard decision.shouldRetry else { return }
        let savedHeaders = currentHeaders
        let savedHints = lastRoutingHints
        let capturedGen = playbackGeneration
        let capturedBackend = activeBackendType
        reconnectToken &+= 1
        let capturedToken = reconnectToken
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            defer {
                if let self, self.reconnectToken == capturedToken {
                    self.reconnectTask = nil
                }
            }
            do { try await Task.sleep(for: .seconds(decision.delaySeconds)) } catch { return }
            guard let self,
                  !Task.isCancelled,
                  self.currentMediaURL == url,
                  self.playbackGeneration == capturedGen,
                  self.activeBackendType == capturedBackend,
                  !self.isRoutingInProgress else { return }
            self.reconnectTask = nil
            // Retry load handles its own generation-guarded reconnect scheduling on failure.
            try? await self.load(
                url: url,
                startPosition: decision.resumePositionSeconds,
                headers: savedHeaders,
                hints: savedHints,
                autoPlay: true
            )
        }
    }

    private func bindCallbacks(for player: PlayerProtocol) {
        let type = player.backendType
        if let mpv = player as? MPVBackend {
            mpv.onChaptersChange = { [weak self] items in
                guard let self, self.activeBackendType == .mpv else { return }
                self.chapters = items
                self.recomputeDetectedSegments()
            }
            mpv.onTuningChange = { [weak self] updated in
                guard let self else { return }
                if self.tuning != updated {
                    self.tuning = updated
                    self.syncPublishedTuningFields(from: updated)
                }
            }
            mpv.onPiPDisplayLayerChange = { [weak self] in
                self?.mpvPiPLayerVersion &+= 1
            }
            mpv.onVideoAspectChange = { [weak self] _ in
                self?.videoAspectVersion &+= 1
                self?.syncTVDisplayCriteriaIfNeeded()
            }
        } else if let av = player as? AVBackend {
            av.onChaptersChange = { [weak self] items in
                guard let self, self.activeBackendType == .avPlayer else { return }
                self.chapters = items
                self.recomputeDetectedSegments()
            }
            av.onDisplayLayerChange = { [weak self] in
                self?.avDisplayLayerVersion &+= 1
            }
        }
        player.onStateChange = { [weak self] newState in
            guard let self, self.activeBackendType == type else { return }
            self.state = newState
            self.updateIdleSleepAssertion(playing: newState == .playing || newState == .buffering)
            switch newState {
            case .playing:
                self.stablePlaybackTracker.beginPlaying(uptime: ProcessInfo.processInfo.systemUptime)
                self.onPlaybackEvent?("resume", ["time": self.currentTime])
                return
            case .paused:
                self.onPlaybackEvent?("pause", ["time": self.currentTime])
            case .ended:
                self.onPlaybackEvent?("end-file", ["time": self.currentTime])
                // 单句复读临近片尾兜底
                if let repeatCue = self.sentenceRepeatCue {
                    let effStart = self.effectiveCueWindow(repeatCue).start
                    if self.activeBackendType == .avPlayer {
                        self.avBackend.seekAndPlay(to: effStart, exact: true)
                    } else {
                        self.seek(to: effStart, exact: true)
                        self.activePlayer.play()
                    }
                    self.syncStateFromActivePlayer()
                    return
                }
                // AVPlayer A-B 循环临近结尾兜底
                if self.activeBackendType == .avPlayer,
                   let a = self.abLoopA, let b = self.abLoopB, b > a + 0.1 {
                    self.avBackend.seekAndPlay(to: a, exact: true)
                    self.syncStateFromActivePlayer()
                    return
                }
                // AVPlayer 单集循环兜底（直接委托 AVBackend.play() 走异步 seek-to-zero 完成回调）
                if self.loopMode == .single && self.activeBackendType == .avPlayer {
                    self.play()
                    return
                }
            default:
                break
            }
            // Any non-playing interruption (buffering/paused/idle/failed) resets continuous stable playback accumulation.
            self.stablePlaybackTracker.reset()
            if case .failed(let message) = newState,
               !self.isRoutingInProgress,
               let url = self.currentMediaURL,
               !url.isFileURL,
               self.reconnectTask == nil {
                self.scheduleReconnectIfNeeded(message: message, url: url)
            }
        }
        player.onTimeUpdate = { [weak self] current, total in
            guard let self, self.activeBackendType == type else { return }
            if let pending = self.pendingRelativeSeekTarget,
               self.playbackRate > 1.5,
               current > pending + 0.35 {
                self.pendingRelativeSeekTarget = nil
                self.pendingRelativeSeekUptime = 0
            }
            let previousDuration = self.duration
            self.currentTime = current
            self.duration = total
            if total > 0 && abs(total - previousDuration) > 1.0 {
                self.recomputeDetectedSegments()
            }
            if case .playing = self.state {
                // 单句字幕复读循环（计入字幕延迟与时间轴倍速）
                if let repeatCue = self.sentenceRepeatCue {
                    let win = self.effectiveCueWindow(repeatCue)
                    if current >= win.end {
                        let nowUptime = ProcessInfo.processInfo.systemUptime
                        if nowUptime - self.lastSentenceRepeatJumpUptime > 0.35 {
                            self.lastSentenceRepeatJumpUptime = nowUptime
                            self.seek(to: win.start, exact: true)
                        }
                    }
                }
                // 自定义固定片头自动跳过（仅在用户开启 autoSkipIntro 且每片仅触发一次）
                if !self.didAutoSkipIntroForCurrentMedia,
                   let intro = self.detectedSegments.first(where: { $0.kind == .intro }),
                   current >= intro.startTime && current < intro.endTime - 1.5 {
                    var scopes = self.currentIntroOutroScopeCandidates
                    if let url = self.currentMediaURL {
                        scopes.append(url.deletingPathExtension().lastPathComponent)
                        if url.isFileURL { scopes.append(url.deletingLastPathComponent().lastPathComponent) }
                    }
                    if IntroOutroSkipRuleStore.shared.matchingRule(for: scopes)?.autoSkipIntro == true {
                        self.didAutoSkipIntroForCurrentMedia = true
                        self.seek(to: intro.endTime, exact: true)
                    }
                }
                // AVPlayer 软实现 A-B 循环（MPV 已由原生 ab-loop-a/ab-loop-b 处理，避免双重 seek 抖动）
                if self.activeBackendType == .avPlayer,
                   let a = self.abLoopA, let b = self.abLoopB, b > a + 0.1, current >= b {
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    if nowUptime - self.lastABLoopJumpUptime > 0.35 {
                        self.lastABLoopJumpUptime = nowUptime
                        self.seek(to: a, exact: true)
                    }
                }
                if self.stablePlaybackTracker.recordProgress(mediaTime: current, uptime: ProcessInfo.processInfo.systemUptime) {
                    self.reconnectAttempt = 0
                }
            }
        }
        player.onTracksChange = { [weak self] audio, subs in
            guard let self, self.activeBackendType == type else { return }
            self.audioTracks = audio
            self.subtitleTracks = subs
            self.applyContinuityIfNeeded()
            if case .pendingMatch(nil, let pref) = self.restoredSubtitleIntent,
               let subId = pref.matchedSubtitleTrackId(in: subs), subId >= 0 {
                self.restoredSubtitleIntent = .embeddedMatched
                self.manualChoice = true
                if subs.first(where: \.isSelected)?.id != subId {
                    self.activePlayer.selectSubtitleTrack(id: subId)
                    self.subtitleTracks = self.activePlayer.subtitleTracks
                }
            }
            var shouldEmitPreference = false
            if let pending = self.pendingUserAudioSelection {
                if pending.generation != self.playbackGeneration {
                    self.pendingUserAudioSelection = nil
                } else if audio.first(where: \.isSelected)?.id == pending.id {
                    self.pendingUserAudioSelection = nil
                    shouldEmitPreference = true
                }
            }
            if let pending = self.pendingUserSubtitleSelection {
                if pending.generation != self.playbackGeneration {
                    self.pendingUserSubtitleSelection = nil
                } else if pending.id < 0 ? subs.allSatisfy({ !$0.isSelected }) : (subs.first(where: \.isSelected)?.id == pending.id) {
                    self.pendingUserSubtitleSelection = nil
                    shouldEmitPreference = true
                }
            }
            if shouldEmitPreference {
                self.onPreferenceChanged?(self.currentTrackPreference())
            }
        }
    }

    private func syncStateFromActivePlayer() {
        state = activePlayer.state
        updateIdleSleepAssertion(playing: state == .playing || state == .buffering)
        currentTime = activePlayer.currentTime
        duration = activePlayer.duration
        playbackRate = activePlayer.playbackRate
        volume = activePlayer.volume
        isMuted = activePlayer.isMuted
        audioTracks = activePlayer.audioTracks
        subtitleTracks = activePlayer.subtitleTracks
        subtitleDelay = activePlayer.subtitleDelay
        audioDelay = userAudioDelay
        if activeBackendType == .mpv {
            chapters = mpvBackend.chapters
        } else {
            chapters = avBackend.chapters
        }
        recomputeDetectedSegments()
    }

    private func effectiveCueWindow(_ cue: SubtitleCue) -> (start: Double, end: Double) {
        let speed = PlaybackTuning.clampedSubtitleSpeed(tuning.subtitleSpeed)
        let delay = subtitleDelay.isFinite ? subtitleDelay : 0
        let start = max(0, cue.startTime / speed + delay)
        let end = max(start + 0.15, cue.endTime / speed + delay)
        return (start, end)
    }

    private func applyPostLoadEnhancements(for url: URL, extractedArchiveSubtitles: [URL]) {
        applyAutoProfilesIfNeeded(for: url)
        if activeBackendType == .mpv {
            discTitles = mpvBackend.queryDiscTitles()
        }
        for (idx, subURL) in extractedArchiveSubtitles.enumerated() {
            if idx == 0 {
                loadExternalSubtitle(url: subURL)
            } else if activeBackendType == .mpv {
                _ = appendExternalTrack(subURL, audio: false)
            }
        }
    }

    private func applyAutoProfilesIfNeeded(for url: URL) {
        guard activeBackendType == .mpv else { return }
        let ctx = mpvBackend.queryMediaContext(url: url)
            ?? PlaybackMediaContext(width: 0, height: 0, fps: 0, isHDR: false, fileExtension: url.pathExtension, filename: url.lastPathComponent)
        var candidate = tuning
        let matched = PlaybackAutoProfileStore.shared.applyMatchingRules(for: ctx, onto: &candidate)
        lastAppliedAutoProfiles = matched
        if !matched.isEmpty && candidate != tuning {
            _ = applyTuning(candidate, persist: false)
        }
    }
}
