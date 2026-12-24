import AVFoundation
import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

enum PlaybackAudioSession {
    private static let queue = DispatchQueue(label: "com.orbiray.audio-session", qos: .userInitiated)

    static func activateForMoviePlayback() {
        #if os(iOS) || os(tvOS)
        queue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
        }
        #endif
    }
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

    public var onStateChange: ((PlayerState) -> Void)?
    public var onTimeUpdate: ((Double, Double) -> Void)?
    public var onTracksChange: (([MediaTrack], [MediaTrack]) -> Void)?

    public weak var displayLayer: AVPlayerLayer?
    public let avPlayer: AVPlayer
    private var loadRevision: UInt64 = 0
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var audioOptions: [AVMediaSelectionOption] = []
    private var subtitleOptions: [AVMediaSelectionOption] = []

    public init(player: AVPlayer = AVPlayer()) {
        self.avPlayer = player
        self.avPlayer.actionAtItemEnd = .pause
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
        avPlayer.pause()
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
            throw playerError
        } catch {
            try checkLoad()
            let err = PlayerError.loadFailed(error.localizedDescription)
            state = .failed(err.localizedDescription)
            throw err
        }

        let item = AVPlayerItem(asset: asset)
        avPlayer.replaceCurrentItem(with: item)

        try await loadMediaSelectionTracks(from: asset, item: item, checkLoad: checkLoad)
        try checkLoad()

        if startPosition > 0 {
            let target = CMTime(seconds: startPosition, preferredTimescale: 600)
            await avPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            try checkLoad()
            currentTime = startPosition
        }

        installObservers(for: item)
        state = .ready
        onTimeUpdate?(currentTime, duration)
    }

    public func play() {
        guard avPlayer.currentItem != nil else { return }
        PlaybackAudioSession.activateForMoviePlayback()
        avPlayer.playImmediately(atRate: playbackRate)
        state = .playing
    }

    public func pause() {
        avPlayer.pause()
        let liveSecs = avPlayer.currentTime().seconds
        if liveSecs.isFinite && liveSecs >= 0 {
            currentTime = duration > 0 ? min(liveSecs, duration) : liveSecs
            onTimeUpdate?(currentTime, duration)
        }
        if state != .idle && state != .ended {
            state = .paused
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance: CMTime = exact ? .zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        avPlayer.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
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
        onTimeUpdate?(currentTime, duration)
    }

    public func setRate(_ rate: Float) {
        let clamped = max(0.25, min(rate, 4.0))
        playbackRate = clamped
        if state == .playing {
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
        Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            guard let self, self.loadRevision == capturedRev, self.avPlayer.currentItem === item else { return }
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
        Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            guard let self, self.loadRevision == capturedRev, self.avPlayer.currentItem === item else { return }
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

    public func stop() {
        loadRevision &+= 1
        cleanupObservers()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        state = .idle
    }

    // MARK: - Private

    private func loadMediaSelectionTracks(from asset: AVURLAsset, item: AVPlayerItem, checkLoad: () throws -> Void) async throws {
        let audioGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
        let subGroup = try? await asset.loadMediaSelectionGroup(for: .legible)
        try checkLoad()
        if let audioGroup {
            audioOptions = audioGroup.options
            let selected = item.currentMediaSelection.selectedMediaOption(in: audioGroup)
            audioTracks = audioGroup.options.enumerated().map { idx, opt in
                MediaTrack(
                    id: idx,
                    kind: .audio,
                    title: opt.displayName,
                    language: opt.locale?.identifier,
                    codec: nil,
                    isDefault: opt == audioGroup.defaultOption,
                    isSelected: opt == selected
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
                    isSelected: opt == selected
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
    }
}
