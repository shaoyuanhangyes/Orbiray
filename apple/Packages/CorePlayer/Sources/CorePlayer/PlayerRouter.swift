import Combine
import Foundation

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

    @Published public private(set) var subtitleChoices: [SubtitleChoice] = []
    @Published public private(set) var fetchingChoice: UUID?
    private var importedDirectory: URL?

    public func importSubtitle(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let limit = ["sub", "sup"].contains(url.pathExtension.lowercased()) ? 128 : 10
        guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= limit * 1024 * 1024
        else { throw CocoaError(.fileReadCorruptFile) }
        let root = importedDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        importedDirectory = root
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: file)
        subtitleChoices.removeAll { $0.name == file.lastPathComponent }
        subtitleChoices.append(SubtitleChoice(url: file))
        loadExternalSubtitle(url: file)
    }

    private var choiceJob: Task<Void, Never>?
    private var manualChoice = false

    public func offerSubtitles(_ choices: [SubtitleChoice]) {
        subtitleChoices = choices
        guard !manualChoice else { return }
        let preference = MediaLanguage.subtitles.selection
        guard preference != "off" else { return }
        if preference == "auto" {
            if let first = choices.first { choose(first) }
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
    private var wrappedSubtitle: URL?
    @Published public private(set) var subtitleError: String?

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
        if let wrappedSubtitle { try? FileManager.default.removeItem(at: wrappedSubtitle) }
        wrappedSubtitle = nil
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
        clearSubtitleJob()
        lastFallbackNotice = nil
        currentMediaURL = url
        currentHeaders = headers
        let resolvedHints = hints ?? MediaRoutingHints.inferred(from: url)
        if resolvedHints.containerExtension?.lowercased() == "avs2",
           !((mpvBackend.driver as? DynamicLibMPVDriver)?.supportsAVS2 ?? false) {
            activePlayer.stop()
            let error = PlayerError.unsupportedFeature("当前内核没有 AVS2 解码器，请使用兼容版本或由媒体服务器转码")
            state = .failed(error.localizedDescription)
            throw error
        }
        let matroska = url.pathExtension.lowercased() == "mkv"
        let primary: PlayerBackendType = matroska ? .mpv : Self.recommendedBackend(for: resolvedHints, mpvAvailable: mpvBackend.isAvailable)
        let fallback: PlayerBackendType = (primary == .avPlayer) ? .mpv : .avPlayer

        // 停止另一个引擎避免双音频输出
        avBackend.honorDecoderPreferences = primary == .avPlayer && mpvBackend.isAvailable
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
            if matroska || (primary == .mpv && url.isFileURL &&
               (url.hasDirectoryPath || ["iso","bdmv","mpls","vvc","266","h266"].contains(url.pathExtension.lowercased()))) {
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
        cancelChoice()
        subtitleJob?.cancel()
        queuedSubtitle = nil
        subtitleError = nil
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
        cancelChoice()
        subtitleJob?.cancel()
        subtitleError = nil
        guard mpvBackend.isAvailable else {
            subtitleError = "当前没有可用的 MPV 引擎，无法加载外挂字幕。"
            return
        }
        guard url.isFileURL, url.pathExtension.lowercased() == "sup" else {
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
                if let old = self.wrappedSubtitle { try? FileManager.default.removeItem(at: old) }
                self.wrappedSubtitle = output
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
            // AVFoundation 无法直接渲染外挂 .srt/.ass，自动保留当前进度无缝切到 MPV 渲染中文字幕
            let resumePos = currentTime
            let wasPlaying = state.isPlaying
            let savedHeaders = currentHeaders
            queuedSubtitle = url
            switchingToMPV = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.currentMediaURL == mediaURL else { return }
                defer {
                    if !Task.isCancelled {
                        self.switchingToMPV = nil
                        self.queuedSubtitle = nil
                    }
                }
                self.avBackend.pause()
                self.activeBackendType = .mpv
                do {
                    try await self.mpvBackend.load(url: mediaURL, startPosition: resumePos, headers: savedHeaders)
                    guard !Task.isCancelled else { return }
                    self.avBackend.stop()
                    if let latest = self.queuedSubtitle {
                        self.mpvBackend.loadExternalSubtitle(url: latest)
                        self.checkSubtitle(latest)
                    }
                    self.syncStateFromActivePlayer()
                    if wasPlaying {
                        self.play()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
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
        activePlayer.loadExternalSubtitle(url: url)
        checkSubtitle(url)
        subtitleTracks = activePlayer.subtitleTracks
    }

    private func checkSubtitle(_ url: URL) {
        if !mpvBackend.externalSubtitleURLs.contains(url) {
            subtitleError = "无法加载所选字幕，请检查格式或文件是否完整。"
        }
    }

    public func stop() {
        clearSubtitleJob()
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
