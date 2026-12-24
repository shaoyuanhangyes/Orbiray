import Foundation

#if os(iOS)
import AVFoundation
import MediaPlayer
import UIKit

/// iOS 后台音频保活与锁屏 / 控制中心 NowPlaying + 远程控制桥接。
/// - 尊重正在进行的 PiP（绝不在后台断开活跃 PiP 的 AVPlayerLayer）。
/// - 所有 `MPRemoteCommandCenter` 回调保证在主线程执行，并在变速、拖动进度、播控操作后立即刷新锁屏信息。
/// - 退出播放时 `detach()` 彻底清理全部远程命令与锁屏信息。
@MainActor
public final class IOSNowPlayingBridge {
    private weak var controller: PlayerSessionController?
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var cachedArtwork: MPMediaItemArtwork?
    private var cachedArtworkHash: Int?
    private var currentTitle: String = ""
    private var currentSubtitle: String?
    private var currentArtworkData: Data?
    private var currentHasPrevious: Bool = false
    private var currentHasNext: Bool = false
    private var isAttached = false

    public init() {}

    public func attach(
        controller: PlayerSessionController,
        onPrevious: (() -> Void)? = nil,
        onNext: (() -> Void)? = nil
    ) {
        detach()
        self.controller = controller
        self.isAttached = true
        PlaybackAudioSession.activateForMoviePlayback()
        if #available(iOS 15.0, *) {
            controller.avBackend.avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }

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

        center.skipForwardCommand.preferredIntervals = [15]
        registerOnMain(center.skipForwardCommand) { [weak self] event in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            let delta = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            let target = max(0, controller.duration > 0 ? min(controller.currentTime + delta, controller.duration) : controller.currentTime + delta)
            controller.seek(to: target, exact: false)
            self.pushLiveNowPlaying(elapsedOverride: target)
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [15]
        registerOnMain(center.skipBackwardCommand) { [weak self] event in
            guard let self, let controller = self.controller else { return .noActionableNowPlayingItem }
            let delta = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            let target = max(0, controller.currentTime - delta)
            controller.seek(to: target, exact: false)
            self.pushLiveNowPlaying(elapsedOverride: target)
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

        if let onNext {
            registerOnMain(center.nextTrackCommand) { _ in
                onNext()
                return .success
            }
        } else {
            center.nextTrackCommand.isEnabled = false
        }

        if let onPrevious {
            registerOnMain(center.previousTrackCommand) { _ in
                onPrevious()
                return .success
            }
        } else {
            center.previousTrackCommand.isEnabled = false
        }

        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidEnterBackground()
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillEnterForeground()
            }
        }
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

        let center = MPRemoteCommandCenter.shared()
        center.previousTrackCommand.isEnabled = hasPrevious
        center.nextTrackCommand.isEnabled = hasNext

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
                if let image = UIImage(data: artworkData) {
                    cachedArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                } else {
                    cachedArtwork = nil
                }
                cachedArtworkHash = hash
            }
            if let cachedArtwork {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    public func detach() {
        isAttached = false
        for (command, token) in commandTokens {
            command.removeTarget(token)
            command.isEnabled = false
        }
        commandTokens.removeAll()
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
        cachedArtwork = nil
        cachedArtworkHash = nil
        currentArtworkData = nil
        controller = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated { handler(event) }
            }
        }
        commandTokens.append((command, token))
    }

    private func handleDidEnterBackground() {
        guard isAttached, let controller else { return }
        // 绝不断开正在运行的 PiP（保持 AVPlayerLayer 绑定），依靠 audiovisualBackgroundPlaybackPolicy = .continuesIfPossible 与后台音频会话续播。
        if #available(iOS 15.0, *) {
            controller.avBackend.avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        if controller.state.isPlaying {
            PlaybackAudioSession.activateForMoviePlayback()
        }
        pushLiveNowPlaying()
    }

    private func handleWillEnterForeground() {
        guard isAttached else { return }
        pushLiveNowPlaying()
    }
}
#else
@MainActor
public final class IOSNowPlayingBridge {
    public init() {}
    public func attach(
        controller: PlayerSessionController,
        onPrevious: (() -> Void)? = nil,
        onNext: (() -> Void)? = nil
    ) {}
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
    ) {}
    public func detach() {}
}
#endif
