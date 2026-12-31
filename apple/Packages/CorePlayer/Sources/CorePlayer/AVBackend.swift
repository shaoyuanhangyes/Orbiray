import AVFoundation
import CoreImage
import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

enum PlaybackAudioSession {
    private static let queue = DispatchQueue(label: "com.orbiray.audio-session", qos: .userInitiated)

    static func activateForMoviePlayback() {
        #if os(iOS) || os(tvOS)
        let layout = AudioOutputChannelLayout.saved
        queue.async {
            let session = AVAudioSession.sharedInstance()
            // iOS 使用 longFormVideo 路由策略解锁 AirPlay 2 长视频路由与 AirPods 空间音频/头部追踪；tvOS 使用 .default
            #if os(iOS)
            try? session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo, options: [])
            #else
            try? session.setCategory(.playback, mode: .moviePlayback, policy: .default, options: [])
            #endif
            if #available(iOS 15.0, tvOS 15.0, *) {
                try? session.setSupportsMultichannelContent(true)
            }
            try? session.setActive(true)
            applyPreferredChannelsLocked(layout, on: session)
            Task { @MainActor in
                AudioRouteLatencyManager.shared.refreshCurrentRoute()
            }
        }
        #endif
    }

    static func applyChannelLayout(_ layout: AudioOutputChannelLayout) {
        #if os(iOS) || os(tvOS)
        queue.async {
            let session = AVAudioSession.sharedInstance()
            applyPreferredChannelsLocked(layout, on: session)
            Task { @MainActor in
                AudioRouteLatencyManager.shared.refreshCurrentRoute()
            }
        }
        #else
        _ = layout
        #endif
    }

    #if os(iOS) || os(tvOS)
    private static func applyPreferredChannelsLocked(_ layout: AudioOutputChannelLayout, on session: AVAudioSession) {
        let maxCh = max(2, session.maximumOutputNumberOfChannels)
        let desired = layout.preferredChannelCount.map { min($0, maxCh) } ?? maxCh
        try? session.setPreferredOutputNumberOfChannels(desired)
    }
    #endif
}

@MainActor
public final class AVBackend: PlayerProtocol {
    public let backendType: PlayerBackendType = .avPlayer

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
    public private(set) var chapters: [MediaChapter] = []
    public var desiredSubtitleTuning: PlaybackTuning = .loadPersisted()

    public var onStateChange: ((PlayerState) -> Void)?
    public var onTimeUpdate: ((Double, Double) -> Void)?
    public var onTracksChange: (([MediaTrack], [MediaTrack]) -> Void)?
    public var onChaptersChange: (([MediaChapter]) -> Void)?
    public var onDisplayLayerChange: (() -> Void)?

    public weak var displayLayer: AVPlayerLayer? {
        didSet {
            if oldValue !== displayLayer {
                onDisplayLayerChange?()
            }
        }
    }
    public let avPlayer: AVPlayer
    private var loadRevision: UInt64 = 0
    private var pendingSeekRevision: UInt64 = 0
    private var pendingSeekTarget: Double?
    private var pendingSeekUptime: TimeInterval = 0
    private var audioSelectionRevision: UInt64 = 0
    private var subtitleSelectionRevision: UInt64 = 0
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var audioOptions: [AVMediaSelectionOption] = []
    private var subtitleOptions: [AVMediaSelectionOption] = []

    public init(player: AVPlayer = AVPlayer()) {
        self.avPlayer = player
        self.avPlayer.actionAtItemEnd = .pause
        self.avPlayer.allowsExternalPlayback = true
        #if os(iOS) || os(tvOS)
        self.avPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        #if os(iOS)
        if #available(iOS 15.0, *) {
            self.avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        #endif
    }

    deinit {
        if let token = timeObserverToken {
            avPlayer.removeTimeObserver(token)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    var honorDecoderPreferences = false

    public func load(url: URL, startPosition: Double = 0, headers: [String: String]? = nil) async throws {
        try Task.checkCancellation()
        loadRevision &+= 1
        let revision = loadRevision
        func checkLoad() throws {
            guard revision == loadRevision else { throw CancellationError() }
            try Task.checkCancellation()
        }
        cleanupObservers()
        if let output = videoOutput, let prevItem = avPlayer.currentItem {
            prevItem.remove(output)
        }
        videoOutput = nil
        avPlayer.pause()
        pendingSeekRevision &+= 1
        pendingSeekTarget = nil
        pendingSeekUptime = 0
        audioSelectionRevision &+= 1
        subtitleSelectionRevision &+= 1
        state = .loading
        currentTime = max(0, startPosition)
        duration = 0
        audioTracks = []
        subtitleTracks = []
        externalSubtitleURLs = []

        if url.isFileURL && !FileManager.default.fileExists(atPath: url.path) {
            let err = PlayerError.invalidMediaURL("File does not exist at \(url.path)")
            state = .failed(err.localizedDescription)
            throw err
        }

        var options: [String: Any] = [:]
        if let headers, !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }

        let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)

        do {
            let isPlayable = try await asset.load(.isPlayable)
            try checkLoad()
            guard isPlayable else {
                let err = PlayerError.unsupportedFeature("Asset is not playable by AVFoundation: \(url.lastPathComponent)")
                state = .failed(err.localizedDescription)
                throw err
            }
            // A playable audio track can mask an unsupported video stream in MOV/MP4.
            if ["mov","mp4","m4v"].contains(url.pathExtension.lowercased()),
               let track = try await asset.loadTracks(withMediaType: .video).first {
                let formats = try await track.load(.formatDescriptions)
                try checkLoad()
                if honorDecoderPreferences {
                    let codecs: [UInt32:String] = [0x61766331:"h264",0x61766333:"h264",0x68766331:"hevc",0x68657631:"hevc",0x61763031:"av1",0x76703039:"vp9"]
                    for format in formats {
                        if let codec = codecs[CMFormatDescriptionGetMediaSubType(format)],
                           let preference = UserDefaults.standard.string(forKey: "Orbiray.decoder." + codec), preference != "auto" {
                            throw PlayerError.unsupportedFeature("使用保存的解码偏好")
                        }
                    }
                }
                if formats.contains(where: {
                    [0x76766331, 0x76766931, 0x4156646e, 0x41566468].contains(CMFormatDescriptionGetMediaSubType($0))
                }) { throw PlayerError.unsupportedFeature("使用 MPV 解码 VVC / DNxHD") }
            }
            let cmDuration = try await asset.load(.duration)
            try checkLoad()
            let secs = cmDuration.seconds
            duration = secs.isFinite && secs > 0 ? secs : 0
        } catch let playerError as PlayerError {
            try checkLoad()
            state = .failed(playerError.localizedDescription)
            throw playerError
        } catch {
            try checkLoad()
            let err = PlayerError.loadFailed(error.localizedDescription)
            state = .failed(err.localizedDescription)
            throw err
        }

        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = desiredSubtitleTuning.audioPitchCorrection ? .timeDomain : .varispeed
        item.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        applyTextStyleRules(desiredSubtitleTuning, to: item)
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.volume = volume
        avPlayer.isMuted = isMuted

        try await loadMediaSelectionTracks(from: asset, item: item, checkLoad: checkLoad)
        try checkLoad()
        chapters = await loadChapters(from: asset, totalDuration: duration)
        try checkLoad()

        if startPosition > 0 {
            let target = CMTime(seconds: startPosition, preferredTimescale: 600)
            await avPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            try checkLoad()
            currentTime = startPosition
        }

        installObservers(for: item)
        state = .ready
        onChaptersChange?(chapters)
        onTimeUpdate?(currentTime, duration)
    }

    public func play() {
        guard avPlayer.currentItem != nil else { return }
        PlaybackAudioSession.activateForMoviePlayback()
        avPlayer.defaultRate = playbackRate
        if state == .ended {
            seekAndPlay(to: 0, exact: true)
            return
        }
        avPlayer.play()
        state = .playing
    }

    /// 先精确寻址再起播（用于片尾重播、AVPlayer A-B 循环与单句复读），避免在 EOF 上直接 `play()` 引发竞态或卡死在 `.buffering`。
    public func seekAndPlay(to seconds: Double, exact: Bool = true) {
        guard seconds.isFinite, avPlayer.currentItem != nil else { return }
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance: CMTime = exact ? .zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        let capturedRev = loadRevision
        pendingSeekRevision &+= 1
        let capturedSeekRev = pendingSeekRevision
        pendingSeekTarget = clamped
        pendingSeekUptime = ProcessInfo.processInfo.systemUptime
        PlaybackAudioSession.activateForMoviePlayback()
        avPlayer.defaultRate = playbackRate
        state = .buffering
        currentTime = clamped
        onTimeUpdate?(currentTime, duration)
        avPlayer.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self,
                      self.loadRevision == capturedRev,
                      self.pendingSeekRevision == capturedSeekRev else { return }
                self.pendingSeekTarget = nil
                guard self.state != .paused, self.state != .idle else { return }
                let actual = self.avPlayer.currentTime().seconds
                guard finished || (actual.isFinite && abs(actual - clamped) < 1.0) else {
                    if self.state == .buffering {
                        self.state = .paused
                    }
                    return
                }
                if actual.isFinite && actual >= 0 {
                    self.currentTime = self.duration > 0 ? min(actual, self.duration) : actual
                    self.onTimeUpdate?(self.currentTime, self.duration)
                }
                self.avPlayer.defaultRate = self.playbackRate
                self.avPlayer.play()
                self.state = .playing
            }
        }
    }

    public func pause() {
        avPlayer.pause()
        if pendingSeekTarget == nil {
            let liveSecs = avPlayer.currentTime().seconds
            if liveSecs.isFinite && liveSecs >= 0 {
                currentTime = duration > 0 ? min(liveSecs, duration) : liveSecs
                onTimeUpdate?(currentTime, duration)
            }
        }
        switch state {
        case .playing, .buffering, .ready:
            state = .paused
        default:
            break
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        guard seconds.isFinite, avPlayer.currentItem != nil else { return }
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance: CMTime = exact ? .zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        let capturedRev = loadRevision
        pendingSeekRevision &+= 1
        let capturedSeekRev = pendingSeekRevision
        pendingSeekTarget = clamped
        pendingSeekUptime = ProcessInfo.processInfo.systemUptime
        avPlayer.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self,
                      self.loadRevision == capturedRev,
                      self.pendingSeekRevision == capturedSeekRev else { return }
                self.pendingSeekTarget = nil
                guard finished else { return }
                let actual = self.avPlayer.currentTime().seconds
                if actual.isFinite && actual >= 0 {
                    self.currentTime = self.duration > 0 ? min(actual, self.duration) : actual
                } else {
                    self.currentTime = clamped
                }
                self.onTimeUpdate?(self.currentTime, self.duration)
            }
        }
        currentTime = clamped
        if state == .ended {
            state = .paused
        }
        onTimeUpdate?(currentTime, duration)
    }

    public func setRate(_ rate: Float) {
        let clamped = max(0.25, min(rate, 8.0))
        playbackRate = clamped
        avPlayer.defaultRate = clamped
        if state == .playing || state == .buffering {
            avPlayer.rate = clamped
        }
    }

    public func setVolume(_ volume: Float) {
        let clamped = max(0.0, min(volume, 1.0))
        self.volume = clamped
        avPlayer.volume = clamped
        if clamped > 0 && isMuted {
            isMuted = false
            avPlayer.isMuted = false
        }
    }

    public func setMuted(_ muted: Bool) {
        self.isMuted = muted
        avPlayer.isMuted = muted
    }

    public func selectAudioTrack(id: Int) {
        guard let item = avPlayer.currentItem else { return }
        let capturedRev = loadRevision
        audioSelectionRevision &+= 1
        let capturedSelectionRev = audioSelectionRevision
        Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            guard let self,
                  self.loadRevision == capturedRev,
                  self.audioSelectionRevision == capturedSelectionRev,
                  self.avPlayer.currentItem === item else { return }
            if id >= 0 && id < self.audioOptions.count {
                item.select(self.audioOptions[id], in: group)
                for idx in self.audioTracks.indices {
                    self.audioTracks[idx].isSelected = (self.audioTracks[idx].id == id)
                }
                self.onTracksChange?(self.audioTracks, self.subtitleTracks)
            }
        }
    }

    public func selectSubtitleTrack(id: Int) {
        guard let item = avPlayer.currentItem else { return }
        let capturedRev = loadRevision
        subtitleSelectionRevision &+= 1
        let capturedSelectionRev = subtitleSelectionRevision
        Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            guard let self,
                  self.loadRevision == capturedRev,
                  self.subtitleSelectionRevision == capturedSelectionRev,
                  self.avPlayer.currentItem === item else { return }
            if id < 0 {
                item.select(nil, in: group)
            } else if id < self.subtitleOptions.count {
                item.select(self.subtitleOptions[id], in: group)
            } else {
                return
            }
            for idx in self.subtitleTracks.indices {
                self.subtitleTracks[idx].isSelected = (self.subtitleTracks[idx].id == id)
            }
            self.onTracksChange?(self.audioTracks, self.subtitleTracks)
        }
    }

    public func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
    }

    public func setAudioDelay(_ seconds: Double) {
        audioDelay = seconds
    }

    public func loadExternalSubtitle(url: URL) {
        // AVPlayer cannot render a loose ASS/SRT file. PlayerRouter handles the
        // switch to MPV. Do not advertise an unplayable track in the native menu.
    }

    public func applySubtitleTuning(_ tuning: PlaybackTuning) {
        desiredSubtitleTuning = tuning
        if let item = avPlayer.currentItem {
            item.audioTimePitchAlgorithm = tuning.audioPitchCorrection ? .timeDomain : .varispeed
            applyTextStyleRules(tuning, to: item)
        }
    }

    private var videoOutput: AVPlayerItemVideoOutput?
    private nonisolated static let losslessCIContext = CIContext(options: [
        .workingFormat: CIFormat.RGBAh,
        .workingColorSpace: NSNull(),
        .useSoftwareRenderer: false
    ])

    private nonisolated static func makeLosslessCGImage(
        from pixelBuffer: CVPixelBuffer,
        preferredTransform: CGAffineTransform
    ) -> CGImage? {
        let targetColorSpace = ScreenshotImageHelper.resolveCVPixelBufferColorSpace(pixelBuffer)
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if !preferredTransform.isIdentity {
            // AVFoundation preferredTransform 使用左上原点坐标系，转为 CoreImage 左下原点坐标系
            let size = ciImage.extent.size
            let flipped = CGAffineTransform(translationX: 0, y: size.height).scaledBy(x: 1, y: -1)
            let combined = flipped.concatenating(preferredTransform).concatenating(CGAffineTransform(scaleX: 1, y: -1))
            ciImage = ciImage.transformed(by: combined)
            ciImage = ciImage.transformed(by: CGAffineTransform(translationX: -ciImage.extent.origin.x, y: -ciImage.extent.origin.y))
        }
        return losslessCIContext.createCGImage(
            ciImage,
            from: ciImage.extent,
            format: .RGBA16,
            colorSpace: targetColorSpace
        )
    }

    private nonisolated static func extractLosslessFrameViaAssetReader(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        targetTime: CMTime,
        preferredTransform: CGAffineTransform
    ) -> CGImage? {
        let clampedStart = targetTime.isValid && targetTime.seconds.isFinite && targetTime.seconds >= 0 ? targetTime : .zero

        func readFirstFrame(startingAt start: CMTime, takeLastUpTo limit: CMTime?) -> CGImage? {
            guard let reader = try? AVAssetReader(asset: asset) else { return nil }
            let windowDuration = CMTime(seconds: limit == nil ? 2.0 : 2.5, preferredTimescale: 600)
            reader.timeRange = CMTimeRange(start: start, duration: windowDuration)
            let output = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf]
            )
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }

            if let limit {
                var bestBuffer: CVPixelBuffer?
                while let sample = output.copyNextSampleBuffer() {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    if let pb = CMSampleBufferGetImageBuffer(sample) {
                        bestBuffer = pb
                    }
                    if pts.isValid && limit.isValid && CMTimeCompare(pts, limit) >= 0 {
                        break
                    }
                }
                return bestBuffer.flatMap { makeLosslessCGImage(from: $0, preferredTransform: preferredTransform) }
            }

            guard let sample = output.copyNextSampleBuffer(),
                  let pb = CMSampleBufferGetImageBuffer(sample) else {
                return nil
            }
            return makeLosslessCGImage(from: pb, preferredTransform: preferredTransform)
        }

        if let direct = readFirstFrame(startingAt: clampedStart, takeLastUpTo: nil) {
            return direct
        }
        if clampedStart.seconds > 0.05 {
            let backStart = CMTime(seconds: max(0, clampedStart.seconds - 1.5), preferredTimescale: 600)
            return readFirstFrame(startingAt: backStart, takeLastUpTo: clampedStart)
        }
        return nil
    }

    public func captureCurrentFrame() async throws -> CGImage {
        guard let item = avPlayer.currentItem else {
            throw PlayerError.unsupportedFeature("No active AVPlayer item to capture")
        }
        let capturedRev = loadRevision
        let targetTime = avPlayer.currentTime()
        let videoTrack = try? await item.asset.loadTracks(withMediaType: .video).first
        let preferredTransform = (try? await videoTrack?.load(.preferredTransform)) ?? .identity
        let formatDescs = (try? await videoTrack?.load(.formatDescriptions)) ?? []
        let trackColorSpace = formatDescs.lazy.compactMap {
            ScreenshotImageHelper.resolveFormatDescriptionColorSpace($0)
        }.first

        guard loadRevision == capturedRev, avPlayer.currentItem === item else {
            throw CancellationError()
        }

        // 1. 优先通过临时 AVPlayerItemVideoOutput 读取原生未降采样的解码 CVPixelBuffer（保留 10-bit PQ/HLG/P3）
        let tempOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(tempOutput)
        defer {
            item.remove(tempOutput)
        }
        let maxAttempts = avPlayer.timeControlStatus == .playing ? 4 : 1
        for attempt in 0..<maxAttempts {
            if attempt > 0 || avPlayer.timeControlStatus == .playing {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard loadRevision == capturedRev, avPlayer.currentItem === item else {
                throw CancellationError()
            }
            let sampleTime = item.currentTime()
            if let pixelBuffer = tempOutput.copyPixelBuffer(forItemTime: sampleTime, itemTimeForDisplay: nil)
                ?? tempOutput.copyPixelBuffer(forItemTime: targetTime, itemTimeForDisplay: nil),
               let cgImage = Self.makeLosslessCGImage(from: pixelBuffer, preferredTransform: preferredTransform) {
                return cgImage
            }
        }

        guard loadRevision == capturedRev, avPlayer.currentItem === item else {
            throw CancellationError()
        }

        // 2. 本地文件在暂停态/无实时输出时，优先用 AVAssetReader 读取 16-bit 浮点原色域解码帧（零色调映射、完整 10-bit 精度）
        if let urlAsset = item.asset as? AVURLAsset,
           urlAsset.url.isFileURL,
           let videoTrack {
            let readerImage = await Task.detached(priority: .userInitiated) {
                Self.extractLosslessFrameViaAssetReader(
                    asset: urlAsset,
                    videoTrack: videoTrack,
                    targetTime: targetTime,
                    preferredTransform: preferredTransform
                )
            }.value
            guard loadRevision == capturedRev, avPlayer.currentItem === item else {
                throw CancellationError()
            }
            if let readerImage {
                return readerImage
            }
        }

        // 3. 远程流暂停态兜底：通过 AVAssetImageGenerator 精确抽帧，并规整浮点与色彩空间避免 PNG 丢失 ICC/cICP
        let extract: (CMTime) async throws -> CGImage = { tolerance in
            let generator = AVAssetImageGenerator(asset: item.asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            return try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImageAsynchronously(for: targetTime) { cgImage, _, error in
                    if let cgImage {
                        continuation.resume(returning: cgImage)
                    } else {
                        continuation.resume(throwing: error ?? PlayerError.loadFailed("Failed to extract AVPlayer frame"))
                    }
                }
            }
        }
        let generated: CGImage
        do {
            generated = try await extract(.zero)
        } catch {
            generated = try await extract(.positiveInfinity)
        }
        // 注意：AVAssetImageGenerator 对 HDR 视频会自动输出 SDR 色调映射后的 BT.2020/sRGB 帧，不可将其误标为 PQ/HLG。
        let fallbackSpace: CGColorSpace?
        if let name = trackColorSpace?.name,
           name == CGColorSpace.itur_2100_PQ || name == CGColorSpace.itur_2100_HLG {
            fallbackSpace = CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpace(name: CGColorSpace.sRGB)
        } else {
            fallbackSpace = trackColorSpace
        }
        return ScreenshotImageHelper.normalizeImageForLosslessOutput(generated, fallbackColorSpace: fallbackSpace)
    }

    private func applyTextStyleRules(_ tuning: PlaybackTuning, to item: AVPlayerItem) {
        let isDefaultSubtitleStyle = tuning.subtitleSize == 100
            && tuning.subtitleColor.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "#FFFFFF"
            && tuning.border == 3
            && tuning.subtitleBackOpacity == 0
            && tuning.subtitleShadow == 0
            && !tuning.subtitleBold
        if isDefaultSubtitleStyle {
            // 保留媒体内嵌字幕样式与系统辅助功能样式，还原样式时真正解除覆写。
            item.textStyleRules = nil
            return
        }
        var markup: [String: Any] = [
            kCMTextMarkupAttribute_RelativeFontSize as String: Double(min(max(tuning.subtitleSize, 50), 200))
        ]
        if let rgba = Self.parseHexRGBA(tuning.subtitleColor) {
            markup[kCMTextMarkupAttribute_ForegroundColorARGB as String] = [rgba.a, rgba.r, rgba.g, rgba.b]
        }
        if tuning.subtitleBackOpacity > 0 {
            let alpha = Double(min(max(tuning.subtitleBackOpacity, 0), 100)) / 100.0
            markup[kCMTextMarkupAttribute_BackgroundColorARGB as String] = [alpha, 0.0, 0.0, 0.0]
        } else {
            markup[kCMTextMarkupAttribute_BackgroundColorARGB as String] = [0.0, 0.0, 0.0, 0.0]
        }
        if tuning.subtitleBold {
            markup[kCMTextMarkupAttribute_BoldStyle as String] = true
        }
        if tuning.border > 0 {
            markup[kCMTextMarkupAttribute_CharacterEdgeStyle as String] = kCMTextMarkupCharacterEdgeStyle_Uniform
        } else if tuning.subtitleShadow > 0 {
            markup[kCMTextMarkupAttribute_CharacterEdgeStyle as String] = kCMTextMarkupCharacterEdgeStyle_DropShadow
        } else {
            markup[kCMTextMarkupAttribute_CharacterEdgeStyle as String] = kCMTextMarkupCharacterEdgeStyle_None
        }
        if let rule = AVTextStyleRule(textMarkupAttributes: markup) {
            item.textStyleRules = [rule]
        }
    }

    private static func parseHexRGBA(_ hex: String) -> (a: Double, r: Double, g: Double, b: Double)? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8, let value = UInt64(cleaned, radix: 16) else { return nil }
        if cleaned.count == 8 {
            return (
                Double((value >> 24) & 0xFF) / 255.0,
                Double((value >> 16) & 0xFF) / 255.0,
                Double((value >> 8) & 0xFF) / 255.0,
                Double(value & 0xFF) / 255.0
            )
        }
        return (
            1.0,
            Double((value >> 16) & 0xFF) / 255.0,
            Double((value >> 8) & 0xFF) / 255.0,
            Double(value & 0xFF) / 255.0
        )
    }

    public func stop() {
        loadRevision &+= 1
        cleanupObservers()
        if let output = videoOutput, let item = avPlayer.currentItem {
            item.remove(output)
        }
        videoOutput = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        pendingSeekRevision &+= 1
        pendingSeekTarget = nil
        pendingSeekUptime = 0
        audioSelectionRevision &+= 1
        subtitleSelectionRevision &+= 1
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        chapters = []
        onChaptersChange?([])
        state = .idle
    }

    // MARK: - Private

    private func loadChapters(from asset: AVURLAsset, totalDuration: Double) async -> [MediaChapter] {
        guard let locales = try? await asset.load(.availableChapterLocales), !locales.isEmpty else {
            return []
        }
        let preferredLocale = locales.first(where: { $0.identifier == Locale.current.identifier }) ?? locales[0]
        guard let groups = try? await asset.loadChapterMetadataGroups(
            withTitleLocale: preferredLocale,
            containingItemsWithCommonKeys: [.commonKeyTitle]
        ), !groups.isEmpty else {
            return []
        }
        var parsed: [(title: String, start: Double, end: Double?)] = []
        for (idx, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            guard start.isFinite, start >= 0 else { continue }
            let endCandidate = (group.timeRange.start + group.timeRange.duration).seconds
            let end = endCandidate.isFinite && endCandidate > start ? endCandidate : nil
            let titleItem = AVMetadataItem.metadataItems(
                from: group.items,
                filteredByIdentifier: .commonIdentifierTitle
            ).first
            let loadedTitle = (try? await titleItem?.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (loadedTitle?.isEmpty == false) ? loadedTitle! : uiText("章节 \(idx + 1)", "Chapter \(idx + 1)")
            parsed.append((title, start, end))
        }
        parsed.sort { $0.start < $1.start }
        return parsed.enumerated().map { idx, item in
            let fallbackEnd = idx + 1 < parsed.count ? parsed[idx + 1].start : (totalDuration > 0 ? totalDuration : nil)
            return MediaChapter(id: idx, title: item.title, startTime: item.start, endTime: item.end ?? fallbackEnd)
        }
    }

    private func loadMediaSelectionTracks(from asset: AVURLAsset, item: AVPlayerItem, checkLoad: () throws -> Void) async throws {
        let audioGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
        let subGroup = try? await asset.loadMediaSelectionGroup(for: .legible)
        let rawAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var audioMeta: [(codec: String?, channels: Int?)] = []
        for track in rawAudioTracks {
            if let desc = try? await track.load(.formatDescriptions).first {
                var code = CMFormatDescriptionGetMediaSubType(desc).bigEndian
                let fourCC = withUnsafeBytes(of: &code) { String(decoding: $0, as: UTF8.self) }.trimmingCharacters(in: .whitespaces)
                let count = CMAudioFormatDescriptionGetStreamBasicDescription(desc).map { Int($0.pointee.mChannelsPerFrame) }
                audioMeta.append((fourCC.isEmpty ? nil : fourCC, count))
            } else {
                audioMeta.append((nil, nil))
            }
        }
        try checkLoad()
        if let audioGroup {
            audioOptions = audioGroup.options
            let selected = item.currentMediaSelection.selectedMediaOption(in: audioGroup)
            audioTracks = audioGroup.options.enumerated().map { idx, opt in
                let meta: (codec: String?, channels: Int?) = idx < audioMeta.count ? audioMeta[idx] : (nil, nil)
                return MediaTrack(
                    id: idx,
                    kind: .audio,
                    title: opt.displayName,
                    language: opt.locale?.identifier,
                    codec: meta.codec,
                    channels: meta.channels,
                    isDefault: opt == audioGroup.defaultOption,
                    isSelected: opt == selected,
                    isHearingImpaired: opt.hasMediaCharacteristic(.describesVideoForAccessibility)
                )
            }
        } else {
            audioOptions = []
            audioTracks = []
        }

        if let subGroup {
            subtitleOptions = subGroup.options
            let selected = item.currentMediaSelection.selectedMediaOption(in: subGroup)
            subtitleTracks = subGroup.options.enumerated().map { idx, opt in
                MediaTrack(
                    id: idx,
                    kind: .subtitle,
                    title: opt.displayName,
                    language: opt.locale?.identifier,
                    codec: nil,
                    isDefault: opt == subGroup.defaultOption,
                    isSelected: opt == selected,
                    isForced: opt.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                    isHearingImpaired: opt.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility)
                        || opt.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility)
                )
            }
        } else {
            subtitleOptions = []
            subtitleTracks = []
        }

        if let audioGroup, let id = MediaLanguage.audio.preferred(audioTracks) {
            item.select(audioOptions[id], in: audioGroup)
            for i in audioTracks.indices { audioTracks[i].isSelected = i == id }
        }
        if let subGroup, let id = MediaLanguage.subtitles.preferred(subtitleTracks) {
            item.select(id < 0 ? nil : subtitleOptions[id], in: subGroup)
            for i in subtitleTracks.indices { subtitleTracks[i].isSelected = i == id }
        }
        onTracksChange?(audioTracks, subtitleTracks)
    }

    private func installObservers(for item: AVPlayerItem) {
        let revision = loadRevision
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.loadRevision == revision else { return }
                if self.pendingSeekTarget != nil {
                    if ProcessInfo.processInfo.systemUptime - self.pendingSeekUptime < 1.5 {
                        return
                    }
                    self.pendingSeekTarget = nil
                }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    self.currentTime = secs
                    self.onTimeUpdate?(self.currentTime, self.duration)
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadRevision == revision else { return }
                if let pendingTarget = self.pendingSeekTarget,
                   self.duration > 0,
                   pendingTarget < max(0, self.duration - 0.5) {
                    return
                }
                self.state = .ended
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadRevision == revision else { return }
                if observed.status == .failed {
                    let msg = observed.error?.localizedDescription ?? "Unknown AVPlayerItem error"
                    self.state = .failed(msg)
                }
            }
        }

        timeControlStatusObservation = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let status = observed.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.loadRevision == revision else { return }
                guard self.state != .idle && self.state != .loading && self.state != .ended else { return }
                if case .failed = self.state { return }
                switch status {
                case .waitingToPlayAtSpecifiedRate:
                    if self.state == .playing || self.state == .ready {
                        self.state = .buffering
                    }
                case .playing:
                    if self.state != .playing {
                        self.state = .playing
                    }
                case .paused:
                    if self.state == .playing || self.state == .buffering {
                        self.state = .paused
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    private func cleanupObservers() {
        if let token = timeObserverToken {
            avPlayer.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
    }
}
