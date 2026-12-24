import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import XCTest
@testable import CorePlayer

@MainActor
private final class MockMPVDriver: MPVEngineDriver {
    var isDynamicLibraryAvailable: Bool = true
    var unavailableReason: String? = nil
    var forcedFailure: PlayerError?
    var loadCount = 0
    var shouldFailLoad: Bool = false
    var configured: MPVConfiguration?
    var loadedURL: URL?
    var loadedStartPosition: Double = 0
    var paused: Bool = true
    var lastSeek: (Double, Bool)?
    var rate: Float = 1.0
    var selectedAudioId: Int?
    var selectedSubId: Int?
    var subtitleDelay: Double = 0
    var audioDelay: Double = 0
    var addedExternalSubtitles: [URL] = []
    var stubbedCurrentTime: Double?
    var stubbedDuration: Double?
    var stubbedTerminalState: MPVPlaybackTerminalState = .active

    var prepareSurface: (() async throws -> Void)?
    func waitForSurface() async throws { try await prepareSurface?() }

    func configure(_ configuration: MPVConfiguration) throws {
        configured = configuration
    }

    func attachMetalLayer(_ layer: CAMetalLayer) {}

    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        loadCount += 1
        if let forcedFailure { throw forcedFailure }
        if shouldFailLoad {
            throw PlayerError.loadFailed("Simulated MPV load failure")
        }
        loadedURL = url
        loadedStartPosition = startPosition
        stubbedCurrentTime = startPosition
        stubbedDuration = 180
        stubbedTerminalState = .active
        return MPVLoadedMetadata(
            duration: 180,
            audioTracks: [
                MediaTrack(id: 1, kind: .audio, title: "Japanese FLAC", language: "jpn", codec: "flac", isDefault: true, isSelected: true),
                MediaTrack(id: 2, kind: .audio, title: "English AAC", language: "eng", codec: "aac")
            ],
            subtitleTracks: [
                MediaTrack(id: 1, kind: .subtitle, title: "简体中文 ASS", language: "zho", codec: "ass", isDefault: true, isSelected: true)
            ]
        )
    }

    func setPaused(_ paused: Bool) { self.paused = paused }
    func seek(to seconds: Double, exact: Bool) {
        lastSeek = (seconds, exact)
        stubbedCurrentTime = seconds
    }
    func setRate(_ rate: Float) { self.rate = rate }
    func setAudioTrack(id: Int) { selectedAudioId = id }
    func setSubtitleTrack(id: Int) { selectedSubId = id }
    func setSubtitleDelay(_ seconds: Double) { subtitleDelay = seconds }
    func setAudioDelay(_ seconds: Double) { audioDelay = seconds }
    func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) {
        addedExternalSubtitles.append(url)
        return ([MediaTrack(id: 1, kind: .subtitle, title: "简体中文 ASS"),
                 MediaTrack(id: 8, kind: .subtitle, title: url.lastPathComponent, isSelected: true)], true)
    }
    func stop() { paused = true }
    func queryCurrentTime() -> Double? { stubbedCurrentTime }
    func queryDuration() -> Double? { stubbedDuration }
    func queryDidReachEnd() -> Bool { stubbedTerminalState == .ended }
    func queryTerminalState() -> MPVPlaybackTerminalState { stubbedTerminalState }
}

final class CorePlayerTests: XCTestCase {
    #if os(macOS)
    @MainActor
    func testReloadRestoresDrawableWithoutChangingViewport() {
        let view = MetalHostNSView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let layer = view.metalLayer
        layer.bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
        layer.contentsScale = 2
        layer.drawableSize = CGSize(width: 1, height: 1)
        let frame = layer.frame
        view.restoreDrawableSize()
        XCTAssertEqual(layer.drawableSize, CGSize(width: 2560, height: 1440))
        XCTAssertEqual(layer.frame, frame)
    }

    @MainActor
    func testMetalResizeUsesVisibleVideoAndRestoresAfterFullscreen() {
        let view = MetalHostNSView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        view.metalLayer.bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        view.setVideoAspect(4.0 / 3.0)
        for (width, height, expected) in [(640.0, 360.0, 480.0), (890, 560, 746.6667),
                                          (420, 250, 333.3333), (2560, 1440, 1920), (420, 250, 333.3333)] {
            view.setFrameSize(CGSize(width: width, height: height))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let scale = view.metalLayer.affineTransform()
            XCTAssertEqual(scale.a, scale.d)
            XCTAssertEqual(1920 * scale.a, expected, accuracy: 0.001)
            XCTAssertEqual(view.metalLayer.position, CGPoint(x: width / 2, y: height / 2))
        }
        view.setVideoAspect(2.4)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.metalLayer.frame.width, 420, accuracy: 0.001)
    }
    #endif

    @MainActor
    func testStopWhileWaitingForMetalDoesNotStartFallback() async throws {
        let driver = MockMPVDriver()
        let backend = MPVBackend(driver: driver)
        let controller = PlayerSessionController(mpvBackend: backend)
        driver.prepareSurface = { [weak backend] in
            await Task.yield()
            backend?.stop()
        }
        do {
            try await controller.load(url: URL(fileURLWithPath: "/test.mkv"))
            XCTFail("Stopped load resumed")
        } catch is CancellationError {}
        XCTAssertNil(driver.configured)
        XCTAssertNil(controller.lastFallbackNotice)
        XCTAssertEqual(backend.state, .idle)
    }

    @MainActor
    func testMatroskaSoftwareStartup() async throws {
        let driver = MockMPVDriver()
        let controller = PlayerSessionController(mpvBackend: MPVBackend(driver: driver))
        let tagged = URL(fileURLWithPath: "/tmp/[GB][1080P][H.264-10bit flac].mkv")
        try await controller.load(url: tagged, autoPlay: false)
        XCTAssertEqual(driver.configured?.hwdec, "no")
        let plain = URL(fileURLWithPath: "/tmp/Hi10P.mkv")
        try await controller.load(url: plain, startPosition: 3, autoPlay: false)
        XCTAssertEqual(driver.configured?.hwdec, "no")
        XCTAssertEqual(driver.loadedStartPosition, 3)
        driver.shouldFailLoad = true
        do {
            try await controller.load(url: tagged)
            XCTFail("Expected MPV error")
        } catch {
            XCTAssertEqual(error as? PlayerError, .loadFailed("Simulated MPV load failure"))
        }
        XCTAssertEqual(controller.activeBackendType, .mpv)
    }

    @MainActor
    func testNetworkFailuresNeverReopenStream() async throws {
        for path in ["video.mkv?x=1", "stream", "video.php", "stream.bin"] {
            for message in ["Timed out waiting for MPV_EVENT_FILE_LOADED", "HTTP 403", "TLS failure", "EOF"] {
                let driver = MockMPVDriver()
                let controller = PlayerSessionController(mpvBackend: MPVBackend(driver: driver))
                driver.forcedFailure = .loadFailed(message)
                do {
                    try await controller.load(url: URL(string: "https://media.invalid/" + path)!)
                    XCTFail("Expected failure")
                } catch {
                    XCTAssertEqual(error as? PlayerError, driver.forcedFailure)
                }
                XCTAssertEqual(driver.loadCount, 1)
                XCTAssertNil(controller.lastFallbackNotice)
            }
        }
    }

    @MainActor
    func testExtensionlessHigh10Hint() async throws {
        let driver = MockMPVDriver()
        let controller = PlayerSessionController(mpvBackend: MPVBackend(driver: driver))
        try await controller.load(url: URL(string: "https://media.invalid/Hi10P?token=test")!,
                                  hints: .init(containerExtension: "mkv"), autoPlay: false)
        XCTAssertEqual(driver.configured?.hwdec, "no")
        XCTAssertEqual(driver.loadCount, 1)
    }

    @MainActor
    func testRoutingRecommendationRules() {
        let mkvHints = MediaRoutingHints(containerExtension: "mkv", hdrType: "dolby_vision", deviceSupportsNativeDolbyVision: true)
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: mkvHints, mpvAvailable: true), .mpv)

        let mp4DvHints = MediaRoutingHints(containerExtension: "mp4", hdrType: "dolby_vision", deviceSupportsNativeDolbyVision: true)
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: mp4DvHints, mpvAvailable: true), .avPlayer)

        // Plain MP4/MOV/M4V should also default to native AVPlayer to guarantee audio/video output in UI
        let plainMP4 = MediaRoutingHints(containerExtension: "mp4")
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: plainMP4, mpvAvailable: true), .avPlayer)

        // When LGPL dynamic libmpv is not yet linked, fall back cleanly to AVPlayer
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: mkvHints, mpvAvailable: false), .avPlayer)
    }

    @MainActor
    func testMPVBackendLifecycleWithMockDriver() async throws {
        let driver = MockMPVDriver()
        let mpv = MPVBackend(driver: driver)
        let url = URL(fileURLWithPath: "/tmp/sample.mkv")

        try await mpv.load(url: url, startPosition: 12.5, headers: ["X-Test": "1"])
        XCTAssertEqual(driver.configured?.hwdec, "videotoolbox")
        XCTAssertEqual(mpv.state, .ready)
        XCTAssertEqual(mpv.duration, 180)
        XCTAssertEqual(mpv.currentTime, 12.5)
        XCTAssertEqual(mpv.audioTracks.count, 2)
        XCTAssertEqual(mpv.subtitleTracks.count, 1)

        mpv.play()
        XCTAssertEqual(mpv.state, .playing)
        XCTAssertFalse(driver.paused)

        mpv.seek(to: 45, exact: true)
        XCTAssertEqual(mpv.currentTime, 45)
        XCTAssertEqual(driver.lastSeek?.0, 45)
        XCTAssertEqual(driver.lastSeek?.1, true)

        mpv.setRate(1.5)
        XCTAssertEqual(mpv.playbackRate, 1.5)
        mpv.selectAudioTrack(id: 2)
        XCTAssertTrue(mpv.audioTracks.first(where: { $0.id == 2 })?.isSelected == true)

        mpv.setSubtitleDelay(0.4)
        mpv.setAudioDelay(-0.1)
        mpv.loadExternalSubtitle(url: URL(fileURLWithPath: "/tmp/ext.ass"))
        XCTAssertEqual(mpv.subtitleTracks.count, 2)
        let replacement = URL(fileURLWithPath: "/tmp/second.srt")
        mpv.loadExternalSubtitle(url: replacement)
        XCTAssertEqual(mpv.externalSubtitleURLs, [replacement])
        XCTAssertEqual(mpv.subtitleTracks.filter(\.isSelected).map(\.id), [8])
        mpv.selectSubtitleTrack(id: 1)
        XCTAssertEqual(mpv.subtitleTracks.filter(\.isSelected).map(\.id), [1])
        mpv.selectSubtitleTrack(id: -1)
        XCTAssertFalse(mpv.subtitleTracks.contains(where: \.isSelected))
        XCTAssertEqual(mpv.subtitleDelay, 0.4)
        XCTAssertEqual(mpv.audioDelay, -0.1)

        mpv.pause()
        XCTAssertEqual(mpv.state, .paused)
        mpv.stop()
        XCTAssertEqual(mpv.state, .idle)
    }

    func testMPVTerminalStateEvaluatorDistinguishesEndPrematureEOFErrorStopAndSeekTransientEOF() {
        // 1. Transient eof-reached during seek/buffering or while core is active must remain .active
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    isSeekPending: true,
                    isCoreIdle: true,
                    isEOFReachedProperty: true,
                    timePos: 35,
                    duration: 60
                )
            ),
            .active
        )
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    isMPVSeeking: true,
                    isCoreIdle: true,
                    isEOFReachedProperty: true,
                    timePos: 35,
                    duration: 60
                )
            ),
            .active
        )
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    isPausedForCache: true,
                    isCoreIdle: true,
                    isEOFReachedProperty: true,
                    timePos: 35,
                    duration: 60
                )
            ),
            .active
        )
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    isCoreIdle: false,
                    isEOFReachedProperty: true,
                    timePos: 35,
                    duration: 60
                )
            ),
            .active
        )

        // 2. Truncated file: settled at eof-reached + core-idle far before duration -> .failed (NEVER .ended)
        let truncatedState = MPVTerminalStateEvaluator.evaluate(
            MPVPlaybackSignalSnapshot(
                isCoreIdle: true,
                isEOFReachedProperty: true,
                timePos: 35,
                duration: 60
            )
        )
        if case .failed(let msg) = truncatedState {
            XCTAssertTrue(msg.contains("35.0s"))
        } else {
            XCTFail("Expected .failed for truncated premature EOF, got \(truncatedState)")
        }

        // 3. MPV_EVENT_END_FILE with ERROR -> .failed (NEVER .ended)
        let errorState = MPVTerminalStateEvaluator.evaluate(
            MPVPlaybackSignalSnapshot(
                currentPlaylistEntryId: 2,
                endFileEvent: MPVEndFileEvent(reason: .error, errorCode: -13, playlistEntryId: 2, errorMessage: "loading failed"),
                timePos: 35,
                duration: 60
            )
        )
        XCTAssertEqual(errorState, .failed("loading failed"))

        // 4. MPV_EVENT_END_FILE with STOP / QUIT -> .stopped (NEVER .ended)
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    currentPlaylistEntryId: 2,
                    endFileEvent: MPVEndFileEvent(reason: .stop, playlistEntryId: 2),
                    timePos: 35,
                    duration: 60
                )
            ),
            .stopped
        )
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    currentPlaylistEntryId: 2,
                    endFileEvent: MPVEndFileEvent(reason: .quit, playlistEntryId: 2),
                    timePos: 35,
                    duration: 60
                )
            ),
            .stopped
        )

        // 5. MPV_EVENT_END_FILE with premature EOF (35s / 60s) -> .failed (NEVER .ended)
        let prematureEventState = MPVTerminalStateEvaluator.evaluate(
            MPVPlaybackSignalSnapshot(
                currentPlaylistEntryId: 2,
                endFileEvent: MPVEndFileEvent(reason: .eof, playlistEntryId: 2),
                timePos: 35,
                duration: 60
            )
        )
        if case .failed = prematureEventState {
            // expected
        } else {
            XCTFail("Expected .failed for premature END_FILE EOF, got \(prematureEventState)")
        }

        // 6. Stale playlist_entry_id END_FILE must be ignored
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    currentPlaylistEntryId: 3,
                    endFileEvent: MPVEndFileEvent(reason: .eof, playlistEntryId: 2),
                    timePos: 10,
                    duration: 60
                )
            ),
            .active
        )

        // 7. Genuine end-of-file (keep-open=yes at tail) -> .ended
        XCTAssertEqual(
            MPVTerminalStateEvaluator.evaluate(
                MPVPlaybackSignalSnapshot(
                    isCoreIdle: true,
                    isEOFReachedProperty: true,
                    timePos: 59.5,
                    duration: 60
                )
            ),
            .ended
        )
    }

    @MainActor
    func testMPVBackendPreservesActualPositionOnPrematureEOFAndErrorsWhileSavingRealEnd() async throws {
        let driver = MockMPVDriver()
        let mpv = MPVBackend(driver: driver)
        try await mpv.load(url: URL(fileURLWithPath: "/tmp/truncated.mkv"), startPosition: 0)
        mpv.play()

        // Simulate premature EOF at 35s of 180s
        driver.stubbedCurrentTime = 35.0
        driver.stubbedTerminalState = .failed("Playback stopped at premature EOF (35.0s / 180.0s)")
        mpv.refreshClockFromDriver()

        XCTAssertEqual(mpv.currentTime, 35.0, accuracy: 0.01)
        if case .failed(let msg) = mpv.state {
            XCTAssertTrue(msg.contains("35.0s"))
        } else {
            XCTFail("Expected .failed state on premature EOF, got \(mpv.state)")
        }
        // Pausing on dismiss must preserve failed state and 35.0s (never inflate to 180s or mark ended)
        mpv.pause()
        XCTAssertEqual(mpv.currentTime, 35.0, accuracy: 0.01)
        if case .failed = mpv.state {
            // expected
        } else {
            XCTFail("Expected .failed to remain preserved after pause, got \(mpv.state)")
        }

        // Simulate real end-of-file on a healthy clip -> must transition to .ended at duration
        try await mpv.load(url: URL(fileURLWithPath: "/tmp/healthy.mkv"), startPosition: 175)
        mpv.play()
        driver.stubbedCurrentTime = 179.6
        driver.stubbedTerminalState = .ended
        mpv.refreshClockFromDriver()

        XCTAssertEqual(mpv.state, .ended)
        XCTAssertEqual(mpv.currentTime, 180.0, accuracy: 0.01)
        mpv.stop()
    }

    @MainActor
    func testExternalChineseGB18030SubtitleTranscodesCleanlyToUTF8() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:03,000\n复仇者联盟：终局之战\n"
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let gbkData = try XCTUnwrap(srtText.data(using: gb18030))
        XCTAssertNil(String(data: gbkData, encoding: .utf8), "Test fixture must be non-UTF-8 GB18030")

        let gbkURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-gbk-\(UUID().uuidString).srt")
        try gbkData.write(to: gbkURL)
        defer { try? FileManager.default.removeItem(at: gbkURL) }

        let driver = DynamicLibMPVDriver(headlessMode: true)
        let preparedURL = driver.prepareUTF8SubtitleIfNeeded(gbkURL)
        defer {
            if preparedURL != gbkURL {
                try? FileManager.default.removeItem(at: preparedURL)
            }
        }
        XCTAssertNotEqual(preparedURL, gbkURL)
        let utf8Decoded = try String(contentsOf: preparedURL, encoding: .utf8)
        XCTAssertTrue(utf8Decoded.contains("复仇者联盟：终局之战"))
    }

    @MainActor
    func testStoppedAVLoadCannotRestartOrFallBack() async throws {
        let url = try await Self.generateSyntheticMP4(durationSeconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let driver = MockMPVDriver()
        let controller = PlayerSessionController(mpvBackend: MPVBackend(driver: driver))
        let load = Task { try await controller.load(url: url) }
        while controller.avBackend.state == .idle { await Task.yield() }
        controller.stop()
        do {
            try await load.value
            XCTFail("Stopped AV load resumed")
        } catch is CancellationError {}
        XCTAssertNil(controller.avBackend.avPlayer.currentItem)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(driver.loadedURL)
    }

    @MainActor
    func testRealLocalMP4PlaybackWithAVBackendAndRouterFallback() async throws {
        let sampleURL = try await Self.generateSyntheticMP4(durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: sampleURL) }

        // Simulate MPV failing to load so Router preserves startPosition and falls back to AVBackend
        let failingDriver = MockMPVDriver()
        failingDriver.shouldFailLoad = true
        let controller = PlayerSessionController(
            mpvBackend: MPVBackend(driver: failingDriver),
            avBackend: AVBackend()
        )

        let hints = MediaRoutingHints(containerExtension: "mkv")
        try await controller.load(url: sampleURL, startPosition: 0.5, hints: hints, autoPlay: true)

        XCTAssertEqual(controller.activeBackendType, .avPlayer)
        XCTAssertNotNil(controller.lastFallbackNotice)
        XCTAssertGreaterThan(controller.duration, 1.5)
        XCTAssertEqual(controller.state, .playing)

        controller.setRate(1.25)
        XCTAssertEqual(controller.playbackRate, 1.25)

        controller.seek(to: 1.0, exact: true)
        XCTAssertEqual(controller.currentTime, 1.0, accuracy: 0.1)

        controller.pause()
        XCTAssertEqual(controller.state, .paused)
        controller.stop()
        XCTAssertEqual(controller.state, .idle)
    }

    /// 现场使用 AVAssetWriter 生成合法的本地 H.264 MP4，验证真实 AVFoundation 本地播放管线。
    private static func generateSyntheticMP4(durationSeconds: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-test-\(UUID().uuidString).mp4")
        let width = 320
        let height = 180
        let fps: Int32 = 15

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = durationSeconds * Int(fps)
        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &pixelBuffer
            )
            XCTAssertEqual(status, kCVReturnSuccess)
            if let pb = pixelBuffer {
                CVPixelBufferLockBaseAddress(pb, [])
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                    memset(base, Int32((frameIdx * 8) % 255), bytesPerRow * height)
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
                XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts))
            }
        }

        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume()
            }
        }
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}

final class AppLanguageTests: XCTestCase {
    func testEnglishCatalogLoads() {
        XCTAssertEqual(AppLanguage.translations["手动填写"], "Enter manually")
        XCTAssertEqual(AppLanguage.translations["设置"], "Settings")
        XCTAssertEqual(AppLanguage.translations["主屏幕"], "Home")
        XCTAssertEqual(AppLanguage.translations["字幕"], "Subtitles")
    }
}

final class MediaLanguageTests: XCTestCase {
    func testLanguageTagsAndSidecars() {
        XCTAssertEqual(MediaLanguage.normalized("eng"), "en")
        XCTAssertEqual(MediaLanguage.normalized("chi"), "zh")
        XCTAssertEqual(MediaLanguage.normalized("jpn"), "ja")
        XCTAssertTrue(MediaLanguage.matchesFilename("Film.ENG.ass", "en-CN"))
        XCTAssertTrue(MediaLanguage.matchesFilename("Film.chs.ass", "zh-CN"))
        XCTAssertFalse(MediaLanguage.matchesFilename("Film.chs.ass", "zh-TW"))
    }
}

final class StreamReconnectPolicyTests: XCTestCase {
    func testReconnectLimitsBackoffCancelAndAuthGuard() {
        let policy = StreamReconnectPolicy(maxAttempts: 3, baseDelaySeconds: 0.5, maxDelaySeconds: 4.0)

        let d0 = policy.evaluate(attempt: 0, error: .transientNetwork, lastPositionSeconds: 42.5)
        XCTAssertTrue(d0.shouldRetry)
        XCTAssertEqual(d0.delaySeconds, 0.5)
        XCTAssertEqual(d0.resumePositionSeconds, 42.5)

        let d1 = policy.evaluate(attempt: 1, error: .transientNetwork, lastPositionSeconds: 42.5)
        XCTAssertTrue(d1.shouldRetry)
        XCTAssertEqual(d1.delaySeconds, 1.0)

        let d3 = policy.evaluate(attempt: 3, error: .transientNetwork, lastPositionSeconds: 42.5)
        XCTAssertFalse(d3.shouldRetry)

        XCTAssertFalse(policy.evaluate(attempt: 0, error: .authenticationDenied, lastPositionSeconds: 10).shouldRetry)
        XCTAssertFalse(policy.evaluate(attempt: 0, error: .cancelled, lastPositionSeconds: 10).shouldRetry)
        XCTAssertFalse(policy.evaluate(attempt: 0, error: .notFound, lastPositionSeconds: 10).shouldRetry)
        XCTAssertFalse(policy.evaluate(attempt: 0, error: .invalidMedia, lastPositionSeconds: 10).shouldRetry)
    }

    func testThumbnailGeneratorSkipsRemoteURLs() async {
        let generator = VideoThumbnailGenerator(maxEntries: 4)
        let remote = URL(string: "http://127.0.0.1:8787/stream.mkv")!
        let image = await generator.thumbnail(for: remote, at: 10)
        XCTAssertNil(image)
    }

    func testClassifyReconnectErrorMapsAuthCancelAndNetwork() {
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("HTTP 401 Unauthorized"), .authenticationDenied)
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("403 Forbidden"), .authenticationDenied)
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("permission denied"), .authenticationDenied)
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("Request cancelled"), .cancelled)
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("404 Not Found"), .notFound)
        XCTAssertEqual(PlayerSessionController.classifyReconnectError("connection reset by peer"), .transientNetwork)
    }

    func testAdaptiveBufferExpandsOnStallAndShrinksWhenHealthyWithBounds() {
        var buffer = AdaptiveBufferController(initialMiB: 64, minMiB: 32, maxMiB: 256)
        XCTAssertEqual(buffer.currentMiB, 64)
        XCTAssertEqual(buffer.backMiB, 16)

        XCTAssertEqual(buffer.update(cachedSeconds: 2, stalled: true), 128)
        XCTAssertEqual(buffer.update(cachedSeconds: 1, stalled: true), 256)
        XCTAssertEqual(buffer.update(cachedSeconds: 0, stalled: true), 256) // upper bound

        XCTAssertEqual(buffer.update(cachedSeconds: 25, stalled: false), 240)
        for _ in 0..<20 {
            _ = buffer.update(cachedSeconds: 30, stalled: false)
        }
        XCTAssertEqual(buffer.currentMiB, 32) // lower bound
        XCTAssertEqual(buffer.backMiB, 8)
    }

    @MainActor
    func testSubtitleStyleReturnsFalseAndPreservesStateWithoutDynamicDriver() {
        let controller = PlayerSessionController()
        XCTAssertEqual(controller.subtitleScalePercent, 100)
        XCTAssertEqual(controller.subtitleColorHex, "#FFFFFF")
        let applied = controller.applySubtitleStyle(size: 150, color: "#FFE066", border: 6, overrideASS: true)
        XCTAssertFalse(applied)
        XCTAssertEqual(controller.subtitleScalePercent, 100)
        XCTAssertEqual(controller.subtitleColorHex, "#FFFFFF")
        XCTAssertEqual(controller.subtitleBorderSize, 3)
        XCTAssertFalse(controller.subtitleOverrideASS)
    }

    @MainActor
    func testStructuredErrorClassifierOverridesMessageClassification() {
        let controller = PlayerSessionController()
        controller.structuredErrorClassifier = { .authenticationDenied }
        XCTAssertEqual(controller.structuredErrorClassifier?(), .authenticationDenied)
        let decision = controller.evaluateReconnect(attempt: 0, error: .authenticationDenied)
        XCTAssertFalse(decision.shouldRetry)
    }

    func testStablePlaybackTrackerRequiresContinuousForwardProgress() {
        var tracker = StablePlaybackTracker(thresholdSeconds: 10.0)
        tracker.beginPlaying(uptime: 0)
        XCTAssertFalse(tracker.recordProgress(mediaTime: 1, uptime: 1))
        XCTAssertFalse(tracker.recordProgress(mediaTime: 2, uptime: 2))
        XCTAssertEqual(tracker.accumulated, 1.0, accuracy: 0.001)

        // Stall resets accumulation
        XCTAssertFalse(tracker.recordProgress(mediaTime: 2, uptime: 3))
        XCTAssertEqual(tracker.accumulated, 0)

        // Long callback gap resets accumulation instead of adding entire gap
        XCTAssertFalse(tracker.recordProgress(mediaTime: 3, uptime: 4))
        XCTAssertEqual(tracker.accumulated, 1.0, accuracy: 0.001)
        XCTAssertFalse(tracker.recordProgress(mediaTime: 4, uptime: 12))
        XCTAssertEqual(tracker.accumulated, 0)

        // Large jump resets accumulation
        XCTAssertFalse(tracker.recordProgress(mediaTime: 5, uptime: 13))
        XCTAssertEqual(tracker.accumulated, 1.0, accuracy: 0.001)
        XCTAssertFalse(tracker.recordProgress(mediaTime: 25, uptime: 14))
        XCTAssertEqual(tracker.accumulated, 0)

        // Buffering interruption resets accumulation
        XCTAssertFalse(tracker.recordProgress(mediaTime: 26, uptime: 15))
        tracker.reset()
        XCTAssertEqual(tracker.accumulated, 0)

        // Continuous 1s ticks reach 10s threshold and trigger reset
        tracker.beginPlaying(uptime: 100)
        XCTAssertFalse(tracker.recordProgress(mediaTime: 0, uptime: 100))
        for i in 1...9 {
            XCTAssertFalse(tracker.recordProgress(mediaTime: Double(i), uptime: 100 + Double(i)))
        }
        XCTAssertTrue(tracker.recordProgress(mediaTime: 10, uptime: 110))
        XCTAssertEqual(tracker.accumulated, 0)
    }

    @MainActor
    func testTemporaryPlaybackRateBoostDoesNotTriggerPreferencePersistence() {
        let controller = PlayerSessionController()
        var savedCount = 0
        controller.onPreferenceChanged = { _ in savedCount += 1 }

        controller.setRate(2.0, persist: false)
        XCTAssertEqual(controller.playbackRate, 2.0, accuracy: 0.001)
        XCTAssertEqual(savedCount, 0)

        controller.setRate(1.0, persist: false)
        XCTAssertEqual(controller.playbackRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(savedCount, 0)

        controller.setRate(1.5)
        XCTAssertEqual(controller.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(savedCount, 1)
    }
}
