import Foundation
import MediaPlayer
#if os(macOS)
import AppKit
#elseif os(iOS) || os(tvOS)
import AVFoundation
import UIKit
#endif

public typealias NowPlayingBridge = IOSNowPlayingBridge

/// 全平台（macOS / iOS / tvOS）NowPlaying 与远程媒体控制桥接：
/// - macOS：响应硬件媒体键（F8 / F7 / F9 / AirPods）与系统控制中心 NowPlaying。
/// - iOS / tvOS：后台音频保活（绝不断开活跃 PiP）、锁屏/控制中心远程控制、耳机拔出暂停与通话/打断处理。
/// - 退出播放时 `detach()` 彻底清理全部远程命令、音频中断监听与系统 NowPlaying 信息。
@MainActor
public final class IOSNowPlayingBridge {
    private static weak var activeBridge: IOSNowPlayingBridge?
    private weak var controller: PlayerSessionController?
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var onPreviousHandler: (() -> Void)?
    private var onNextHandler: (() -> Void)?
    private var wasPlayingBeforeInterruption = false
    private var cachedArtwork: MPMediaItemArtwork?
    private var cachedArtworkHash: Int?
    private var currentTitle: String = ""
    private var currentSubtitle: String?
    private var currentArtworkData: Data?
    private var currentHasPrevious: Bool = false
    private var currentHasNext: Bool = false
    private var isAttached = false
    private var hasInstalledCommands = false

    public init() {}

    deinit {
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let routeChangeObserver { NotificationCenter.default.removeObserver(routeChangeObserver) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    public func attach(
        controller: PlayerSessionController,
        onPrevious: (() -> Void)? = nil,
        onNext: (() -> Void)? = nil
    ) {
        if let previous = Self.activeBridge, previous !== self {
            previous.deactivate()
        }
        detach()
        self.controller = controller
        self.onPreviousHandler = onPrevious
        self.onNextHandler = onNext
        self.isAttached = true
        #if os(iOS) || os(tvOS)
        PlaybackAudioSession.activateForMoviePlayback()
        #endif
        #if os(iOS)
        if #available(iOS 15.0, *) {
            controller.avBackend.avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        #endif
        installRemoteCommandsAndActivate()
        installPlatformObservers()
    }

    /// 多窗口切换回本窗口或本窗口重新开始播放时，重新接管系统 NowPlaying 与媒体键控制权。
    public func activateIfAttached() {
        guard isAttached, controller != nil else { return }
        if Self.activeBridge === self, hasInstalledCommands {
            return
        }
        if let previous = Self.activeBridge, previous !== self {
            previous.deactivate()
        }
        installRemoteCommandsAndActivate()
        pushLiveNowPlaying()
    }

    /// 让出全局媒体键控制权给另一活跃播放窗口，但保留本窗口上下文以便切回时恢复。
    private func deactivate() {
        let wasActive = (Self.activeBridge === self)
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        commandTokens.removeAll()
        hasInstalledCommands = false
        if wasActive {
            Self.activeBridge = nil
        }
    }

    private func installRemoteCommandsAndActivate() {
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        commandTokens.removeAll()
        Self.activeBridge = self
        hasInstalledCommands = true

        let center = MPRemoteCommandCenter.shared()

        registerOnMain(center.playCommand) { [weak self] _ in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            controller.play()
            self.pushLiveNowPlaying(isPlayingOverride: true)
            return .success
        }
        registerOnMain(center.pauseCommand) { [weak self] _ in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            controller.pause()
            self.pushLiveNowPlaying(isPlayingOverride: false)
            return .success
        }
        registerOnMain(center.togglePlayPauseCommand) { [weak self] _ in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            controller.togglePlayPause()
            self.pushLiveNowPlaying()
            return .success
        }

        let skipInterval = NSNumber(value: Self.configuredSkipInterval)
        center.skipForwardCommand.preferredIntervals = [skipInterval]
        registerOnMain(center.skipForwardCommand) { [weak self] event in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            let delta = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.configuredSkipInterval
            controller.seekBy(delta: delta, exact: false)
            self.pushLiveNowPlaying(elapsedOverride: controller.currentTime)
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [skipInterval]
        registerOnMain(center.skipBackwardCommand) { [weak self] event in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            let delta = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.configuredSkipInterval
            controller.seekBy(delta: -delta, exact: false)
            self.pushLiveNowPlaying(elapsedOverride: controller.currentTime)
            return .success
        }

        registerOnMain(center.changePlaybackPositionCommand) { [weak self] event in
            guard let self, let controller = self.controller,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .noActionableNowPlayingItem
            }
            let target = max(0, posEvent.positionTime)
            controller.seek(to: target, exact: true)
            self.pushLiveNowPlaying(elapsedOverride: target)
            return .success
        }

        center.changePlaybackRateCommand.supportedPlaybackRates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        registerOnMain(center.changePlaybackRateCommand) { [weak self] event in
            guard let self, let controller = self.controller,
                  let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .noActionableNowPlayingItem
            }
            controller.setRate(rateEvent.playbackRate)
            self.pushLiveNowPlaying(rateOverride: rateEvent.playbackRate)
            return .success
        }

        registerOnMain(center.nextTrackCommand) { [weak self] _ in
            guard let self, self.currentHasNext, let handler = self.onNextHandler else {
                return .noActionableNowPlayingItem
            }
            handler()
            return .success
        }
        center.nextTrackCommand.isEnabled = currentHasNext && onNextHandler != nil

        registerOnMain(center.previousTrackCommand) { [weak self] _ in
            guard let self, self.currentHasPrevious, let handler = self.onPreviousHandler else {
                return .noActionableNowPlayingItem
            }
            handler()
            return .success
        }
        center.previousTrackCommand.isEnabled = currentHasPrevious && onPreviousHandler != nil
    }

    private func installPlatformObservers() {
        #if os(iOS) || os(tvOS)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleDidEnterBackground()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleDidEnterBackground()
                }
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleWillEnterForeground()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleWillEnterForeground()
                }
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleWillEnterForeground()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleWillEnterForeground()
                }
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let controller = self.controller,
                      let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                      reason == .oldDeviceUnavailable else { return }
                if controller.state.isPlaying || controller.state == .buffering {
                    controller.pause()
                    self.pushLiveNowPlaying(isPlayingOverride: false)
                }
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, let controller = self.controller,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    let active = controller.state.isPlaying || controller.state == .buffering
                    self.wasPlayingBeforeInterruption = active
                    if active {
                        controller.pause()
                        self.pushLiveNowPlaying(isPlayingOverride: false)
                    }
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    if self.wasPlayingBeforeInterruption && options.contains(.shouldResume) {
                        controller.play()
                        self.pushLiveNowPlaying(isPlayingOverride: true)
                    }
                    self.wasPlayingBeforeInterruption = false
                @unknown default:
                    break
                }
            }
        }
        #endif
    }

    public func updateNowPlaying(
        title: String,
        subtitle: String? = nil,
        duration: Double,
        elapsed: Double,
        rate: Float,
        isPlaying: Bool,
        artworkData: Data? = nil,
        hasPrevious: Bool = false,
        hasNext: Bool = false
    ) {
        guard isAttached else { return }
        currentTitle = title
        currentSubtitle = subtitle
        currentArtworkData = artworkData
        currentHasPrevious = hasPrevious
        currentHasNext = hasNext
        guard Self.activeBridge === self else { return }

        let center = MPRemoteCommandCenter.shared()
        center.previousTrackCommand.isEnabled = hasPrevious && onPreviousHandler != nil
        center.nextTrackCommand.isEnabled = hasNext && onNextHandler != nil

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed.isFinite ? elapsed : 0),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate)
        ]
        if let subtitle, !subtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = subtitle
        }
        if duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artworkData {
            let hash = artworkData.hashValue
            if cachedArtworkHash != hash {
                #if os(macOS)
                if let image = NSImage(data: artworkData) {
                    cachedArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                } else {
                    cachedArtwork = nil
                }
                #elseif os(iOS) || os(tvOS)
                if let image = UIImage(data: artworkData) {
                    cachedArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                } else {
                    cachedArtwork = nil
                }
                #endif
                cachedArtworkHash = hash
            }
            if let cachedArtwork {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
            }
        }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = info
        #if os(macOS)
        infoCenter.playbackState = isPlaying ? .playing : .paused
        #endif
    }

    public func detach() {
        let wasActive = (Self.activeBridge === self)
        isAttached = false
        hasInstalledCommands = false
        #if os(iOS) || os(tvOS)
        // 严禁在后台释放播放会话时解除视频挂起导致启动 MoltenVK Metal。
        if UIApplication.shared.applicationState != .background {
            controller?.mpvBackend.setBackgroundVideoSuspended(false)
        }
        #endif
        for (command, token) in commandTokens {
            command.removeTarget(token)
            if wasActive {
                command.isEnabled = false
            }
        }
        commandTokens.removeAll()
        onPreviousHandler = nil
        onNextHandler = nil
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        wasPlayingBeforeInterruption = false
        cachedArtwork = nil
        cachedArtworkHash = nil
        currentArtworkData = nil
        controller = nil
        if wasActive {
            Self.activeBridge = nil
            let infoCenter = MPNowPlayingInfoCenter.default()
            infoCenter.nowPlayingInfo = nil
            #if os(macOS)
            infoCenter.playbackState = .stopped
            #endif
        }
    }

    private static var configuredSkipInterval: Double {
        SeekStepPreferences.load().shortSeconds
    }

    private func pushLiveNowPlaying(
        elapsedOverride: Double? = nil,
        rateOverride: Float? = nil,
        isPlayingOverride: Bool? = nil
    ) {
        guard isAttached, let controller else { return }
        updateNowPlaying(
            title: currentTitle,
            subtitle: currentSubtitle,
            duration: controller.duration,
            elapsed: elapsedOverride ?? controller.currentTime,
            rate: rateOverride ?? controller.playbackRate,
            isPlaying: isPlayingOverride ?? controller.state.isPlaying,
            artworkData: currentArtworkData,
            hasPrevious: currentHasPrevious,
            hasNext: currentHasNext
        )
    }

    private func registerOnMain(
        _ command: MPRemoteCommand,
        handler: @escaping @MainActor (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        command.isEnabled = true
        let token = command.addTarget { event in
            if Thread.isMainThread {
                return MainActor.assumeIsolated { handler(event) }
            }
            // Avoid DispatchQueue.main.sync deadlock when MediaPlayer invokes targets on its internal queue.
            Task { @MainActor in
                _ = handler(event)
            }
            return .success
        }
        commandTokens.append((command, token))
    }

    #if os(iOS) || os(tvOS)
    private func handleDidEnterBackground() {
        guard isAttached, let controller else { return }
        // MPV 在非画中画普通切后台时必须关闭视频输出（vid=no）阻止 Metal GPU 提交；
        // 若已进入纯 CPU 画中画软渲染模式或系统画中画活跃，则保持帧流输出到 AVSampleBufferDisplayLayer（零 Metal 提交）。
        if MPVPiPBackgroundPolicy.shouldSuspendMPVVideoOnBackground(
            activeBackend: controller.activeBackendType,
            isPiPActive: controller.isPictureInPictureActive,
            isPiPRenderModeActive: controller.mpvBackend.isPiPRenderModeActive
        ) {
            controller.mpvBackend.setBackgroundVideoSuspended(true)
        } else if controller.activeBackendType == .mpv {
            // 若自动画中画正在异步卸载 gpu-next，返回系统前同步确保 Metal 已完全停止，避免后台 GPU 查杀。
            controller.mpvBackend.ensureMetalStoppedForBackgroundSync()
        }
        #if os(iOS)
        // 绝不断开正在运行的 PiP（保持 AVPlayerLayer 绑定），依靠 audiovisualBackgroundPlaybackPolicy = .continuesIfPossible 与后台音频会话续播。
        if #available(iOS 15.0, *) {
            controller.avBackend.avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        #endif
        if controller.state.isPlaying {
            PlaybackAudioSession.activateForMoviePlayback()
        }
        pushLiveNowPlaying()
    }

    private func handleWillEnterForeground() {
        guard isAttached, let controller else { return }
        if !controller.isPictureInPictureActive {
            controller.mpvBackend.setBackgroundVideoSuspended(false)
        }
        pushLiveNowPlaying()
    }
    #endif
}
