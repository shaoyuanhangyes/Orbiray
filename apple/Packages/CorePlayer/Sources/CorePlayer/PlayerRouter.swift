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

    public let thumbnailGenerator = VideoThumbnailGenerator()
    public let reconnectPolicy = StreamReconnectPolicy()
    @Published public var subtitleScalePercent: Int = 100
    @Published public var subtitleColorHex: String = "#FFFFFF"
    @Published public var subtitleBorderSize: Int = 3
    @Published public var subtitleOverrideASS: Bool = false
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
        activeBackendType == .mpv && (mpvBackend.driver as? DynamicLibMPVDriver) != nil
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
        pendingUserAudioSelection = nil
        pendingUserSubtitleSelection = nil
        pendingContinuity = nil
        didExplicitlyDisableSubtitle = false
        restoredSubtitleIntent = .none
        activeExternalSubtitleURLs = []
        manualChoice = false
        mpvBackend.setRate(1.0)
        avBackend.setRate(1.0)
        mpvBackend.setSubtitleDelay(0)
        avBackend.setSubtitleDelay(0)
        mpvBackend.setAudioDelay(0)
        avBackend.setAudioDelay(0)
        playbackRate = 1.0
        subtitleDelay = 0
        audioDelay = 0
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
        if let rate = pref.playbackRate, rate.isFinite, rate >= 0.25, rate <= 4.0,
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
                activePlayer.setAudioDelay(audDelay)
                audioDelay = activePlayer.audioDelay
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
    public func applySubtitleStyle(
        size: Int? = nil,
        color: String? = nil,
        border: Int? = nil,
        overrideASS: Bool? = nil
    ) -> Bool {
        let prevSize = subtitleScalePercent
        let prevColor = subtitleColorHex
        let prevBorder = subtitleBorderSize
        let prevOverride = subtitleOverrideASS

        let nextSize = size.map { min(max($0, 50), 200) } ?? prevSize
        let nextColor = color ?? prevColor
        let nextBorder = border.map { min(max($0, 0), 8) } ?? prevBorder
        let nextOverride = overrideASS ?? prevOverride

        guard let driver = mpvBackend.driver as? DynamicLibMPVDriver else { return false }
        var next = driver.tuning
        next.subtitleSize = nextSize
        next.subtitleColor = nextColor
        next.border = nextBorder
        next.overrideASS = nextOverride
        let applied = driver.apply(next)
        if applied {
            subtitleScalePercent = nextSize
            subtitleColorHex = nextColor
            subtitleBorderSize = nextBorder
            subtitleOverrideASS = nextOverride
        }
        return applied
    }

    public func resetSubtitleStyle() {
        applySubtitleStyle(size: 100, color: "#FFFFFF", border: 3, overrideASS: false)
    }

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
        // 未知网络容器交给 MPV 在同一条流中探测文件头，避免额外请求。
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
        let isNewMedia = (currentMediaURL != url)
        let continuityPref: PlaybackTrackPreference?
        let continuityExternalSubtitles: [URL]
        let continuityVolume: Float
        let continuityMuted: Bool
        if isNewMedia {
            clearSubtitleJob()
            continuityPref = nil
            continuityExternalSubtitles = []
            continuityVolume = volume
            continuityMuted = isMuted
        } else {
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
        let keepMPVForExternalSubtitles = !isNewMedia && !continuityExternalSubtitles.isEmpty && mpvBackend.isAvailable
        let primary: PlayerBackendType = (matroska || keepMPVForExternalSubtitles)
            ? .mpv
            : Self.recommendedBackend(for: resolvedHints, mpvAvailable: mpvBackend.isAvailable)
        let fallback: PlayerBackendType = (primary == .avPlayer) ? .mpv : .avPlayer

        // 停止另一个引擎避免双音频输出
        reconnectTask?.cancel()
        reconnectTask = nil
        stablePlaybackTracker.reset()
        playbackGeneration &+= 1
        let loadGen = playbackGeneration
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
                try await avBackend.load(url: url, startPosition: startPosition, headers: headers)
            }
            if isNewMedia {
                activePlayer.setRate(1.0)
                activePlayer.setSubtitleDelay(0)
                activePlayer.setAudioDelay(0)
            } else {
                activePlayer.setVolume(continuityVolume)
                activePlayer.setMuted(continuityMuted)
            }
            syncStateFromActivePlayer()
            if !isNewMedia {
                applyContinuityIfNeeded()
            }
            if autoPlay {
                play()
            }
        } catch let primaryError {
            if primaryError is CancellationError || Task.isCancelled { throw CancellationError() }
            guard playbackGeneration == loadGen else { throw CancellationError() }
            if !url.isFileURL {
                // Only an explicit native codec incompatibility warrants opening a second stream.
                guard primary == .avPlayer, case PlayerError.unsupportedFeature = primaryError else {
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
            activeBackendType = fallback
            lastFallbackNotice = "Switched from \(primary.rawValue) to \(fallback.rawValue) at \(Int(preservedPosition))s: \(primaryError.localizedDescription)"

            do {
                try await backend(for: fallback).load(url: url, startPosition: preservedPosition, headers: headers)
                if isNewMedia {
                    activePlayer.setRate(1.0)
                    activePlayer.setSubtitleDelay(0)
                    activePlayer.setAudioDelay(0)
                } else {
                    activePlayer.setVolume(continuityVolume)
                    activePlayer.setMuted(continuityMuted)
                }
                syncStateFromActivePlayer()
                if !isNewMedia {
                    applyContinuityIfNeeded()
                }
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
    }

    public func setMuted(_ muted: Bool) {
        activePlayer.setMuted(muted)
        self.isMuted = activePlayer.isMuted
    }

    public func toggleMute() {
        setMuted(!isMuted)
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
        activePlayer.setAudioDelay(seconds)
        audioDelay = activePlayer.audioDelay
        onPreferenceChanged?(currentTrackPreference())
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
            // AVFoundation 无法直接渲染外挂 .srt/.ass，自动保留当前进度、倍速、音轨与字幕偏好无缝切到 MPV。
            let resumePos = currentTime
            let wasPlaying = state.isPlaying
            let savedHeaders = currentHeaders
            let preservedPref = currentTrackPreference()
            let preservedVolume = volume
            let preservedMuted = isMuted
            let switchGen = playbackGeneration
            queuedSubtitle = url
            switchingToMPV = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self,
                      self.currentMediaURL == mediaURL,
                      self.playbackGeneration == switchGen else { return }
                defer {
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
                    try await self.mpvBackend.load(url: mediaURL, startPosition: resumePos, headers: savedHeaders)
                    guard !Task.isCancelled,
                          self.currentMediaURL == mediaURL,
                          self.playbackGeneration == switchGen else { return }
                    self.avBackend.stop()
                    self.mpvBackend.setVolume(preservedVolume)
                    self.mpvBackend.setMuted(preservedMuted)
                    if let latest = self.queuedSubtitle {
                        self.mpvBackend.loadExternalSubtitle(url: latest)
                        self.checkSubtitle(latest)
                        if self.mpvBackend.externalSubtitleURLs.contains(latest) {
                            self.activeExternalSubtitleURLs = self.mpvBackend.externalSubtitleURLs
                            self.didExplicitlyDisableSubtitle = false
                            self.restoredSubtitleIntent = .embeddedMatched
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
        activePlayer.loadExternalSubtitle(url: url)
        checkSubtitle(url)
        subtitleTracks = activePlayer.subtitleTracks
        if activeBackendType == .mpv, mpvBackend.externalSubtitleURLs.contains(url) {
            activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
            didExplicitlyDisableSubtitle = false
            restoredSubtitleIntent = .embeddedMatched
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
        if let rate = cont.preference.playbackRate, rate.isFinite, rate >= 0.25, rate <= 4.0 {
            activePlayer.setRate(Float(rate))
            playbackRate = activePlayer.playbackRate
        }
        if supportsDelayAdjustment {
            if let subDelay = cont.preference.subtitleDelay, subDelay.isFinite {
                activePlayer.setSubtitleDelay(subDelay)
                subtitleDelay = activePlayer.subtitleDelay
            }
            if let audDelay = cont.preference.audioDelay, audDelay.isFinite {
                activePlayer.setAudioDelay(audDelay)
                audioDelay = activePlayer.audioDelay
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
            for subURL in externalsToAttach {
                mpvBackend.loadExternalSubtitle(url: subURL)
            }
            activeExternalSubtitleURLs = mpvBackend.externalSubtitleURLs
            if !activeExternalSubtitleURLs.isEmpty {
                didExplicitlyDisableSubtitle = false
                restoredSubtitleIntent = .embeddedMatched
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
        clearSubtitleJob()
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        stablePlaybackTracker.reset()
        isRoutingInProgress = false
        playbackGeneration &+= 1
        lastRoutingHints = nil
        mpvBackend.stop()
        avBackend.stop()
        resetPerMediaDefaults()
        currentMediaURL = nil
        currentHeaders = nil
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
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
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
        player.onStateChange = { [weak self] newState in
            guard let self, self.activeBackendType == type else { return }
            self.state = newState
            if case .playing = newState {
                self.stablePlaybackTracker.beginPlaying(uptime: ProcessInfo.processInfo.systemUptime)
                return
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
            self.currentTime = current
            self.duration = total
            if case .playing = self.state {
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
