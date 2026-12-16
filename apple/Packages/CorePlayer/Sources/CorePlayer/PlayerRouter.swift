import Combine
import Foundation

/// 播放内核路由策略与会话控制器：
/// 1. 按容器/HDR/设备输出能力与可用性选择最优内核
/// 2. 主内核加载或播放失败时，保留当前进度自动回退至备选内核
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
        bindCallbacks(for: resolvedMPV)
        bindCallbacks(for: resolvedAV)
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

        // Apple 原生容器（MP4/MOV/M4V）默认优先使用 AVPlayer 保证原生音画与系统输出；
        // 非原生封装（如 MKV/WEBM/AVI）优先使用 LGPL 动态 MPV，失败时保进度回退 AVPlayer。
        if isNativeContainer {
            return .avPlayer
        }

        return .mpv
    }

    public func load(
        url: URL,
        startPosition: Double = 0,
        headers: [String: String]? = nil,
        hints: MediaRoutingHints? = nil,
        autoPlay: Bool = true
    ) async throws {
        lastFallbackNotice = nil
        currentMediaURL = url
        currentHeaders = headers
        let resolvedHints = hints ?? MediaRoutingHints.inferred(from: url)
        let primary = Self.recommendedBackend(for: resolvedHints, mpvAvailable: mpvBackend.isAvailable)
        let fallback: PlayerBackendType = (primary == .avPlayer) ? .mpv : .avPlayer

        // 停止另一个引擎避免双音频输出
        backend(for: fallback).stop()
        activeBackendType = primary

        do {
            try await backend(for: primary).load(url: url, startPosition: startPosition, headers: headers)
            syncStateFromActivePlayer()
            if autoPlay {
                play()
            }
        } catch let primaryError {
            if primaryError is CancellationError || Task.isCancelled { throw CancellationError() }
            let canFallback = (fallback == .avPlayer) || mpvBackend.isAvailable
            guard canFallback else {
                state = .failed(primaryError.localizedDescription)
                throw primaryError
            }

            let preservedPosition = max(startPosition, backend(for: primary).currentTime)
            backend(for: primary).stop()
            activeBackendType = fallback
            lastFallbackNotice = "Switched from \(primary.rawValue) to \(fallback.rawValue) at \(Int(preservedPosition))s: \(primaryError.localizedDescription)"

            try await backend(for: fallback).load(url: url, startPosition: preservedPosition, headers: headers)
            syncStateFromActivePlayer()
            if autoPlay {
                play()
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
        activePlayer.pause()
        syncStateFromActivePlayer()
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        activePlayer.seek(to: seconds, exact: exact)
        currentTime = activePlayer.currentTime
    }

    public func seekBy(delta seconds: Double, exact: Bool = false) {
        seek(to: currentTime + seconds, exact: exact)
    }

    public func setRate(_ rate: Float) {
        activePlayer.setRate(rate)
        playbackRate = activePlayer.playbackRate
    }

    public func setVolume(_ volume: Float) {
        activePlayer.setVolume(volume)
        self.volume = activePlayer.volume
        self.isMuted = activePlayer.isMuted
    }

    public func setMuted(_ muted: Bool) {
        activePlayer.setMuted(muted)
        self.isMuted = activePlayer.isMuted
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    public func selectAudioTrack(id: Int) {
        activePlayer.selectAudioTrack(id: id)
        audioTracks = activePlayer.audioTracks
    }

    public func selectSubtitleTrack(id: Int) {
        activePlayer.selectSubtitleTrack(id: id)
        subtitleTracks = activePlayer.subtitleTracks
    }

    public func setSubtitleDelay(_ seconds: Double) {
        activePlayer.setSubtitleDelay(seconds)
        subtitleDelay = activePlayer.subtitleDelay
    }

    public func setAudioDelay(_ seconds: Double) {
        activePlayer.setAudioDelay(seconds)
        audioDelay = activePlayer.audioDelay
    }

    public func loadExternalSubtitle(url: URL) {
        if activeBackendType == .avPlayer, mpvBackend.isAvailable, let mediaURL = currentMediaURL {
            // AVFoundation 无法直接渲染外挂 .srt/.ass，自动保留当前进度无缝切到 MPV 渲染中文字幕
            let resumePos = currentTime
            let wasPlaying = state.isPlaying
            let savedHeaders = currentHeaders
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.avBackend.stop()
                self.activeBackendType = .mpv
                do {
                    try await self.mpvBackend.load(url: mediaURL, startPosition: resumePos, headers: savedHeaders)
                    self.mpvBackend.loadExternalSubtitle(url: url)
                    self.syncStateFromActivePlayer()
                    if wasPlaying {
                        self.play()
                    }
                } catch {
                    self.lastFallbackNotice = "加载外挂字幕切换内核失败：\(error.localizedDescription)"
                }
            }
            return
        }
        activePlayer.loadExternalSubtitle(url: url)
        subtitleTracks = activePlayer.subtitleTracks
    }

    public func stop() {
        mpvBackend.stop()
        avBackend.stop()
        currentMediaURL = nil
        state = .idle
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
    }

    // MARK: - Private

    private func backend(for type: PlayerBackendType) -> PlayerProtocol {
        switch type {
        case .mpv: return mpvBackend
        case .avPlayer: return avBackend
        }
    }

    private func bindCallbacks(for player: PlayerProtocol) {
        let type = player.backendType
        player.onStateChange = { [weak self] newState in
            guard let self, self.activeBackendType == type else { return }
            self.state = newState
        }
        player.onTimeUpdate = { [weak self] current, total in
            guard let self, self.activeBackendType == type else { return }
            self.currentTime = current
            self.duration = total
        }
        player.onTracksChange = { [weak self] audio, subs in
            guard let self, self.activeBackendType == type else { return }
            self.audioTracks = audio
            self.subtitleTracks = subs
        }
    }

    private func syncStateFromActivePlayer() {
        state = activePlayer.state
        currentTime = activePlayer.currentTime
        duration = activePlayer.duration
        playbackRate = activePlayer.playbackRate
        volume = activePlayer.volume
        isMuted = activePlayer.isMuted
        audioTracks = activePlayer.audioTracks
        subtitleTracks = activePlayer.subtitleTracks
        subtitleDelay = activePlayer.subtitleDelay
        audioDelay = activePlayer.audioDelay
    }
}
