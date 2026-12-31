import AVFoundation
import CoreMedia
import CoreVideo
import ImageIO
import QuartzCore
import VideoToolbox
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
    var stubbedChapters: [MediaChapter] = []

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
    func queryChapters() -> [MediaChapter] { stubbedChapters }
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

    @MainActor
    func testRealMPVAndAVPlayerScreenshotCaptureProducesValidPNGAndJPEG() async throws {
        let sampleURL = try await Self.generateSyntheticMP4(durationSeconds: 2)
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-real-shots-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: sampleURL)
            try? FileManager.default.removeItem(at: outDir)
        }

        // 1. AVPlayer real screenshot (paused)
        let avController = PlayerSessionController(mpvBackend: MPVBackend(driver: UnlinkedLGPLMPVDriver()), avBackend: AVBackend())
        try await avController.load(url: sampleURL, startPosition: 0.4, autoPlay: false)
        XCTAssertEqual(avController.activeBackendType, .avPlayer)
        let avShot = try await avController.captureScreenshot(includeSubtitles: true, format: .png, directory: outDir, copyToClipboard: false)
        let avBytes = try Data(contentsOf: avShot.fileURL)
        XCTAssertTrue(avBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]), "AVPlayer screenshot must produce valid PNG")
        avController.stop()

        // 2. Real DynamicLibMPVDriver screenshot via screenshot-raw + ImageIO (even when MPVKit FFmpeg has no PNG/JPG encoders!)
        let dylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("../../.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let altDylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let explicitPaths = [dylibURL.path, altDylibURL.path].filter { FileManager.default.fileExists(atPath: $0) }
        let dynDriver = DynamicLibMPVDriver(candidatePaths: explicitPaths.isEmpty ? nil : explicitPaths)
        if !explicitPaths.isEmpty {
            XCTAssertTrue(dynDriver.isDynamicLibraryAvailable, "DynamicLibMPVDriver must load local LibmpvDynamic.framework")
        }
        if dynDriver.isDynamicLibraryAvailable {
            let layer = PlaybackMetalLayer()
            layer.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
            layer.drawableSize = CGSize(width: 320, height: 180)
            dynDriver.attachMetalLayer(layer)
            let mpvController = PlayerSessionController(mpvBackend: MPVBackend(driver: dynDriver), avBackend: AVBackend())
            try await mpvController.load(
                url: sampleURL,
                startPosition: 0.4,
                hints: MediaRoutingHints(containerExtension: "mkv", preferNativeDolbyMode: false),
                autoPlay: true
            )
            XCTAssertEqual(mpvController.activeBackendType, .mpv, "Must actually route to MPV backend")
            try await Task.sleep(for: .milliseconds(350))

            // Capture while playing
            let rawPlaying = dynDriver.captureRawScreenshot(includeSubtitles: true)
            XCTAssertNotNil(rawPlaying, "captureRawScreenshot while playing failed; diagnostics=\(dynDriver.diagnostics)")
            XCTAssertEqual(rawPlaying?.width, 320)
            XCTAssertEqual(rawPlaying?.height, 180)

            // Capture while paused (PNG, JPEG, WebP)
            mpvController.pause()
            try await Task.sleep(for: .milliseconds(100))
            let mpvShotPNG = try await mpvController.captureScreenshot(includeSubtitles: true, format: .png, directory: outDir, copyToClipboard: false)
            let mpvPNGBytes = try Data(contentsOf: mpvShotPNG.fileURL)
            XCTAssertTrue(mpvPNGBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]), "MPV screenshot-raw PNG must produce valid PNG")

            let mpvShotJPG = try await mpvController.captureScreenshot(includeSubtitles: false, format: .jpg, directory: outDir, copyToClipboard: false)
            let mpvJPGBytes = try Data(contentsOf: mpvShotJPG.fileURL)
            XCTAssertTrue(mpvJPGBytes.starts(with: [0xFF, 0xD8, 0xFF]), "MPV screenshot-raw JPEG must produce valid JPEG")

            let mpvShotWebP = try await mpvController.captureScreenshot(includeSubtitles: true, format: .webp, directory: outDir, copyToClipboard: false)
            let mpvWebPBytes = try Data(contentsOf: mpvShotWebP.fileURL)
            XCTAssertGreaterThan(mpvWebPBytes.count, 100, "MPV screenshot-raw WebP (or fallback) must produce non-empty image")
            XCTAssertEqual(mpvShotWebP.format, ScreenshotFormat.webp.effectiveWritableFormat)
            if !ScreenshotFormat.webp.isEncodingSupported {
                XCTAssertEqual(mpvShotWebP.fileURL.pathExtension, "png", "Unsupported WebP encoder must write .png matching actual PNG content")
                XCTAssertTrue(mpvWebPBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            }
            mpvController.stop()

            // 3. Real 10-bit HEVC through MPV (which may return 16-bit rgba64 from screenshot-raw)
            if let sample10Bit = try? await Self.generateSynthetic10BitHEVC(durationSeconds: 1) {
                defer { try? FileManager.default.removeItem(at: sample10Bit) }
                let hevcDriver = DynamicLibMPVDriver(candidatePaths: explicitPaths.isEmpty ? nil : explicitPaths)
                let hevcLayer = PlaybackMetalLayer()
                hevcLayer.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
                hevcLayer.drawableSize = CGSize(width: 320, height: 180)
                hevcDriver.attachMetalLayer(hevcLayer)
                let hevcController = PlayerSessionController(mpvBackend: MPVBackend(driver: hevcDriver), avBackend: AVBackend())
                try await hevcController.load(
                    url: sample10Bit,
                    startPosition: 0.2,
                    hints: MediaRoutingHints(containerExtension: "mkv", preferNativeDolbyMode: false),
                    autoPlay: true
                )
                try await Task.sleep(for: .milliseconds(350))
                hevcController.pause()
                let shot10 = try await hevcController.captureScreenshot(includeSubtitles: true, format: .png, directory: outDir, copyToClipboard: false)
                let shot10Bytes = try Data(contentsOf: shot10.fileURL)
                XCTAssertTrue(shot10Bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]), "10-bit HEVC MPV screenshot must produce valid PNG")
                let shot10JPG = try await hevcController.captureScreenshot(includeSubtitles: false, format: .jpg, directory: outDir, copyToClipboard: false)
                let shot10JPGBytes = try Data(contentsOf: shot10JPG.fileURL)
                XCTAssertTrue(shot10JPGBytes.starts(with: [0xFF, 0xD8, 0xFF]), "10-bit HEVC MPV screenshot must produce valid JPEG")
                hevcController.stop()
            }
        }
    }

    func testFrameProbeMakeCGImageChannelFidelityFor8BitAnd16BitFormats() throws {
        struct MockNode { var value: UInt; var format: Int32 }
        struct MockList { var count: Int32; var values: UnsafeMutablePointer<MockNode>?; var keys: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? }
        struct MockBytes { var data: UnsafeMutablePointer<UInt8>?; var size: Int }

        func buildAndDecode(format: String, width: Int, height: Int, stride: Int, pixels: [UInt8]) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            var mutablePixels = pixels
            let fmtStr = strdup(format)!
            let kW = strdup("w")!, kH = strdup("h")!, kS = strdup("stride")!, kF = strdup("format")!, kD = strdup("data")!
            defer {
                for p in [fmtStr, kW, kH, kS, kF, kD] { Darwin.free(p) }
            }
            let image: CGImage? = mutablePixels.withUnsafeMutableBufferPointer { pixBuf in
                var ba = MockBytes(data: pixBuf.baseAddress, size: pixBuf.count)
                return withUnsafeMutablePointer(to: &ba) { baPtr in
                    var values: [MockNode] = [
                        MockNode(value: UInt(bitPattern: width), format: 4),
                        MockNode(value: UInt(bitPattern: height), format: 4),
                        MockNode(value: UInt(bitPattern: stride), format: 4),
                        MockNode(value: UInt(bitPattern: fmtStr), format: 1),
                        MockNode(value: UInt(bitPattern: baPtr), format: 9)
                    ]
                    var keys: [UnsafeMutablePointer<CChar>?] = [kW, kH, kS, kF, kD]
                    return values.withUnsafeMutableBufferPointer { vBuf in
                        keys.withUnsafeMutableBufferPointer { kBuf in
                            var list = MockList(count: 5, values: vBuf.baseAddress, keys: kBuf.baseAddress)
                            return withUnsafeMutablePointer(to: &list) { listPtr in
                                var root = MockNode(value: UInt(bitPattern: listPtr), format: 8)
                                return withUnsafePointer(to: &root) { rootPtr in
                                    FrameProbe.makeCGImage(from: UnsafeRawPointer(rootPtr)).image
                                }
                            }
                        }
                    }
                }
            }
            let cg = try XCTUnwrap(image, "FrameProbe.makeCGImage failed for format \(format)")
            XCTAssertEqual(cg.width, width)
            XCTAssertEqual(cg.height, height)

            // Round-trip through PNG encoding & ImageIO decode to verify actual RGB colors (catches R/B swap & endianness bugs)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-fmt-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let pngURL = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "check.mkv", timestampSeconds: 1, format: .png)
            try ScreenshotImageHelper.write(cg, to: pngURL, format: .png)
            let jpgURL = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "check.mkv", timestampSeconds: 1, format: .jpg)
            try ScreenshotImageHelper.write(cg, to: jpgURL, format: .jpg)
            XCTAssertTrue(try Data(contentsOf: jpgURL).starts(with: [0xFF, 0xD8, 0xFF]))

            let src = try XCTUnwrap(CGImageSourceCreateWithURL(pngURL as CFURL, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            var rgba = [UInt8](repeating: 0, count: 4)
            let decodeSpace = decoded.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(
                data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: decodeSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return (rgba[0], rgba[1], rgba[2])
        }

        // Known color: R=220, G=110, B=40
        let bgr0 = try buildAndDecode(format: "bgr0", width: 2, height: 2, stride: 8, pixels: Array(repeating: [40, 110, 220, 0] as [UInt8], count: 4).flatMap { $0 })
        XCTAssertEqual(bgr0.r, 220); XCTAssertEqual(bgr0.g, 110); XCTAssertEqual(bgr0.b, 40)

        let rgb0 = try buildAndDecode(format: "rgb0", width: 2, height: 2, stride: 8, pixels: Array(repeating: [220, 110, 40, 0] as [UInt8], count: 4).flatMap { $0 })
        XCTAssertEqual(rgb0.r, 220); XCTAssertEqual(rgb0.g, 110); XCTAssertEqual(rgb0.b, 40)

        func u16LE(_ v8: UInt8) -> [UInt8] {
            let v16 = UInt16(v8) * 257
            return [UInt8(v16 & 0xFF), UInt8(v16 >> 8)]
        }
        let pxRGBA64 = u16LE(220) + u16LE(110) + u16LE(40) + u16LE(255)
        let rgba64 = try buildAndDecode(format: "rgba64", width: 2, height: 2, stride: 16, pixels: Array(repeating: pxRGBA64, count: 4).flatMap { $0 })
        XCTAssertEqual(Int(rgba64.r), 220, accuracy: 2)
        XCTAssertEqual(Int(rgba64.g), 110, accuracy: 2)
        XCTAssertEqual(Int(rgba64.b), 40, accuracy: 2)

        let pxBGRA64 = u16LE(40) + u16LE(110) + u16LE(220) + u16LE(255)
        let bgra64 = try buildAndDecode(format: "bgra64le", width: 2, height: 2, stride: 16, pixels: Array(repeating: pxBGRA64, count: 4).flatMap { $0 })
        XCTAssertEqual(Int(bgra64.r), 220, accuracy: 2)
        XCTAssertEqual(Int(bgra64.g), 110, accuracy: 2)
        XCTAssertEqual(Int(bgra64.b), 40, accuracy: 2)

        // Tilde expansion in custom screenshot directory
        var prefs = ScreenshotPreferences()
        prefs.customDirectoryPath = "~/Pictures/CustomShots"
        XCTAssertFalse(prefs.resolvedDirectoryURL().path.hasPrefix("~"), "Tilde path must be expanded")
        XCTAssertTrue(prefs.resolvedDirectoryURL().path.hasSuffix("/Pictures/CustomShots"))
    }

    @MainActor
    func testLossless16BitPNGRoundTripColorSpacesRotationAndClipboard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-lossless-rt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. 16-bit PNG 位级无损往返验证（覆盖 PQ / HLG / Display P3 / BT.2020 / BT.709 / sRGB）
        let expectedRGB: [(UInt16, UInt16, UInt16)] = [
            (0x0001, 0x0002, 0x0003),
            (0x1234, 0x5678, 0x9ABC),
            (0x7FFE, 0x7FFF, 0x8000),
            (0xFFFD, 0xFFFE, 0xFFFF)
        ]
        var srcU16: [UInt16] = []
        for (r, g, b) in expectedRGB {
            srcU16.append(contentsOf: [r, g, b, 0xFFFF])
        }
        let rawBytes = srcU16.withUnsafeBytes { Data($0) }
        let spaces: [CFString] = [
            CGColorSpace.itur_2100_PQ,
            CGColorSpace.itur_2100_HLG,
            CGColorSpace.displayP3,
            CGColorSpace.itur_2020,
            CGColorSpace.itur_709,
            CGColorSpace.sRGB
        ]
        var lastPNGURL: URL?
        for cfName in spaces {
            let cs = try XCTUnwrap(CGColorSpace(name: cfName))
            let provider = try XCTUnwrap(CGDataProvider(data: rawBytes as CFData))
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            let cg = try XCTUnwrap(CGImage(
                width: 4, height: 1, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 32,
                space: cs, bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            let url = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "lossless.mkv", timestampSeconds: 3, format: .png)
            try ScreenshotImageHelper.write(cg, to: url, format: .png)
            lastPNGURL = url

            let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            XCTAssertEqual(decoded.bitsPerComponent, 16, "16-bit PNG must preserve 16 bpc for \(cfName)")
            XCTAssertEqual(decoded.colorSpace?.name as String?, cfName as String, "ColorSpace must survive PNG round-trip for \(cfName)")
            let decodedData = try XCTUnwrap(decoded.dataProvider?.data as Data?)
            let isBE = decoded.bitmapInfo.contains(.byteOrder16Big)
            let bpp = decoded.bitsPerPixel / 8
            decodedData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { XCTFail("missing decoded bytes"); return }
                for i in 0..<expectedRGB.count {
                    let px = base.advanced(by: i * bpp).assumingMemoryBound(to: UInt16.self)
                    let r = isBE ? UInt16(bigEndian: px[0]) : UInt16(littleEndian: px[0])
                    let g = isBE ? UInt16(bigEndian: px[1]) : UInt16(littleEndian: px[1])
                    let b = isBE ? UInt16(bigEndian: px[2]) : UInt16(littleEndian: px[2])
                    XCTAssertEqual(r, expectedRGB[i].0, "R mismatch for \(cfName) at \(i)")
                    XCTAssertEqual(g, expectedRGB[i].1, "G mismatch for \(cfName) at \(i)")
                    XCTAssertEqual(b, expectedRGB[i].2, "B mismatch for \(cfName) at \(i)")
                }
            }
        }

        // 2. 无插值像素置换裁剪 + 90° 顺时针旋转验证（2x3 裁剪 2x2 后旋转为 2x2）
        struct MockNode { var value: UInt; var format: Int32 }
        struct MockList { var count: Int32; var values: UnsafeMutablePointer<MockNode>?; var keys: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? }
        struct MockBytes { var data: UnsafeMutablePointer<UInt8>?; var size: Int }
        // 3x2 16-bit image with distinct pixel IDs: row0=[100,200,300], row1=[400,500,600]
        let gridU16: [UInt16] = [
            100, 100, 100, 65535, 200, 200, 200, 65535, 300, 300, 300, 65535,
            400, 400, 400, 65535, 500, 500, 500, 65535, 600, 600, 600, 65535
        ]
        var gridBytes = gridU16.withUnsafeBytes { Array($0) }
        let fmtStr = strdup("rgba64")!
        let kW = strdup("w")!, kH = strdup("h")!, kS = strdup("stride")!, kF = strdup("format")!, kD = strdup("data")!
        defer { for p in [fmtStr, kW, kH, kS, kF, kD] { Darwin.free(p) } }
        let rotatedCG: CGImage? = gridBytes.withUnsafeMutableBufferPointer { buf in
            var ba = MockBytes(data: buf.baseAddress, size: buf.count)
            return withUnsafeMutablePointer(to: &ba) { baPtr in
                var values: [MockNode] = [
                    MockNode(value: 3, format: 4),
                    MockNode(value: 2, format: 4),
                    MockNode(value: 24, format: 4),
                    MockNode(value: UInt(bitPattern: fmtStr), format: 1),
                    MockNode(value: UInt(bitPattern: baPtr), format: 9)
                ]
                var keys: [UnsafeMutablePointer<CChar>?] = [kW, kH, kS, kF, kD]
                return values.withUnsafeMutableBufferPointer { vBuf in
                    keys.withUnsafeMutableBufferPointer { kBuf in
                        var list = MockList(count: 5, values: vBuf.baseAddress, keys: kBuf.baseAddress)
                        return withUnsafeMutablePointer(to: &list) { listPtr in
                            var root = MockNode(value: UInt(bitPattern: listPtr), format: 8)
                            return withUnsafePointer(to: &root) { rootPtr in
                                FrameProbe.makeCGImage(
                                    from: UnsafeRawPointer(rootPtr),
                                    colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ),
                                    rotateDegrees: 90,
                                    cropRect: (x: 1, y: 0, w: 2, h: 2)
                                ).image
                            }
                        }
                    }
                }
            }
        }
        // Crop (x=1,y=0,w=2,h=2) gives [[200,300],[500,600]]; 90° CW gives [[500,200],[600,300]]
        let rImg = try XCTUnwrap(rotatedCG)
        XCTAssertEqual(rImg.width, 2)
        XCTAssertEqual(rImg.height, 2)
        XCTAssertEqual(rImg.bitsPerComponent, 16)
        XCTAssertEqual(rImg.colorSpace?.name as String?, CGColorSpace.itur_2100_PQ as String)
        let rData = try XCTUnwrap(rImg.dataProvider?.data as Data?)
        rData.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            let p00 = base.advanced(by: 0).assumingMemoryBound(to: UInt16.self)[0]
            let p10 = base.advanced(by: 8).assumingMemoryBound(to: UInt16.self)[0]
            let p01 = base.advanced(by: rImg.bytesPerRow).assumingMemoryBound(to: UInt16.self)[0]
            let p11 = base.advanced(by: rImg.bytesPerRow + 8).assumingMemoryBound(to: UInt16.self)[0]
            XCTAssertEqual([p00, p10, p01, p11], [500, 200, 600, 300])
        }

        // 3. MPV 色彩空间映射边界验证（防 HDR 色调映射误标）
        XCTAssertEqual(
            ScreenshotImageHelper.resolveMPVColorSpace(primaries: "bt.2020", gamma: "pq", colormatrix: "bt.2020-ncl", usedSoftwareCapture: true).name as String?,
            CGColorSpace.itur_2100_PQ as String
        )
        XCTAssertEqual(
            ScreenshotImageHelper.resolveMPVColorSpace(primaries: "bt.2020", gamma: "hlg", colormatrix: "bt.2020-ncl", usedSoftwareCapture: true).name as String?,
            CGColorSpace.itur_2100_HLG as String
        )
        XCTAssertEqual(
            ScreenshotImageHelper.resolveMPVColorSpace(primaries: "display-p3", gamma: "srgb", colormatrix: "bt.709", usedSoftwareCapture: true).name as String?,
            CGColorSpace.displayP3 as String
        )
        XCTAssertEqual(
            ScreenshotImageHelper.resolveMPVColorSpace(primaries: "bt.2020", gamma: "pq", colormatrix: "dolbyvision", usedSoftwareCapture: false).name as String?,
            CGColorSpace.sRGB as String
        )
        XCTAssertEqual(
            ScreenshotImageHelper.resolveMPVColorSpace(primaries: "bt.2020", gamma: "pq", colormatrix: "bt.2020-ncl", usedSoftwareCapture: true, flag: "window").name as String?,
            CGColorSpace.sRGB as String
        )

        #if os(macOS)
        // 4. macOS 剪贴板零重编码验证：写入的 .png 字节与磁盘无损 PNG 文件逐字节一致
        if let pngURL = lastPNGURL {
            let expectedFileBytes = try Data(contentsOf: pngURL)
            XCTAssertTrue(ScreenshotImageHelper.copyFileToClipboard(pngURL))
            let pbBytes = NSPasteboard.general.data(forType: .png)
            XCTAssertEqual(pbBytes, expectedFileBytes, "Clipboard must hold exact raw lossless PNG bytes without re-encoding")
        }
        #endif
    }

    @MainActor
    func testReal10BitHDR10PQCapturePreservesHighBitDepthAndPQColorSpaceOnBothBackends() async throws {
        let hdrURL = try await Self.generateSynthetic10BitHDR10PQHEVC(durationSeconds: 1)
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-hdr10-lossless-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: hdrURL)
            try? FileManager.default.removeItem(at: outDir)
        }

        func inspectDecodedPNG(_ url: URL) throws -> (bpc: Int, csName: String?, unique16: Int, midSample: UInt16) {
            let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            let data = try XCTUnwrap(img.dataProvider?.data as Data?)
            let isBE = img.bitmapInfo.contains(.byteOrder16Big)
            let bpp = img.bitsPerPixel / 8
            var unique16 = Set<UInt16>()
            var midSample: UInt16 = 0
            let y = img.height / 2
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for x in 0..<img.width {
                    let px = base.advanced(by: y * img.bytesPerRow + x * bpp).assumingMemoryBound(to: UInt16.self)
                    let r = isBE ? UInt16(bigEndian: px[0]) : UInt16(littleEndian: px[0])
                    unique16.insert(r)
                    if x == img.width / 2 { midSample = r }
                }
            }
            return (img.bitsPerComponent, img.colorSpace?.name as String?, unique16.count, midSample)
        }

        // 1. AVPlayer 10-bit PQ HDR 无损截屏（经 AVAssetReader 16-bit 原色域管线）
        let avController = PlayerSessionController(mpvBackend: MPVBackend(driver: UnlinkedLGPLMPVDriver()), avBackend: AVBackend())
        try await avController.load(url: hdrURL, startPosition: 0.2, autoPlay: false)
        let avRes = try await avController.captureScreenshot(includeSubtitles: false, format: .png, directory: outDir, copyToClipboard: false)
        XCTAssertEqual(avRes.bitsPerComponent, 16)
        XCTAssertEqual(avRes.colorSpaceName, CGColorSpace.itur_2100_PQ as String)
        let avCheck = try inspectDecodedPNG(avRes.fileURL)
        XCTAssertEqual(avCheck.bpc, 16, "AVPlayer HDR10 screenshot must be 16-bit PNG")
        XCTAssertEqual(avCheck.csName, CGColorSpace.itur_2100_PQ as String, "AVPlayer HDR10 screenshot must embed ITU-R 2100 PQ color space")
        XCTAssertGreaterThan(avCheck.unique16, 180, "AVPlayer must preserve >8-bit 10-bit gradient steps (got \(avCheck.unique16))")
        XCTAssertGreaterThan(avCheck.midSample, 35000, "AVPlayer HDR10 mid-ramp must stay un-tone-mapped PQ (got \(avCheck.midSample))")
        avController.stop()

        // 2. DynamicLibMPVDriver 10-bit PQ HDR 无损截屏（经 screenshot-sw=yes + rgba64 原色域管线）
        let dylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("../../.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let altDylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let explicitPaths = [dylibURL.path, altDylibURL.path].filter { FileManager.default.fileExists(atPath: $0) }
        let dynDriver = DynamicLibMPVDriver(candidatePaths: explicitPaths.isEmpty ? nil : explicitPaths)
        if dynDriver.isDynamicLibraryAvailable {
            let layer = PlaybackMetalLayer()
            layer.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
            layer.drawableSize = CGSize(width: 320, height: 180)
            dynDriver.attachMetalLayer(layer)
            let mpvController = PlayerSessionController(mpvBackend: MPVBackend(driver: dynDriver), avBackend: AVBackend())
            try await mpvController.load(
                url: hdrURL,
                startPosition: 0.2,
                hints: MediaRoutingHints(containerExtension: "mkv", preferNativeDolbyMode: false),
                autoPlay: true
            )
            try await Task.sleep(for: .milliseconds(350))
            mpvController.pause()
            let mpvRes = try await mpvController.captureScreenshot(includeSubtitles: false, format: .png, directory: outDir, copyToClipboard: false)
            XCTAssertEqual(mpvRes.bitsPerComponent, 16)
            XCTAssertEqual(mpvRes.colorSpaceName, CGColorSpace.itur_2100_PQ as String)
            let mpvCheck = try inspectDecodedPNG(mpvRes.fileURL)
            XCTAssertEqual(mpvCheck.bpc, 16, "MPV HDR10 screenshot must be 16-bit PNG")
            XCTAssertEqual(mpvCheck.csName, CGColorSpace.itur_2100_PQ as String, "MPV HDR10 screenshot must embed ITU-R 2100 PQ color space")
            XCTAssertGreaterThan(mpvCheck.unique16, 180, "MPV must preserve >8-bit 10-bit gradient steps (got \(mpvCheck.unique16))")
            XCTAssertGreaterThan(mpvCheck.midSample, 35000, "MPV HDR10 mid-ramp must stay un-tone-mapped PQ (got \(mpvCheck.midSample))")
            mpvController.stop()
        }
    }

    private static func generateSynthetic10BitHDR10PQHEVC(durationSeconds: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-test-hdr10-pq-\(UUID().uuidString).mp4")
        let width = 320
        let height = 180
        let fps: Int32 = 15

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ],
            AVVideoCompressionPropertiesKey: [
                kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_HEVC_Main10_AutoLevel,
                AVVideoAverageBitRateKey: 8_000_000
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int(fps) * max(1, durationSeconds)
        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &pixelBuffer)
            if let pb = pixelBuffer {
                CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
                CVPixelBufferLockBaseAddress(pb, [])
                // Plane 0 (Y): 10-bit MSB-aligned in UInt16 (value << 6). Smooth 10-bit ramp 500..819 across 320px!
                if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                    for y in 0..<height {
                        let rowPtr = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt16.self)
                        for x in 0..<width {
                            let y10 = UInt16(500 + x)
                            rowPtr[x] = y10 << 6
                        }
                    }
                }
                // Plane 1 (CbCr): neutral 512 << 6
                if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                    let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
                    let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
                    let neutral = UInt16(512) << 6
                    for y in 0..<uvH {
                        let rowPtr = uvBase.advanced(by: y * uvStride).assumingMemoryBound(to: UInt16.self)
                        for x in 0..<(uvW * 2) {
                            rowPtr[x] = neutral
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frameIdx), timescale: fps))
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? PlayerError.loadFailed("Failed to synthesize 10-bit HDR10 PQ HEVC")
        }
        return url
    }

    private static func generateSynthetic10BitHEVC(durationSeconds: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-test-10bit-\(UUID().uuidString).mp4")
        let width = 320
        let height = 180
        let fps: Int32 = 15

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_HEVC_Main10_AutoLevel
            ]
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
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int(fps) * max(1, durationSeconds)
        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
            if let pb = pixelBuffer {
                CVPixelBufferLockBaseAddress(pb, [])
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    memset(base, Int32((frameIdx * 11 + 80) % 255), CVPixelBufferGetBytesPerRow(pb) * height)
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frameIdx), timescale: fps))
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? PlayerError.loadFailed("Failed to synthesize 10-bit HEVC")
        }
        return url
    }

    /// 现场使用 AVAssetWriter 生成合法的本地 H.264 MP4，验证真实 AVFoundation 本地播放管线。
    static func generateSyntheticMP4(durationSeconds: Int) async throws -> URL {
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

    @MainActor
    func testNativeDolbyModeToggleControlsMP4Routing() {
        let mp4Native = MediaRoutingHints(containerExtension: "mp4", preferNativeDolbyMode: true)
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: mp4Native, mpvAvailable: true), .avPlayer)

        let mp4MPV = MediaRoutingHints(containerExtension: "mp4", preferNativeDolbyMode: false)
        XCTAssertEqual(PlayerSessionController.recommendedBackend(for: mp4MPV, mpvAvailable: true), .mpv)
    }

    func testPlaybackTuningAudioBoostGraphAndCodablePersistence() throws {
        var tuning = PlaybackTuning()
        tuning.audioBoostPercent = 200
        tuning.compression = true
        tuning.deinterlace = "yes"
        tuning.subtitlePos = 92
        tuning.subtitleBold = true

        XCTAssertTrue(tuning.audioGraph.contains("volume=2.00"))
        XCTAssertTrue(tuning.audioGraph.contains("acompressor"))
        XCTAssertTrue(tuning.audioGraph.contains("alimiter"))

        let encoded = try JSONEncoder().encode(tuning)
        let decoded = try JSONDecoder().decode(PlaybackTuning.self, from: encoded)
        XCTAssertEqual(decoded.audioBoostPercent, 200)
        XCTAssertTrue(decoded.compression)
        XCTAssertEqual(decoded.deinterlace, "yes")
        XCTAssertEqual(decoded.subtitlePos, 92)
        XCTAssertTrue(decoded.subtitleBold)
    }

    @MainActor
    func testChapterSegmentDetectionAndRichTrackFormatting() {
        let chapters = [
            MediaChapter(id: 0, title: "Prologue", startTime: 0, endTime: 45),
            MediaChapter(id: 1, title: "OP", startTime: 45, endTime: 135),
            MediaChapter(id: 2, title: "Main Part", startTime: 135, endTime: 1260),
            MediaChapter(id: 3, title: "Ending Credits", startTime: 1260, endTime: 1380)
        ]
        let segments = PlayerSessionController.detectSegments(from: chapters, duration: 1380)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments.first(where: { $0.kind == .intro })?.startTime, 45)
        XCTAssertEqual(segments.first(where: { $0.kind == .intro })?.endTime, 135)
        XCTAssertEqual(segments.first(where: { $0.kind == .outro })?.startTime, 1260)

        let audio = MediaTrack(
            id: 1,
            kind: .audio,
            title: "Original",
            language: "jpn",
            codec: "truehd",
            channels: 6,
            channelLayout: "5.1",
            isDefault: true,
            isSelected: false
        )
        let audioLabel = MediaTrackFormatter.displayTitle(for: audio)
        XCTAssertTrue(audioLabel.contains("TrueHD"))
        XCTAssertTrue(audioLabel.contains("5.1"))

        let sub = MediaTrack(
            id: 2,
            kind: .subtitle,
            title: "Simplified",
            language: "zh",
            codec: "ass",
            isDefault: false,
            isSelected: false,
            isForced: true,
            isHearingImpaired: true,
            isExternal: true
        )
        let subLabel = MediaTrackFormatter.displayTitle(for: sub)
        XCTAssertTrue(subLabel.contains("ASS"))
        XCTAssertTrue(subLabel.contains("Forced") || subLabel.contains("强制"))
        XCTAssertTrue(subLabel.contains("SDH"))
    }

    func testPlaybackTuningSubtitleBorderStyleSwitchesForBackgroundBox() {
        var tuning = PlaybackTuning()
        tuning.subtitleBackOpacity = 0
        XCTAssertEqual(
            tuning.properties.first(where: { $0.0 == "sub-border-style" })?.1,
            "outline-and-shadow"
        )

        tuning.subtitleBackOpacity = 60
        XCTAssertEqual(
            tuning.properties.first(where: { $0.0 == "sub-border-style" })?.1,
            "background-box"
        )
    }

    @MainActor
    func testDetectSegmentsRejectsOutroWhenDurationUnknownAndClampsEnd() {
        let chapters = [
            MediaChapter(id: 0, title: "Intro", startTime: 30, endTime: 120),
            MediaChapter(id: 1, title: "Ending Credits", startTime: 1200, endTime: 1500)
        ]
        // Unknown duration must not emit an outro segment (prevents false immediate UpNext)
        let unknownDuration = PlayerSessionController.detectSegments(from: chapters, duration: 0)
        XCTAssertNil(unknownDuration.first(where: { $0.kind == .outro }))

        // Known duration emits outro with end clamped to duration
        let knownDuration = PlayerSessionController.detectSegments(from: chapters, duration: 1300)
        let outro = knownDuration.first(where: { $0.kind == .outro })
        XCTAssertEqual(outro?.startTime, 1200)
        XCTAssertEqual(outro?.endTime, 1300)
    }

    @MainActor
    func testPreviousChapterSeeksToZeroBeforeFirstChapterAndPlayFromEndedRestarts() async throws {
        let driver = MockMPVDriver()
        driver.stubbedChapters = [
            MediaChapter(id: 0, title: "Opening", startTime: 30, endTime: 120),
            MediaChapter(id: 1, title: "Act 1", startTime: 120, endTime: 600)
        ]
        let mpv = MPVBackend(driver: driver)
        let controller = PlayerSessionController(mpvBackend: mpv, avBackend: AVBackend())

        try await controller.load(
            url: URL(fileURLWithPath: "/tmp/audit-chapters.mkv"),
            startPosition: 10,
            autoPlay: true
        )
        XCTAssertEqual(controller.chapters.count, 2)
        // Before chapter 0 (currentTime == 10 < 30): previousChapter() seeks back to 0
        let prev = controller.previousChapter()
        XCTAssertNil(prev)
        XCTAssertEqual(driver.lastSeek?.0 ?? -1, 0, accuracy: 0.001)

        // Simulate reaching .ended then pressing play -> must seek back to 0 before resuming
        driver.stubbedCurrentTime = 180
        driver.stubbedDuration = 180
        driver.stubbedTerminalState = .ended
        mpv.refreshClockFromDriver()
        XCTAssertEqual(mpv.state, .ended)

        driver.stubbedTerminalState = .active
        driver.lastSeek = nil
        mpv.play()
        XCTAssertEqual(driver.lastSeek?.0 ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(mpv.state, .playing)
    }

    @MainActor
    func testPauseDoesNotOverwriteIdleEndedOrFailedState() async throws {
        let driver = MockMPVDriver()
        let mpv = MPVBackend(driver: driver)
        XCTAssertEqual(mpv.state, .idle)
        mpv.pause()
        XCTAssertEqual(mpv.state, .idle, "MPVBackend.pause() must not transition .idle to .paused")

        try await mpv.load(url: URL(fileURLWithPath: "/tmp/audit-pause-guard.mkv"), startPosition: 0)
        driver.stubbedCurrentTime = 100
        driver.stubbedDuration = 100
        driver.stubbedTerminalState = .ended
        mpv.refreshClockFromDriver()
        XCTAssertEqual(mpv.state, .ended)
        mpv.pause()
        XCTAssertEqual(mpv.state, .ended, "MPVBackend.pause() must not overwrite .ended")

        driver.stubbedTerminalState = .failed("decode error")
        mpv.refreshClockFromDriver()
        if case .failed = mpv.state {} else { XCTFail("Expected .failed state") }
        mpv.pause()
        if case .failed = mpv.state {} else { XCTFail("MPVBackend.pause() must not overwrite .failed") }

        let av = AVBackend()
        XCTAssertEqual(av.state, .idle)
        av.pause()
        XCTAssertEqual(av.state, .idle, "AVBackend.pause() must not transition .idle to .paused")
    }

    func testPlaybackTuning10BandEQLegacyMigrationGeometryColorEQAndCustomFilters() throws {
        // 1. Legacy 3-band JSON migrates cleanly into 10-band eqBands
        let legacyJSON = #"{"bass":4,"mid":-2,"treble":6,"subtitleSize":120}"#
        let migrated = try JSONDecoder().decode(PlaybackTuning.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(migrated.eqBands.count, 10)
        XCTAssertEqual(migrated.eqBands[2], 4)
        XCTAssertEqual(migrated.eqBands[5], -2)
        XCTAssertEqual(migrated.eqBands[8], 6)
        XCTAssertEqual(migrated.subtitleSize, 120)

        // 2. Video geometry, 5-axis color EQ, 10-band audio EQ presets & custom filters
        var tuning = PlaybackTuning()
        tuning.videoRotation = 90
        tuning.flipHorizontal = true
        tuning.flipVertical = true
        tuning.videoCrop = .ratio235
        tuning.videoZoom = 0.5
        tuning.brightness = 15
        tuning.contrast = -10
        tuning.saturation = 20
        tuning.gamma = 5
        tuning.hue = -12
        tuning.applyEQPreset(.vocal)
        tuning.subtitleFontFamily = "PingFang SC"
        tuning.subtitleEncoding = .gb18030
        tuning.subtitleMarginY = 48
        tuning.secondarySubtitleDelay = -0.4
        tuning.customVideoFilters = [
            CustomFilterRule(name: "Grain", expression: "lavfi=[noise=alls=4]", enabled: true),
            CustomFilterRule(name: "Injected", expression: "lavfi=[bad];rm -rf /", enabled: true)
        ]
        tuning.customAudioFilters = [
            CustomFilterRule(name: "Voice", expression: "lavfi=[highpass=f=120]", enabled: true)
        ]

        let props = Dictionary(uniqueKeysWithValues: tuning.resolvedProperties(videoWidth: 1920, videoHeight: 1080))
        XCTAssertEqual(props["video-rotate"], "90")
        XCTAssertEqual(props["video-crop"], "1920x816+0+132")
        XCTAssertEqual(props["brightness"], "15")
        XCTAssertEqual(props["contrast"], "-10")
        XCTAssertEqual(props["saturation"], "20")
        XCTAssertEqual(props["gamma"], "5")
        XCTAssertEqual(props["hue"], "-12")
        XCTAssertEqual(props["sub-font"], "PingFang SC")
        XCTAssertEqual(props["sub-codepage"], "gb18030")
        XCTAssertEqual(props["sub-margin-y"], "48")
        XCTAssertEqual(props["secondary-sub-delay"], "-0.400")
        XCTAssertTrue(tuning.videoFilterGraph.contains("hflip"))
        XCTAssertTrue(tuning.videoFilterGraph.contains("vflip"))
        XCTAssertTrue(tuning.videoFilterGraph.contains("noise=alls=4"))
        XCTAssertFalse(tuning.videoFilterGraph.contains("rm -rf"), "Unsafe custom filter must be rejected")
        XCTAssertTrue(tuning.audioGraph.contains("equalizer=f=1000"))
        XCTAssertTrue(tuning.audioGraph.contains("highpass=f=120"))
        XCTAssertFalse(VideoCropPreset.isValidCustomCrop("16:9;evil"))
        XCTAssertTrue(VideoCropPreset.isValidCustomCrop("1920x800+0+140"))
    }

    @MainActor
    func testABLoopCycleSwapAndLoopModePersistence() {
        let suite = "Orbiray.LoopTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = PlayerSessionController()
        XCTAssertNil(controller.abLoopA)
        XCTAssertNil(controller.abLoopB)

        controller.setABLoopA(30)
        XCTAssertEqual(controller.abLoopA, 30)
        XCTAssertNil(controller.abLoopB)

        // Setting B before A automatically swaps A and B
        controller.setABLoopB(10)
        XCTAssertEqual(controller.abLoopA, 10)
        XCTAssertEqual(controller.abLoopB, 30)

        controller.clearABLoop()
        XCTAssertNil(controller.abLoopA)
        XCTAssertNil(controller.abLoopB)

        PlaybackLoopMode.shuffle.save(defaults: defaults)
        XCTAssertEqual(PlaybackLoopMode.load(defaults: defaults), .shuffle)
        XCTAssertEqual(PlaybackLoopMode.none.next, .single)
        XCTAssertEqual(PlaybackLoopMode.shuffle.next, .none)
    }

    func testMPVConfParserAndGLSLShaderStore() throws {
        let conf = """
        # Comment line
        deband-iterations=2 # inline comment
        --dither-depth="auto"
        no-osc
        scale-antiring=0.6
        vo=gpu
        script=/tmp/evil.lua
        [profile.mkv]
        """
        let parsed = MPVConfParser.parse(conf)
        let dict = Dictionary(uniqueKeysWithValues: parsed.options.map { ($0.key, $0.value) })
        XCTAssertEqual(dict["deband-iterations"], "2")
        XCTAssertEqual(dict["dither-depth"], "auto")
        XCTAssertEqual(dict["osc"], "no")
        XCTAssertEqual(dict["scale-antiring"], "0.6")
        XCTAssertNil(dict["vo"], "Managed option 'vo' must be blocked")
        XCTAssertNil(dict["script"], "Unsafe option 'script' must be blocked")
        XCTAssertGreaterThanOrEqual(parsed.warnings.count, 3)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-shader-test-\(UUID().uuidString)")
        let srcShader = dir.appendingPathComponent("Anime4K_Upscale.glsl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("//!HOOK MAIN\nvec4 hook() { return MAIN_tex(MAIN_pos); }\n".utf8).write(to: srcShader)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "Orbiray.ShaderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let expectation = expectation(description: "shader store")
        Task { @MainActor in
            let store = MPVAdvancedConfigStore(defaults: defaults, storageDirectory: dir.appendingPathComponent("installed"))
            let entry = try store.importShader(from: srcShader)
            XCTAssertTrue(store.mpvGLSLShadersProperty.contains(entry.filePath))
            store.toggleShader(id: entry.id)
            XCTAssertTrue(store.mpvGLSLShadersProperty.isEmpty)
            store.removeShader(id: entry.id)
            XCTAssertTrue(store.shaders.isEmpty)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    @MainActor
    func testKeyBindingStorePresetsConflictAndExport() {
        let suite = "Orbiray.KeyBindTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = KeyBindingStore(defaults: defaults)
        store.applyPreset(.iina)
        XCTAssertEqual(store.activePreset, .iina)
        let cmdS = KeyChord(keyCode: 1, keyLabel: "S", command: true)
        XCTAssertEqual(store.match(chord: cmdS)?.action, .screenshot)

        store.applyPreset(.vlc)
        XCTAssertEqual(store.match(chord: KeyChord(keyCode: 11, keyLabel: "B"))?.action, .cycleAudio)

        // Custom command replaces conflicting chord cleanly and exports valid mpv input.conf lowercase syntax
        let custom = KeyBindingEntry(chord: cmdS, action: .customMPVCommand, customCommand: "cycle deband")
        store.upsert(custom)
        XCTAssertEqual(store.match(chord: cmdS)?.customCommand, "cycle deband")
        XCTAssertTrue(store.exportInputConf().contains("Meta+s cycle deband"))

        // Shift+3 ("#" on US keyboard) must still match mpv preset Shift+3 ("3") by physical keyCode
        store.applyPreset(.mpv)
        let shifted3 = KeyChord(keyCode: 20, keyLabel: "#", shift: true)
        XCTAssertEqual(store.match(chord: shifted3)?.action, .cycleAudio)

        // Unassigned custom commands must not collide with F8 or delete each other
        let u1 = KeyBindingEntry(chord: KeyChord(keyCode: KeyChord.unassignedKeyCode, keyLabel: "Unassigned"), action: .customMPVCommand, customCommand: "add contrast 5")
        let u2 = KeyBindingEntry(chord: KeyChord(keyCode: KeyChord.unassignedKeyCode, keyLabel: "Unassigned"), action: .customMPVCommand, customCommand: "add brightness 5")
        store.upsert(u1)
        store.upsert(u2)
        XCTAssertTrue(store.bindings.contains(where: { $0.id == u1.id }))
        XCTAssertTrue(store.bindings.contains(where: { $0.id == u2.id }))
        XCTAssertNil(store.match(chord: KeyChord(keyCode: 100, keyLabel: "F8")))
    }

    @MainActor
    func testM3UPlaylistCodecAndEditableQueueOperations() {
        let baseDir = URL(fileURLWithPath: "/Users/test/Movies", isDirectory: true)
        let m3u = """
        #EXTM3U
        #EXTINF:125,Episode One
        ep01.mkv
        #EXTINF:-1,Live Stream
        https://stream.example.com/live.m3u8
        """
        let parsed = M3UPlaylistCodec.parse(m3u, relativeTo: baseDir)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].title, "Episode One")
        XCTAssertEqual(parsed[0].durationHint, 125)
        XCTAssertEqual(parsed[0].url?.path, "/Users/test/Movies/ep01.mkv")
        XCTAssertEqual(parsed[1].urlString, "https://stream.example.com/live.m3u8")

        let serialized = M3UPlaylistCodec.serialize(parsed)
        let reparsed = M3UPlaylistCodec.parse(serialized)
        XCTAssertEqual(reparsed.map(\.urlString), parsed.map(\.urlString))

        let queue = EditablePlaylistQueue(items: parsed, currentIndex: 1)
        XCTAssertNil(queue.nextIndex(for: .none))
        XCTAssertEqual(queue.nextIndex(for: .playlist), 0, "Playlist loop wraps to index 0")
        XCTAssertEqual(queue.nextIndex(for: .single), 1)
        XCTAssertEqual(queue.nextIndex(for: .shuffle), 0, "Shuffle avoids immediate repeat")
        queue.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(queue.currentIndex, 0, "Moving active item preserves currentIndex tracking")
    }

    func testNetworkStreamResolverDeepLinkAndYTDLPJSONParsing() {
        XCTAssertNotNil(NetworkStreamResolver.validatedURL(from: "https://example.com/video.m3u8"))
        XCTAssertNotNil(NetworkStreamResolver.validatedURL(from: "rtsp://cam.local:554/live"))
        XCTAssertNil(NetworkStreamResolver.validatedURL(from: "javascript:alert(1)"))
        XCTAssertNil(NetworkStreamResolver.validatedURL(from: "file:///etc/passwd"))

        let deep = OrbirayDeepLink.parse(URL(string: "orbiray://open?url=https%3A%2F%2Fexample.com%2Fv.mp4&start=42.5&music=1&new-window=1&title=Demo")!)
        XCTAssertEqual(deep?.targetURL.absoluteString, "https://example.com/v.mp4")
        XCTAssertEqual(deep?.startSeconds, 42.5)
        XCTAssertEqual(deep?.musicMode, true)
        XCTAssertEqual(deep?.newWindow, true)
        XCTAssertEqual(deep?.title, "Demo")

        let ytdlpJSON = """
        {
          "title": "Sample Web Video",
          "http_headers": {"User-Agent": "OrbirayTest"},
          "formats": [
            {"format_id": "18", "url": "https://cdn.example/360.mp4", "ext": "mp4", "height": 360, "vcodec": "avc1", "acodec": "mp4a"},
            {"format_id": "22", "url": "https://cdn.example/720.mp4", "ext": "mp4", "height": 720, "vcodec": "avc1", "acodec": "mp4a"}
          ],
          "subtitles": {
            "zh-Hans": [{"ext": "vtt", "url": "https://cdn.example/zh.vtt", "name": "Chinese"}]
          }
        }
        """
        let resolved = NetworkStreamResolver.parseYTDLPJSON(Data(ytdlpJSON.utf8), originalURL: URL(string: "https://video.example/watch?v=1")!)
        XCTAssertEqual(resolved?.title, "Sample Web Video")
        XCTAssertEqual(resolved?.qualities.first?.height, 720, "Highest resolution should sort first")
        XCTAssertEqual(resolved?.qualities.first?.headers["User-Agent"], "OrbirayTest")
        XCTAssertEqual(resolved?.subtitleURLs.count, 1)
    }

    @MainActor
    func testBookmarksHistoryAndJavaScriptCorePluginEngine() async throws {
        let suite = "Orbiray.PluginTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let pluginDir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-plugins-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: pluginDir)
        }

        // Bookmarks sorted by timestamp
        let bStore = PlaybackBookmarkStore(defaults: defaults)
        let b2 = bStore.add(mediaKey: "movie-1", timestamp: 300, label: "Climax")
        _ = bStore.add(mediaKey: "movie-1", timestamp: 45, label: "Intro")
        XCTAssertEqual(bStore.bookmarks(for: "movie-1").map(\.timestamp), [45, 300])
        bStore.rename(id: b2.id, to: "Finale")
        XCTAssertEqual(bStore.bookmarks(for: "movie-1").last?.label, "Finale")

        // History filters localhost loopback proxy URLs and deduplicates
        let hStore = PlaybackHistoryStore(defaults: defaults)
        hStore.record(url: URL(string: "http://127.0.0.1:9999/token/a.mkv")!, title: "Proxy")
        XCTAssertTrue(hStore.items.isEmpty, "Ephemeral loopback proxy URLs must not pollute Open Recent")
        hStore.record(url: URL(fileURLWithPath: "/tmp/film.mkv"), title: "Film")
        hStore.record(url: URL(fileURLWithPath: "/tmp/film.mkv"), title: "Film Updated")
        XCTAssertEqual(hStore.items.count, 1)
        XCTAssertEqual(hStore.items[0].title, "Film Updated")

        // Real JavaScriptCore plugin execution
        let manager = OrbirayPluginManager(defaults: defaults, pluginsDirectory: pluginDir)
        let sample = try manager.createSamplePlugin()
        XCTAssertEqual(sample.manifest.id, "orbiray-sample-helper")

        let controller = PlayerSessionController()
        var capturedOSD: [String] = []
        manager.attach(controller: controller) { msg in
            capturedOSD.append(msg)
        }
        XCTAssertEqual(manager.menuActions.count, 2)
        let speedAction = try XCTUnwrap(manager.menuActions.first(where: { $0.title.contains("1.25x") }))
        manager.invokeMenuAction(id: speedAction.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.playbackRate, 1.25, accuracy: 0.01)
        XCTAssertTrue(capturedOSD.contains(where: { $0.contains("1.25x") }))

        manager.dispatchEvent("file-loaded", payload: ["url": "file:///tmp/demo.mkv"])
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(manager.logs.contains(where: { $0.contains("file:///tmp/demo.mkv") }))
        manager.detach(controller: controller)
    }

    func testScreenshotImageEncodingWritesValidPNGAndJPEG() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-shot-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
        let img = ctx.makeImage()!

        let pngURL = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "Test.Movie.mkv", timestampSeconds: 125, format: .png)
        try ScreenshotImageHelper.write(img, to: pngURL, format: .png)
        let pngBytes = try Data(contentsOf: pngURL)
        XCTAssertTrue(pngBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]), "PNG magic header expected")

        let jpgURL = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "Test.Movie.mkv", timestampSeconds: 125, format: .jpg)
        try ScreenshotImageHelper.write(img, to: jpgURL, format: .jpg)
        let jpgBytes = try Data(contentsOf: jpgURL)
        XCTAssertTrue(jpgBytes.starts(with: [0xFF, 0xD8, 0xFF]), "JPEG magic header expected")

        // Degenerate mediaName & huge timestamp must never crash or leak CWD / create dotfiles
        let safeEmpty = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "", timestampSeconds: 1e30, format: .png)
        XCTAssertTrue(safeEmpty.lastPathComponent.hasPrefix("Orbiray_"))
        let safeDot = try ScreenshotImageHelper.makeDestinationURL(in: dir, mediaName: "..hidden.mkv", timestampSeconds: .infinity, format: .png)
        XCTAssertFalse(safeDot.lastPathComponent.hasPrefix("."))
    }

    @MainActor
    func testAuditP0P1RegressionsSecurityFiltersM3UDeepLinkAndMultiWindowPlugins() async throws {
        // 1. MPVConfParser blocks list suffixes, options/ prefix, use-filedir-conf, and skips [profile] blocks
        let hostileConf = """
        deband=yes
        scripts-append=/tmp/evil.lua
        options/script=/tmp/evil2.lua
        use-filedir-conf=yes
        log-file=/tmp/out.log
        osd-msg1="hello \\"world\\""
        [extension.gif]
        loop-file=inf
        [default]
        sharpen=0.2
        """
        let parsed = MPVConfParser.parse(hostileConf)
        let optMap = Dictionary(uniqueKeysWithValues: parsed.options.map { ($0.key, $0.value) })
        XCTAssertEqual(optMap["deband"], "yes")
        XCTAssertEqual(optMap["osd-msg1"], #"hello "world""#)
        XCTAssertEqual(optMap["sharpen"], "0.2")
        XCTAssertNil(optMap["scripts-append"])
        XCTAssertNil(optMap["options/script"])
        XCTAssertNil(optMap["use-filedir-conf"])
        XCTAssertNil(optMap["log-file"])
        XCTAssertNil(optMap["loop-file"], "Options inside [extension.gif] must be skipped until [default]")

        // 2. M3U BOM, #EXTINF attributes with quoted commas, CRLF injection, path traversal & shuffle history
        let baseDir = URL(fileURLWithPath: "/tmp/orbiray-m3u-base", isDirectory: true)
        let m3uText = "\u{FEFF}#EXTM3U\r\n#EXTINF:180 tvg-id=\"1\" group-title=\"News, HD\",BBC News\r\nhttps://cdn.example/live.m3u8\r\n#EXTINF:-1,\r\n../../../../etc/passwd\r\nvideo.mkv\r\n"
        let parsedM3U = M3UPlaylistCodec.parse(m3uText, relativeTo: baseDir)
        XCTAssertEqual(parsedM3U.count, 2, "BOM #EXTM3U and ../../../ traversal must not become entries")
        XCTAssertEqual(parsedM3U[0].title, "BBC News")
        XCTAssertEqual(parsedM3U[0].durationHint, 180)
        XCTAssertEqual(parsedM3U[1].title, "video")
        let serialized = M3UPlaylistCodec.serialize([PlaylistQueueItem(url: URL(string: "https://example.com/a.mp4")!, title: "Line1\rInjected")])
        XCTAssertEqual(M3UPlaylistCodec.parse(serialized).count, 1, "CR in title must not inject extra playlist item")

        // 3. OrbirayDeepLink & yt-dlp JSON validation
        XCTAssertNil(OrbirayDeepLink.parse(URL(string: "orbiray://open?url=https://")!))
        let infLink = try XCTUnwrap(OrbirayDeepLink.parse(URL(string: "orbiray://open?url=https://example.com/v.mp4&start=inf")!))
        XCTAssertEqual(infLink.startSeconds, 0)
        let ytdlpVideoOnlyM3U8 = """
        {
          "title": "HLS Split Test",
          "formats": [
            {"format_id": "v1080", "url": "https://cdn.example/v1080.m3u8", "protocol": "m3u8_native", "height": 1080, "vcodec": "avc1", "acodec": "none"},
            {"format_id": "mux720", "url": "https://cdn.example/mux720.mp4", "protocol": "https", "height": 720, "vcodec": "avc1", "acodec": "mp4a"},
            {"format_id": "badfile", "url": "file:///etc/passwd", "height": 2160, "vcodec": "avc1", "acodec": "mp4a"}
          ]
        }
        """
        let resolvedYTDLP = try XCTUnwrap(NetworkStreamResolver.parseYTDLPJSON(Data(ytdlpVideoOnlyM3U8.utf8), originalURL: URL(string: "https://example.com/w")!))
        XCTAssertEqual(resolvedYTDLP.qualities.map(\.id), ["mux720"], "Must reject video-only m3u8 and non-HTTP schemes")

        // 4. History skips plaintext credentials & IPv6 loopback; bookmark handles huge timestamp
        let suite = "Orbiray.AuditRegTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hStore = PlaybackHistoryStore(defaults: defaults)
        hStore.record(url: URL(string: "https://user:secret@nas.local/movie.mkv")!, title: "Secret")
        hStore.record(url: URL(string: "http://[::1]:8080/proxy.mkv")!, title: "IPv6")
        XCTAssertTrue(hStore.items.isEmpty)
        let bStore = PlaybackBookmarkStore(defaults: defaults)
        _ = bStore.add(mediaKey: "k", timestamp: 1e30)
        XCTAssertEqual(bStore.bookmarks(for: "k").count, 1)

        // 5. PluginManager: numeric args in orbiray.mpv.command don't crash, traversal rejected, multi-window detach preserves other window
        let pDir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-plug-reg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pDir) }
        let badPluginDir = pDir.appendingPathComponent("trav", isDirectory: true)
        try FileManager.default.createDirectory(at: badPluginDir, withIntermediateDirectories: true)
        try Data(#"{"id":"trav","name":"Trav","version":"1","author":"","description":"","entry":"../../outside.js"}"#.utf8)
            .write(to: badPluginDir.appendingPathComponent("manifest.json"))
        let safeJS = pDir.appendingPathComponent("safe-num-cmd.js")
        try Data("""
        orbiray.menu.addItem("TestNumCmd", function() {
            orbiray.mpv.command(["seek", 10]);
            orbiray.mpv.command(["async", "run", "/bin/sh", "-c", "echo bad"]);
            orbiray.core.osd("ok-no-crash");
        });
        """.utf8).write(to: safeJS)

        let pm = OrbirayPluginManager(defaults: defaults, pluginsDirectory: pDir)
        _ = try pm.installPlugin(from: safeJS)
        let c1 = PlayerSessionController()
        let c2 = PlayerSessionController()
        var osd1: [String] = []
        var osd2: [String] = []
        pm.attach(controller: c1) { osd1.append($0) }
        pm.attach(controller: c2) { osd2.append($0) }
        pm.activate(controller: c1)
        let act = try XCTUnwrap(pm.menuActions.first(where: { $0.title == "TestNumCmd" }))
        pm.invokeMenuAction(id: act.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(osd1, ["ok-no-crash"], "Numeric mpv.command args must not crash and must target activated window")
        XCTAssertTrue(osd2.isEmpty)
        pm.detach(controller: c2)
        XCTAssertFalse(pm.menuActions.isEmpty, "Detaching secondary window must keep runtimes alive for remaining window")
        pm.detach(controller: c1)
        XCTAssertTrue(pm.menuActions.isEmpty)

        // 6. All built-in filter presets & crop presets work on real LibmpvDynamic
        let dylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let altDylib = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("../../.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let dylibPaths = [dylibURL.path, altDylib.path].filter { FileManager.default.fileExists(atPath: $0) }
        if !dylibPaths.isEmpty {
            let driver = DynamicLibMPVDriver(candidatePaths: dylibPaths, headlessMode: true)
            XCTAssertTrue(driver.isDynamicLibraryAvailable)
            try driver.configure(.default)
            for rule in CustomFilterRule.builtInVideoPresets {
                var t = PlaybackTuning()
                t.customVideoFilters = [rule]
                XCTAssertTrue(driver.apply(t), "Built-in video filter preset \(rule.id) must apply cleanly on LibmpvDynamic")
            }
            for rule in CustomFilterRule.builtInAudioPresets {
                var t = PlaybackTuning()
                t.customAudioFilters = [rule]
                XCTAssertTrue(driver.apply(t), "Built-in audio filter preset \(rule.id) must apply cleanly on LibmpvDynamic")
            }
            XCTAssertFalse(driver.executeMPVCommand(["async", "run", "/bin/echo", "nope"]), "Prefix-bypassed run must be blocked")
            XCTAssertFalse(driver.executeMPVCommand(["load-script", "/tmp/x.lua"]), "load-script must be blocked")
            XCTAssertFalse(driver.setMPVStringProperty("scripts-append", value: "/tmp/x.lua"), "scripts-append must be blocked")
            driver.stop()
        }
    }

    @MainActor
    func testPotPlayerSubtitleParserTranslationSpeedAndSentenceRepeat() async throws {
        // 1. SRT / VTT / ASS 解析与双语 SRT 导出
        let srtSample = """
        1
        00:00:01,500 --> 00:00:03,200
        <i>Hello</i> world!

        2
        00:00:05,000 --> 00:00:07,500
        Second line
        """
        let srtCues = SubtitleDocumentParser.parse(text: srtSample, fileExtension: "srt")
        XCTAssertEqual(srtCues.count, 2)
        XCTAssertEqual(srtCues[0].text, "Hello world!")
        XCTAssertEqual(srtCues[0].startTime, 1.5, accuracy: 0.01)
        XCTAssertEqual(srtCues[1].endTime, 7.5, accuracy: 0.01)

        let assSample = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:02.00,0:00:04.50,Default,,0,0,0,,{\\an8\\c&HFFFFFF&}第一行\\N第二行
        """
        let assCues = SubtitleDocumentParser.parse(text: assSample, fileExtension: "ass")
        XCTAssertEqual(assCues.count, 1)
        XCTAssertEqual(assCues[0].text, "第一行\n第二行")
        XCTAssertEqual(assCues[0].startTime, 2.0, accuracy: 0.01)

        var bilingual = srtCues
        bilingual[0].translatedText = "你好世界！"
        let exported = SubtitleDocumentParser.serializeSRT(bilingual, includeOriginalWithTranslation: true)
        XCTAssertTrue(exported.contains("Hello world!\n你好世界！"))
        XCTAssertTrue(exported.contains("00:00:01,500 --> 00:00:03,200"))

        let parsedLines = SubtitleTranslationService.parseNumberedTranslationLines("[0] 你好\n[1] 第二句", expectedCount: 2)
        XCTAssertEqual(parsedLines, ["你好", "第二句"])

        XCTAssertEqual(SubtitleSpeedPreset.palToFilm.factor, 1.0427, accuracy: 0.001)
        XCTAssertEqual(SubtitleSpeedPreset.filmToPAL.factor, 0.9590, accuracy: 0.001)

        // 2. 按句跳转与单句复读状态机
        let controller = PlayerSessionController(mpvBackend: MPVBackend(driver: UnlinkedLGPLMPVDriver()), avBackend: AVBackend())
        controller.setSubtitleBrowserCues(srtCues)
        XCTAssertEqual(controller.currentSubtitleCue(at: 2.0)?.id, srtCues[0].id)
        let repeated = controller.toggleSentenceRepeat()
        XCTAssertNotNil(repeated)
        XCTAssertEqual(controller.sentenceRepeatCue?.id, repeated?.id)
        XCTAssertNil(controller.toggleSentenceRepeat())
        XCTAssertNil(controller.sentenceRepeatCue)
    }

    @MainActor
    func testPotPlayerStoryboardClipTrimGIFAndRemoteBIFThumbnails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-pot-capture-\(UUID().uuidString)", isDirectory: true)
        let sampleMP4 = try await CorePlayerTests.generateSyntheticMP4(durationSeconds: 2)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: sampleMP4)
        }

        // 1. 故事板拼图 (3x3 PNG)
        let storyboardURL = try await StoryboardGenerator.generate(
            from: sampleMP4,
            title: "Storyboard Test",
            duration: 2.0,
            options: StoryboardOptions(layout: .grid3x3, tileWidth: 160),
            outputDirectory: dir
        )
        let sbData = try Data(contentsOf: storyboardURL)
        XCTAssertTrue(sbData.starts(with: [0x89, 0x50, 0x4E, 0x47]), "Storyboard must be a valid PNG")
        let sbSrc = try XCTUnwrap(CGImageSourceCreateWithURL(storyboardURL as CFURL, nil))
        let sbImg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(sbSrc, 0, nil))
        XCTAssertGreaterThan(sbImg.width, 450)
        XCTAssertGreaterThan(sbImg.height, 250)

        // 2. 无损裁剪 MP4 片段
        let clipURL = try await MediaClipExporter.exportClip(
            from: sampleMP4,
            startTime: 0.2,
            endTime: 1.4,
            audioOnly: false,
            outputDirectory: dir
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL.path))
        let clipAsset = AVURLAsset(url: clipURL)
        let clipCM = try await clipAsset.load(.duration)
        let clipDur = clipCM.seconds
        XCTAssertGreaterThan(clipDur, 0.5)

        // 3. 动态 GIF 导出（原生 ImageIO）
        let gifURL = try await MediaClipExporter.exportAnimatedGIF(
            from: sampleMP4,
            startTime: 0.0,
            endTime: 1.0,
            fps: 6,
            maxWidth: 240,
            outputDirectory: dir
        )
        let gifBytes = try Data(contentsOf: gifURL)
        XCTAssertTrue(gifBytes.starts(with: Array("GIF8".utf8)), "Must produce valid GIF header")
        let gifSrc = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertGreaterThanOrEqual(CGImageSourceGetCount(gifSrc), 3, "Animated GIF must contain multiple frames")

        // 4. Plex/Roku .bif 二进制索引解析与远程缩略图提供器对接 VideoThumbnailGenerator
        func makeSmallJPEG(r: UInt8, g: UInt8, b: UInt8) throws -> Data {
            var px: [UInt8] = [r, g, b, 255, r, g, b, 255, r, g, b, 255, r, g, b, 255]
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try XCTUnwrap(CGContext(
                data: &px, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let img = try XCTUnwrap(ctx.makeImage())
            let md = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(md, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return md as Data
        }
        let jpg0 = try makeSmallJPEG(r: 220, g: 20, b: 20)
        let jpg1 = try makeSmallJPEG(r: 20, g: 20, b: 220)
        var bif = Data([0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A])
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { bif.append(contentsOf: $0) }
        }
        appendU32(0)     // version
        appendU32(2)     // frame count
        appendU32(10_000) // 10s per tick
        bif.append(Data(count: 64 - bif.count))
        let dataStart = UInt32(64 + 3 * 8)
        appendU32(0); appendU32(dataStart)
        appendU32(1); appendU32(dataStart + UInt32(jpg0.count))
        appendU32(0xFFFF_FFFF); appendU32(dataStart + UInt32(jpg0.count + jpg1.count))
        bif.append(jpg0)
        bif.append(jpg1)

        let index = try XCTUnwrap(BIFIndex(data: bif))
        XCTAssertEqual(index.entries.count, 2)
        XCTAssertNotNil(index.image(at: 0))
        XCTAssertNotNil(index.image(at: 12))

        let generator = VideoThumbnailGenerator(maxEntries: 8)
        await generator.setRemoteProvider(RemoteBIFThumbnailProvider(preloadedIndex: index))
        let remoteThumb = await generator.thumbnail(for: URL(string: "https://media.example.com/library/parts/42/file.mkv")!, at: 10)
        XCTAssertNotNil(remoteThumb, "Remote stream must return BIF thumbnail when provider is configured")
    }

    @MainActor
    func testPotPlayerBuiltInShaders3DVRAudioModesAutoProfilesAndRealMPVApply() throws {
        // 1. 内置画质增强与 3D/VR 着色器落盘
        for preset in [BuiltInEnhancementPreset.casSharpen, .animeLineEnhance, .claritySuperRes] {
            let path = try XCTUnwrap(BuiltInShaderMaterializer.shaderPath(for: preset))
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        }
        for mode in [VideoProjectionMode.stereo3DSBSLeft, .stereo3DOUTop, .stereo3DAnaglyph, .vr360Equirectangular, .vr180Equirectangular] {
            let path = try XCTUnwrap(BuiltInShaderMaterializer.shaderPath(for: mode, yaw: 15, pitch: -10, fov: 90))
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        }

        // 2. 音频声道模式、移调链与补帧属性映射
        var tuning = PlaybackTuning()
        tuning.audioChannelMode = .vocalRemoval
        tuning.audioPitchSemitones = -12.0
        tuning.audioPitchCorrection = false
        tuning.motionInterpolation = true
        tuning.subtitleSpeed = SubtitleSpeedPreset.palToFilm.factor
        XCTAssertTrue(tuning.audioGraph.contains("pan=stereo|c0=c0-c1|c1=c1-c0"))
        XCTAssertTrue(tuning.audioGraph.contains("asetrate=24000"))
        XCTAssertTrue(tuning.audioGraph.contains("atempo="))
        let props = Dictionary(uniqueKeysWithValues: tuning.resolvedProperties(videoWidth: 1920, videoHeight: 1080))
        XCTAssertEqual(props["video-sync"], "display-resample")
        XCTAssertEqual(props["interpolation"], "yes")
        XCTAssertEqual(props["audio-pitch-correction"], "no")
        XCTAssertEqual(Double(props["sub-speed"] ?? "") ?? 0, SubtitleSpeedPreset.palToFilm.factor, accuracy: 0.001)

        // 3. Auto-Profile 自动规则匹配
        let suiteName = "orbiray.autoprofile.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profileStore = PlaybackAutoProfileStore(defaults: defaults)
        profileStore.rules[0].enabled = true // ≤1080p SDR with "1080" -> animeLineEnhance
        var autoTuning = PlaybackTuning()
        let matched = profileStore.applyMatchingRules(
            for: PlaybackMediaContext(width: 1920, height: 1080, fps: 23.976, isHDR: false, fileExtension: "mkv", filename: "Anime.1080p.HEVC.mkv"),
            onto: &autoTuning
        )
        XCTAssertEqual(matched.count, 1)
        XCTAssertEqual(autoTuning.enhancementPreset, .animeLineEnhance)
        XCTAssertTrue(autoTuning.deband)

        // 4. 在真实 LibmpvDynamic 上逐项验证所有声道模式、移调与补帧应用成功
        let dylibURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apple/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let altDylib = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("../../.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic")
            .standardizedFileURL
        let dylibPaths = [dylibURL.path, altDylib.path].filter { FileManager.default.fileExists(atPath: $0) }
        if !dylibPaths.isEmpty {
            let driver = DynamicLibMPVDriver(candidatePaths: dylibPaths, headlessMode: true)
            try driver.configure(.default)
            for ch in AudioChannelMode.allCases {
                var t = PlaybackTuning()
                t.audioChannelMode = ch
                XCTAssertTrue(driver.apply(t), "AudioChannelMode \(ch.rawValue) must apply cleanly on LibmpvDynamic")
            }
            var pitchTuning = PlaybackTuning()
            pitchTuning.audioPitchSemitones = 4.0
            pitchTuning.motionInterpolation = true
            pitchTuning.subtitleSpeed = 1.0427
            XCTAssertTrue(driver.apply(pitchTuning), "Pitch shift + interpolation + sub-speed must apply cleanly on LibmpvDynamic")
            driver.stop()
        }
    }

    @MainActor
    func testPotPlayerMultiTabPlaylistIPTVEPGSkipRulesPotPlayerKeymapAndZIPArchive() throws {
        // 1. IPTV 扩展 M3U（group-title / tvg-logo / tvg-id）与 XMLTV EPG
        let m3u = """
        #EXTM3U
        #EXTINF:-1 tvg-id="cctv1" tvg-logo="https://img.example.com/c1.png" group-title="央视",CCTV-1 综合
        https://live.example.com/cctv1.m3u8
        #EXTINF:3600 group-title="电影",Classic Movie
        https://live.example.com/movie.m3u8
        """
        let parsed = M3UPlaylistCodec.parse(m3u)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].tvgID, "cctv1")
        XCTAssertEqual(parsed[0].tvgLogoURL, "https://img.example.com/c1.png")
        XCTAssertEqual(parsed[0].groupTitle, "央视")
        let roundTrip = M3UPlaylistCodec.parse(M3UPlaylistCodec.serialize(parsed))
        XCTAssertEqual(roundTrip[0].groupTitle, "央视")
        XCTAssertEqual(roundTrip[0].tvgID, "cctv1")

        let now = Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMddHHmmss"
        let s1 = fmt.string(from: now.addingTimeInterval(-600)) + " +0000"
        let e1 = fmt.string(from: now.addingTimeInterval(600)) + " +0000"
        let s2 = fmt.string(from: now.addingTimeInterval(600)) + " +0000"
        let e2 = fmt.string(from: now.addingTimeInterval(3600)) + " +0000"
        let xml = """
        <tv>
          <programme start="\(s1)" stop="\(e1)" channel="cctv1"><title>新闻联播</title></programme>
          <programme start="\(s2)" stop="\(e2)" channel="cctv1"><title>焦点访谈</title></programme>
        </tv>
        """
        let guide = XMLTVEPGParser.parse(xmlData: Data(xml.utf8))
        let nn = XMLTVEPGParser.nowAndNext(for: "cctv1", in: guide, at: now)
        XCTAssertEqual(nn.now?.title, "新闻联播")
        XCTAssertEqual(nn.next?.title, "焦点访谈")

        // 2. 多标签播放列表与自定义片头片尾跳过规则
        let suiteName = "orbiray.pot.stores.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let plStore = PlaylistCollectionStore(defaults: defaults)
        let customPl = plStore.createPlaylist(name: "IPTV 直播", items: parsed)
        XCTAssertEqual(plStore.playlists.count, 2)
        let onlyCCTV = plStore.sortedAndFilteredItems(in: customPl, query: "", group: "央视", sort: .titleAsc)
        XCTAssertEqual(onlyCCTV.count, 1)

        let skipStore = IntroOutroSkipRuleStore(defaults: defaults)
        skipStore.upsert(IntroOutroSkipRule(scopeKey: "conan", displayName: "名侦探柯南", introSkipSeconds: 95, outroSkipSeconds: 85, autoSkipIntro: true))
        let segs = skipStore.synthesizedSegments(for: ["Conan.E100.mkv"], duration: 1440)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs.first(where: { $0.kind == .intro })?.endTime, 95)
        XCTAssertEqual(segs.first(where: { $0.kind == .outro })?.startTime, 1440 - 85)

        // 3. PotPlayer 快捷键方案 + 4 档跳转步长
        XCTAssertTrue(KeyBindingPreset.potplayer.entries.contains(where: { $0.action == .bossKey }))
        XCTAssertTrue(KeyBindingPreset.potplayer.entries.contains(where: { $0.action == .previousSubtitleCue }))
        var seekPrefs = SeekStepPreferences()
        seekPrefs.shortSeconds = 3
        seekPrefs.extraLongSeconds = 240
        seekPrefs.save(defaults: defaults)
        let reloadedSeek = SeekStepPreferences.load(defaults: defaults)
        XCTAssertEqual(reloadedSeek.shortSeconds, 3)
        XCTAssertEqual(reloadedSeek.extraLongSeconds, 240)

        // 4. 原生 ZIP 压缩包解析与防 Zip Slip 提取验证（Stored method 0）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-zip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeStoredZIP(entries: [(name: String, content: Data)]) -> Data {
            var out = Data()
            var central = Data()
            func put16(_ d: inout Data, _ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
            func put32(_ d: inout Data, _ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
            for e in entries {
                let offset = UInt32(out.count)
                let nameBytes = Data(e.name.utf8)
                out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
                put16(&out, 20); put16(&out, 0); put16(&out, 0); put16(&out, 0); put16(&out, 0)
                put32(&out, 0); put32(&out, UInt32(e.content.count)); put32(&out, UInt32(e.content.count))
                put16(&out, UInt16(nameBytes.count)); put16(&out, 0)
                out.append(nameBytes); out.append(e.content)

                central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
                put16(&central, 20); put16(&central, 20); put16(&central, 0); put16(&central, 0); put16(&central, 0); put16(&central, 0)
                put32(&central, 0); put32(&central, UInt32(e.content.count)); put32(&central, UInt32(e.content.count))
                put16(&central, UInt16(nameBytes.count)); put16(&central, 0); put16(&central, 0); put16(&central, 0); put16(&central, 0)
                put32(&central, 0); put32(&central, offset)
                central.append(nameBytes)
            }
            let cdOffset = UInt32(out.count)
            out.append(central)
            out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
            put16(&out, 0); put16(&out, 0)
            put16(&out, UInt16(entries.count)); put16(&out, UInt16(entries.count))
            put32(&out, UInt32(central.count)); put32(&out, cdOffset); put16(&out, 0)
            return out
        }

        let fakeVideo = Data("FAKE-MKV-BYTES-0123456789".utf8)
        let fakeSRT = Data("1\n00:00:00,000 --> 00:00:02,000\nZip Sub\n".utf8)
        let zipURL = dir.appendingPathComponent("bundle.zip")
        try makeStoredZIP(entries: [
            ("../../escape/Episode01.mkv", fakeVideo),
            ("subs/Episode01.zh.srt", fakeSRT)
        ]).write(to: zipURL)

        let listed = try ArchiveMediaExtractor.listEntries(in: zipURL)
        XCTAssertEqual(listed.count, 2)
        let extracted = try ArchiveMediaExtractor.extractPlayableMedia(from: zipURL)
        defer { try? FileManager.default.removeItem(at: extracted.cleanupDirectory) }
        XCTAssertTrue(extracted.videoURL.path.hasPrefix(extracted.cleanupDirectory.path), "Zip Slip must be neutralized")
        XCTAssertEqual(try Data(contentsOf: extracted.videoURL), fakeVideo)
        XCTAssertEqual(extracted.subtitleURLs.count, 1)
        XCTAssertEqual(try Data(contentsOf: extracted.subtitleURLs[0]), fakeSRT)
    }

    @MainActor
    func testPotPlayerSelfAuditHardeningRegressions() async throws {
        // 1. DeepL / LibreTranslate 语言码 + 非回环 HTTP 密钥拦截
        XCTAssertEqual(SubtitleTranslationService.deepLTargetLanguage(for: "en"), "EN-US")
        XCTAssertEqual(SubtitleTranslationService.deepLTargetLanguage(for: "zh-Hant"), "ZH-HANT")
        XCTAssertEqual(SubtitleTranslationService.deepLTargetLanguage(for: "zh-Hans"), "ZH-HANS")
        XCTAssertEqual(SubtitleTranslationService.libreTranslateTargetLanguage(for: "zh-Hant"), "zt")
        XCTAssertEqual(SubtitleTranslationService.libreTranslateTargetLanguage(for: "zh-Hans"), "zh")

        var insecureCfg = SubtitleTranslationConfig()
        insecureCfg.endpointURL = "http://example.com/v1/chat/completions"
        do {
            _ = try await SubtitleTranslationService.translateCues(
                [SubtitleCue(id: 1, startTime: 0, endTime: 2, text: "Hello")],
                config: insecureCfg,
                apiKey: "sk-secret"
            )
            XCTFail("Non-loopback HTTP with API key must be rejected")
        } catch {
            // Expected rejection
        }

        // 2. SubtitleDocumentParser 切片安全、空白行分块、ASS 矢量绘图过滤与无 BOM UTF-16
        let utf16Raw = "1\n00:00:01,000 --> 00:00:02,000\nHello UTF16\n".data(using: .utf16LittleEndian)!
        let paddedUTF16 = Data([0xAA, 0xBB, 0xCC]) + utf16Raw
        let slicedUTF16 = paddedUTF16[3...]
        XCTAssertEqual(SubtitleDocumentParser.decodeText(data: slicedUTF16)?.contains("Hello UTF16"), true)

        let wsSeparatedSRT = "1\n00:00:01,000 --> 00:00:02,000\nLine One\n   \n2\n00:00:03,000 --> 00:00:04,000\nLine Two\n"
        let wsCues = SubtitleDocumentParser.parse(text: wsSeparatedSRT, fileExtension: "srt")
        XCTAssertEqual(wsCues.count, 2)
        XCTAssertEqual(wsCues[0].text, "Line One")
        XCTAssertEqual(wsCues[1].text, "Line Two")

        let assDrawing = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0}Real Dialogue
        """
        let assCues = SubtitleDocumentParser.parse(text: assDrawing, fileExtension: "ass")
        XCTAssertEqual(assCues.count, 1)
        XCTAssertEqual(assCues[0].text, "Real Dialogue")
        XCTAssertEqual(SubtitleDocumentParser.formatSRTTimestamp(999_999_999), "99:59:59,999")

        // 3. BIFIndex 切片安全（startIndex != 0）与乱序时间戳自动排序
        func make2x2JPG() throws -> Data {
            var px: [UInt8] = [100, 150, 200, 255, 100, 150, 200, 255, 100, 150, 200, 255, 100, 150, 200, 255]
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try XCTUnwrap(CGContext(
                data: &px, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let img = try XCTUnwrap(ctx.makeImage())
            let md = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(md, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return md as Data
        }
        let jpg = try make2x2JPG()
        var rawBif = Data([0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A])
        func put32(_ d: inout Data, _ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        put32(&rawBif, 0); put32(&rawBif, 2); put32(&rawBif, 1000)
        rawBif.append(Data(count: 64 - rawBif.count))
        let off0 = UInt32(64 + 3 * 8)
        // Deliberately unsorted timestamps (20s then 5s)
        put32(&rawBif, 20); put32(&rawBif, off0)
        put32(&rawBif, 5); put32(&rawBif, off0 + UInt32(jpg.count))
        put32(&rawBif, 0xFFFF_FFFF); put32(&rawBif, off0 + UInt32(jpg.count * 2))
        rawBif.append(jpg); rawBif.append(jpg)
        let prefixedBif = Data([0x11, 0x22, 0x33, 0x44]) + rawBif
        let slicedBif = try XCTUnwrap(BIFIndex(data: prefixedBif[4...]))
        XCTAssertEqual(slicedBif.entries.map(\.timestampSeconds), [5.0, 20.0])
        XCTAssertNotNil(slicedBif.image(at: 7.0))

        // 4. AutoProfile 未知宽高/FPS 不得误匹配，清空规则后不重置模板
        let suite = "orbiray.audit.regressions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let rule24 = PlaybackAutoProfileRule(name: "24fps", enabled: true, maxHeight: 1080, maxFPS: 25.0)
        XCTAssertFalse(rule24.matches(PlaybackMediaContext(width: 0, height: 0, fps: 0, isHDR: false, fileExtension: "mp3", filename: "song.mp3")))
        XCTAssertTrue(rule24.matches(PlaybackMediaContext(width: 1920, height: 1080, fps: 23.976, isHDR: false, fileExtension: "mkv", filename: "movie.mkv")))

        let profileStore = PlaybackAutoProfileStore(defaults: defaults)
        profileStore.rules = []
        let reloadedProfileStore = PlaybackAutoProfileStore(defaults: defaults)
        XCTAssertTrue(reloadedProfileStore.rules.isEmpty, "User-emptied AutoProfile store must stay empty")

        // 5. M3U 沙盒隔离（拦截 file:///etc/passwd 与 /etc/passwd）、支持 udp/rtp/catchup-source
        let baseDir = URL(fileURLWithPath: "/tmp/orbiray-m3u-root")
        let evilM3U = """
        #EXTM3U
        #EXTINF:-1,Secret1
        file:///etc/passwd
        #EXTINF:-1,Secret2
        /etc/passwd
        #EXTINF:-1 catchup-source="https://epg.example.com/catchup" group-title="Live",UDP Stream
        udp://239.0.0.1:5000
        #EXTINF:-1,Safe Local
        video.mp4
        """
        let safeParsed = M3UPlaylistCodec.parse(evilM3U, relativeTo: baseDir)
        XCTAssertEqual(safeParsed.count, 2)
        XCTAssertEqual(safeParsed[0].urlString, "udp://239.0.0.1:5000")
        XCTAssertEqual(safeParsed[0].catchupSource, "https://epg.example.com/catchup")
        let serializedM3U = M3UPlaylistCodec.serialize(safeParsed)
        XCTAssertTrue(serializedM3U.contains("catchup-source=\"https://epg.example.com/catchup\""))

        // 6. XMLTV 缺省 stop 推断 + 12 位日期 + 多语言 title 保留首个
        let xmlMissingStop = """
        <tv>
          <programme start="202601011200 +0000" channel="ch1">
            <title lang="zh">第一标题</title>
            <title lang="en">Second Title</title>
          </programme>
          <programme start="202601011300 +0000" channel="ch1">
            <title>后续节目</title>
          </programme>
        </tv>
        """
        let parsedGuide = XMLTVEPGParser.parse(xmlData: Data(xmlMissingStop.utf8))
        let ch1 = try XCTUnwrap(parsedGuide["ch1"])
        XCTAssertEqual(ch1.count, 2)
        XCTAssertEqual(ch1[0].title, "第一标题")
        XCTAssertEqual(ch1[0].endDate, ch1[1].startDate)

        // 7. IntroOutroSkipRuleStore upsert 无重复 ID + NaN 安全钳制
        let skipStore = IntroOutroSkipRuleStore(defaults: defaults)
        skipStore.upsert(IntroOutroSkipRule(id: "id-a", scopeKey: "showA", displayName: "A", introSkipSeconds: 60))
        skipStore.upsert(IntroOutroSkipRule(id: "id-b", scopeKey: "showB", displayName: "B", introSkipSeconds: 90))
        // 将 id-b 的 scopeKey 改为与 showA 冲突，不得产生重复 id
        skipStore.upsert(IntroOutroSkipRule(id: "id-b", scopeKey: "showA", displayName: "B->A", introSkipSeconds: 75))
        XCTAssertEqual(skipStore.rules.count, 1)
        XCTAssertEqual(Set(skipStore.rules.map(\.id)).count, skipStore.rules.count)

        var nanSeek = SeekStepPreferences()
        nanSeek.shortSeconds = .nan
        nanSeek.speedStep = .infinity
        let cleanedSeek = nanSeek.sanitized()
        XCTAssertTrue(cleanedSeek.shortSeconds.isFinite)
        XCTAssertTrue(cleanedSeek.speedStep.isFinite)
        XCTAssertEqual(PlaybackTuning.clampedVRYaw(.nan), 0.0)
        XCTAssertEqual(PlaybackTuning.clampedVRPitch(.infinity), 0.0)

        // 8. 加密 ZIP 与截断 ZIP 必须被拒绝，而非静默返回损坏密文
        let zipDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-zip-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: zipDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: zipDir) }

        func buildZip(flags: UInt16, declaredCompSize: UInt32, actualPayload: Data) -> Data {
            var out = Data()
            var cd = Data()
            func p16(_ d: inout Data, _ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
            func p32(_ d: inout Data, _ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
            let name = Data("clip.mkv".utf8)
            out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
            p16(&out, 20); p16(&out, flags); p16(&out, 0); p16(&out, 0); p16(&out, 0)
            p32(&out, 0); p32(&out, declaredCompSize); p32(&out, declaredCompSize)
            p16(&out, UInt16(name.count)); p16(&out, 0)
            out.append(name); out.append(actualPayload)
            let cdOff = UInt32(out.count)
            cd.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
            p16(&cd, 20); p16(&cd, 20); p16(&cd, flags); p16(&cd, 0); p16(&cd, 0); p16(&cd, 0)
            p32(&cd, 0); p32(&cd, declaredCompSize); p32(&cd, declaredCompSize)
            p16(&cd, UInt16(name.count)); p16(&cd, 0); p16(&cd, 0); p16(&cd, 0); p16(&cd, 0)
            p32(&cd, 0); p32(&cd, 0)
            cd.append(name)
            out.append(cd)
            out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
            p16(&out, 0); p16(&out, 0); p16(&out, 1); p16(&out, 1)
            p32(&out, UInt32(cd.count)); p32(&out, cdOff); p16(&out, 0)
            return out
        }
        let encZipURL = zipDir.appendingPathComponent("encrypted.zip")
        try buildZip(flags: 0x0001, declaredCompSize: 8, actualPayload: Data(repeating: 0xAB, count: 8)).write(to: encZipURL)
        XCTAssertThrowsError(try ArchiveMediaExtractor.extractPlayableMedia(from: encZipURL), "Encrypted ZIP must throw")

        let truncZipURL = zipDir.appendingPathComponent("truncated.zip")
        try buildZip(flags: 0x0000, declaredCompSize: 500, actualPayload: Data(repeating: 0x01, count: 8)).write(to: truncZipURL)
        XCTAssertThrowsError(try ArchiveMediaExtractor.extractPlayableMedia(from: truncZipURL), "Truncated ZIP must throw")

        // 9. filmDeband 不得永久锁定 deband=true，且 preserveExistingBrowserCues 保留双语译文
        let mockController = PlayerSessionController(mpvBackend: MPVBackend(driver: MockMPVDriver()), avBackend: AVBackend())
        mockController.setSubtitleBrowserCues([SubtitleCue(id: 1, startTime: 0, endTime: 2, text: "Hi", translatedText: "你好")])
        let tmpSRT = zipDir.appendingPathComponent("bilingual.srt")
        try "1\n00:00:00,000 --> 00:00:02,000\nHi\n你好\n".write(to: tmpSRT, atomically: true, encoding: .utf8)
        mockController.loadExternalSubtitle(url: tmpSRT, preserveExistingBrowserCues: true)
        XCTAssertEqual(mockController.activeSubtitleCues.first?.translatedText, "你好")
    }

    func testMPVPiPFrameGeometryAndBackgroundPolicyAndSampleBuffer() {
        // 1. 常见 16:9 / 2.39:1 / 竖屏 9:16 与非法宽高比均输出偶数合法像素尺寸
        let hd = MPVPiPFrameGeometry.targetRenderSize(aspectRatio: 16.0 / 9.0, requestedMaxLongEdge: 768)
        XCTAssertEqual(hd.width, 768)
        XCTAssertEqual(hd.height, 432)
        XCTAssertEqual(hd.width % 2, 0)
        XCTAssertEqual(hd.height % 2, 0)

        let scope = MPVPiPFrameGeometry.targetRenderSize(aspectRatio: 2.39, requestedMaxLongEdge: 2000)
        XCTAssertEqual(scope.width, 1280)
        XCTAssertEqual(scope.width % 2, 0)
        XCTAssertEqual(scope.height % 2, 0)
        XCTAssertGreaterThanOrEqual(scope.height, 530)

        let vertical = MPVPiPFrameGeometry.targetRenderSize(aspectRatio: 9.0 / 16.0, requestedMaxLongEdge: 640)
        XCTAssertEqual(vertical.height, 640)
        XCTAssertEqual(vertical.width, 360)

        let fallback = MPVPiPFrameGeometry.targetRenderSize(aspectRatio: .nan, requestedMaxLongEdge: 100)
        XCTAssertEqual(fallback.width, 320)
        XCTAssertEqual(fallback.height, 180)

        let fromDims = MPVPiPFrameGeometry.targetRenderSize(
            aspectRatio: 16.0 / 9.0,
            renderDimensions: CMVideoDimensions(width: 640, height: 360)
        )
        XCTAssertEqual(fromDims.width, 640)
        XCTAssertEqual(fromDims.height, 360)

        // 2. 后台挂起策略：普通切后台必须挂起 MPV Metal，画中画激活或软渲染活跃时绝不挂起
        XCTAssertTrue(MPVPiPBackgroundPolicy.shouldSuspendMPVVideoOnBackground(
            activeBackend: .mpv, isPiPActive: false, isPiPRenderModeActive: false
        ))
        XCTAssertFalse(MPVPiPBackgroundPolicy.shouldSuspendMPVVideoOnBackground(
            activeBackend: .mpv, isPiPActive: true, isPiPRenderModeActive: false
        ))
        XCTAssertFalse(MPVPiPBackgroundPolicy.shouldSuspendMPVVideoOnBackground(
            activeBackend: .mpv, isPiPActive: false, isPiPRenderModeActive: true
        ))
        XCTAssertFalse(MPVPiPBackgroundPolicy.shouldSuspendMPVVideoOnBackground(
            activeBackend: .avPlayer, isPiPActive: false, isPiPRenderModeActive: false
        ))

        // 3. IOSurface-backed BGRA PixelBufferPool & CMSampleBuffer（含 DisplayImmediately 与色彩空间元数据）
        let renderer = MPVPiPPixelBufferRenderer()
        XCTAssertEqual(MPVPiPColorSpace.from(primaries: "bt.2020", gamma: "pq"), .hdr10PQ)
        XCTAssertEqual(MPVPiPColorSpace.from(primaries: "bt.2020", gamma: "hlg"), .hdrHLG)
        XCTAssertEqual(MPVPiPColorSpace.from(primaries: "bt.2020", gamma: "bt.1886"), .sdr2020)
        XCTAssertEqual(MPVPiPColorSpace.from(primaries: "display-p3", gamma: "srgb"), .displayP3)
        XCTAssertEqual(MPVPiPColorSpace.from(primaries: "bt.709", gamma: "bt.1886"), .sdr709)

        // 实时渲染尺寸维持 1152×648 3× Retina 清晰字幕；预热占位帧仅使用轻量 160×90 避免常驻 11.4 MiB 池
        let liveRetina = MPVPiPFrameGeometry.targetRenderSize(aspectRatio: 16.0 / 9.0)
        XCTAssertEqual(liveRetina.width, 1152)
        XCTAssertEqual(liveRetina.height, 648)

        let armingSB = renderer.makeArmingSampleBuffer(
            aspectRatio: 16.0 / 9.0,
            colorSpace: .hdr10PQ,
            presentationTime: CMTime(seconds: 12.5, preferredTimescale: 600)
        )
        XCTAssertNotNil(armingSB)
        if let sb = armingSB {
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sb).seconds, 12.5, accuracy: 0.01)
            let imgBuf = CMSampleBufferGetImageBuffer(sb)
            XCTAssertNotNil(imgBuf)
            if let pb = imgBuf {
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(pb), kCVPixelFormatType_32BGRA)
                XCTAssertEqual(CVPixelBufferGetWidth(pb), 160)
                XCTAssertEqual(CVPixelBufferGetHeight(pb), 90)
                XCTAssertNotNil(CVPixelBufferGetIOSurface(pb))
                // 确认 BGRA 缓冲精确携带 HDR10 BT.2020 + PQ 元数据，且未误贴 YCbCrMatrix
                let prim = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String
                let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String
                let ycbcr = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil)
                XCTAssertEqual(prim, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
                XCTAssertEqual(tf, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                XCTAssertNil(ycbcr)
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    // 黑色不透明 BGRA=(0, 0, 0, 255)
                    XCTAssertEqual(bytes[0], 0)
                    XCTAssertEqual(bytes[1], 0)
                    XCTAssertEqual(bytes[2], 0)
                    XCTAssertEqual(bytes[3], 255)
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
                let val = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque())
                XCTAssertNotNil(val)
            } else {
                XCTFail("Expected DisplayImmediately attachment on sample buffer")
            }
        }

        // 4. 自动后台画中画偏好默认开启且可持久化切换
        let savedOriginal = UserDefaults.standard.object(forKey: MPVPiPPreferences.autoBackgroundPiPKey)
        defer {
            if let savedOriginal {
                UserDefaults.standard.set(savedOriginal, forKey: MPVPiPPreferences.autoBackgroundPiPKey)
            } else {
                UserDefaults.standard.removeObject(forKey: MPVPiPPreferences.autoBackgroundPiPKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: MPVPiPPreferences.autoBackgroundPiPKey)
        XCTAssertTrue(MPVPiPPreferences.isAutoBackgroundPiPEnabled)
        MPVPiPPreferences.isAutoBackgroundPiPEnabled = false
        XCTAssertFalse(MPVPiPPreferences.isAutoBackgroundPiPEnabled)
        MPVPiPPreferences.isAutoBackgroundPiPEnabled = true
        XCTAssertTrue(MPVPiPPreferences.isAutoBackgroundPiPEnabled)
    }

    func testTVDisplayCriteriaPolicyNormalizationAndFormatDescription() {
        // 电影 23.976fps + Dolby Vision 应归一化至精确 24000/1001 并成功构建 CMVideoFormatDescription
        let dvTarget = TVDisplayCriteriaPolicy.resolve(
            fps: 23.98,
            primaries: "bt.2020",
            gamma: "pq",
            dolbyVisionProfile: 8
        )
        XCTAssertNotNil(dvTarget)
        XCTAssertEqual(dvTarget?.dynamicRange, .dolbyVision)
        XCTAssertEqual(Double(dvTarget?.refreshRate ?? 0), 24000.0 / 1001.0, accuracy: 0.001)
        XCTAssertNotNil(dvTarget?.makeVideoFormatDescription())

        // HDR10 / HLG / SDR 识别
        let hdrTarget = TVDisplayCriteriaPolicy.resolve(fps: 59.94, primaries: "bt.2020", gamma: "pq", dolbyVisionProfile: nil)
        XCTAssertEqual(hdrTarget?.dynamicRange, .hdr10)
        XCTAssertEqual(Double(hdrTarget?.refreshRate ?? 0), 60000.0 / 1001.0, accuracy: 0.001)
        XCTAssertNotNil(hdrTarget?.makeVideoFormatDescription())

        let hlgTarget = TVDisplayCriteriaPolicy.resolve(fps: 50.0, primaries: "bt.2020", gamma: "hlg", dolbyVisionProfile: nil)
        XCTAssertEqual(hlgTarget?.dynamicRange, .hlg)
        XCTAssertNotNil(hlgTarget?.makeVideoFormatDescription())

        let sdrTarget = TVDisplayCriteriaPolicy.resolve(fps: 24.0, primaries: "bt.709", gamma: "bt.1886", dolbyVisionProfile: nil)
        XCTAssertEqual(sdrTarget?.dynamicRange, .sdr)
        XCTAssertNotNil(sdrTarget?.makeVideoFormatDescription())

        // 非法帧率拒绝
        XCTAssertNil(TVDisplayCriteriaPolicy.normalizedRefreshRate(from: 0))
        XCTAssertNil(TVDisplayCriteriaPolicy.normalizedRefreshRate(from: 240))
    }

    func testBluetoothAudioDelayAndExtendedPlaybackTuning() {
        XCTAssertEqual(
            BluetoothAudioDelaySettings.effectiveAudioDelay(baseDelay: 0.1, isBluetoothActive: true, bluetoothOffset: -0.18),
            -0.08,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            BluetoothAudioDelaySettings.effectiveAudioDelay(baseDelay: 0.1, isBluetoothActive: false, bluetoothOffset: -0.18),
            0.1,
            accuracy: 0.0001
        )

        var tuning = PlaybackTuning()
        tuning.dialogueEnhancement = true
        tuning.exclusiveAudioOutput = true
        tuning.passthroughCodec = .allHD
        tuning.subtitleHDRPeak = 180
        tuning.subtitleUseMargins = true
        tuning.subtitleGrayscale = true
        tuning.subtitleGauss = 0.6

        let graph = tuning.audioGraph
        XCTAssertTrue(graph.contains("equalizer=f=2200"))
        XCTAssertTrue(graph.contains("equalizer=f=3600"))
        XCTAssertTrue(graph.contains("equalizer=f=120"))
        XCTAssertTrue(AudioPassthroughCodec.allHD.mpvSpdifValue.contains("truehd"))
        XCTAssertTrue(AudioPassthroughCodec.allHD.mpvSpdifValue.contains("dts-hd"))
    }

    func testDLNAProtocolCodecParsingAndSOAPHelpers() {
        let ssdp = """
        HTTP/1.1 200 OK\r
        CACHE-CONTROL: max-age=1800\r
        LOCATION: http://192.168.1.55:49152/description.xml\r
        ST: urn:schemas-upnp-org:service:AVTransport:1\r
        """
        let loc = DLNAProtocolCodec.extractLocationURL(from: ssdp)
        XCTAssertEqual(loc?.absoluteString, "http://192.168.1.55:49152/description.xml")

        let xml = """
        <root>
          <device>
            <UDN>uuid:orbiray-tv-1234</UDN>
            <friendlyName>Living Room OLED</friendlyName>
            <manufacturer>LG</manufacturer>
            <modelName>OLED65C4</modelName>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/upnp/control/AVTransport1</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        let device = DLNAProtocolCodec.parseDeviceDescription(xml: xml, locationURL: loc!)
        XCTAssertEqual(device?.id, "uuid:orbiray-tv-1234")
        XCTAssertEqual(device?.name, "Living Room OLED")
        XCTAssertEqual(device?.avTransportControlURL.absoluteString, "http://192.168.1.55:49152/upnp/control/AVTransport1")
        XCTAssertEqual(DLNAProtocolCodec.formatSOAPTime(3665.0), "01:01:05")
        XCTAssertEqual(DLNAProtocolCodec.formatSOAPTime(3665.9), "01:01:06")
        XCTAssertTrue(DLNAProtocolCodec.escapeXML("A & B <C>").contains("&amp;"))
    }

    @MainActor
    func testShortRelativeSeekUpgradesToExactAndAccumulatesRapidPresses() async throws {
        final class SeekRecordingDriver: MPVEngineDriver {
            var isDynamicLibraryAvailable: Bool { true }
            var unavailableReason: String? { nil }
            var recordedSeeks: [(seconds: Double, exact: Bool)] = []
            var frozenTimePos: Double = 100.0
            func configure(_ configuration: MPVConfiguration) throws {}
            func attachMetalLayer(_ layer: CAMetalLayer) {}
            func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
                frozenTimePos = startPosition
                return MPVLoadedMetadata(duration: 600.0, audioTracks: [], subtitleTracks: [])
            }
            func setPaused(_ paused: Bool) {}
            func seek(to seconds: Double, exact: Bool) {
                recordedSeeks.append((seconds, exact))
            }
            func setRate(_ rate: Float) {}
            func setAudioTrack(id: Int) {}
            func setSubtitleTrack(id: Int) {}
            func setSubtitleDelay(_ seconds: Double) {}
            func setAudioDelay(_ seconds: Double) {}
            func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) { ([], false) }
            func queryCurrentTime() -> Double? { frozenTimePos }
            func queryDuration() -> Double? { 600.0 }
            func stop() {}
        }

        let driver = SeekRecordingDriver()
        let mpvBackend = MPVBackend(driver: driver)
        let controller = PlayerSessionController(mpvBackend: mpvBackend, avBackend: AVBackend())
        try await controller.load(
            url: URL(fileURLWithPath: "/tmp/orbiray-seek-test.mkv"),
            startPosition: 100.0,
            hints: MediaRoutingHints(containerExtension: "mkv"),
            autoPlay: true
        )

        // 1. 即使调用方传入 exact: false（优先关键帧），短步长 +5s 仍必须自动升级为 exact: true，杜绝长 GOP 视频吸附回上一关键帧死循环。
        controller.seekBy(delta: 5.0, exact: false)
        XCTAssertEqual(driver.recordedSeeks.count, 1)
        XCTAssertEqual(driver.recordedSeeks[0].seconds, 105.0, accuracy: 0.01)
        XCTAssertTrue(driver.recordedSeeks[0].exact)

        // 2. 即使在寻址完成前后端时间轮询仍返回旧时间 100.0，连续快速按右方向键也必须累加到 110.0、115.0，不能原地踏步。
        mpvBackend.refreshClockFromDriver()
        controller.seekBy(delta: 5.0, exact: false)
        controller.seekBy(delta: 5.0, exact: false)
        XCTAssertEqual(driver.recordedSeeks.count, 3)
        XCTAssertEqual(driver.recordedSeeks[1].seconds, 110.0, accuracy: 0.01)
        XCTAssertTrue(driver.recordedSeeks[1].exact)
        XCTAssertEqual(driver.recordedSeeks[2].seconds, 115.0, accuracy: 0.01)
        XCTAssertTrue(driver.recordedSeeks[2].exact)

        // 3. 大跨度跳转（>20s）当调用方明确要求 exact: false 时仍保留关键帧快跳，且不锁住下一次短跳基点。
        controller.seekBy(delta: 60.0, exact: false)
        XCTAssertEqual(driver.recordedSeeks.count, 4)
        XCTAssertEqual(driver.recordedSeeks[3].seconds, 175.0, accuracy: 0.01)
        XCTAssertFalse(driver.recordedSeeks[3].exact)

        // 4. 非有限值 NaN seek 必须被安全拦截，不能发送到驱动。
        controller.seek(to: .nan, exact: true)
        XCTAssertEqual(driver.recordedSeeks.count, 4)
    }

    @MainActor
    func testMPVBackendIdlePlayGuardAndReloadPreservesRateAndDelays() async throws {
        final class StateRecordingDriver: MPVEngineDriver {
            var isDynamicLibraryAvailable: Bool { true }
            var unavailableReason: String? { nil }
            var lastRate: Float?
            var lastSubDelay: Double?
            var lastAudioDelay: Double?
            var pausedCalls: [Bool] = []
            func configure(_ configuration: MPVConfiguration) throws {}
            func attachMetalLayer(_ layer: CAMetalLayer) {}
            func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
                MPVLoadedMetadata(duration: 300.0, audioTracks: [], subtitleTracks: [])
            }
            func setPaused(_ paused: Bool) { pausedCalls.append(paused) }
            func seek(to seconds: Double, exact: Bool) {}
            func setRate(_ rate: Float) { lastRate = rate }
            func setAudioTrack(id: Int) {}
            func setSubtitleTrack(id: Int) {}
            func setSubtitleDelay(_ seconds: Double) { lastSubDelay = seconds }
            func setAudioDelay(_ seconds: Double) { lastAudioDelay = seconds }
            func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) { ([], false) }
            func queryCurrentTime() -> Double? { 0 }
            func queryDuration() -> Double? { 300.0 }
            func stop() {}
        }

        let driver = StateRecordingDriver()
        let backend = MPVBackend(driver: driver)
        // 空闲态调用 play() 不可误置为 playing。
        backend.play()
        XCTAssertEqual(backend.state, .idle)
        XCTAssertTrue(driver.pausedCalls.isEmpty)

        backend.setRate(1.75)
        backend.setSubtitleDelay(0.4)
        backend.setAudioDelay(-0.2)
        driver.lastRate = nil
        driver.lastSubDelay = nil
        driver.lastAudioDelay = nil

        try await backend.load(url: URL(fileURLWithPath: "/tmp/orbiray-reload.mkv"), startPosition: 0)
        XCTAssertEqual(driver.lastRate ?? 0, 1.75, accuracy: 0.001)
        XCTAssertEqual(driver.lastSubDelay ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(driver.lastAudioDelay ?? 0, -0.2, accuracy: 0.001)
    }

    func testSeekStepPreferencesMigratesLegacySkipKeyAndMirrorsOnSave() {
        let suiteName = "com.orbiray.tests.seek-prefs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Unable to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(15, forKey: SeekStepPreferences.legacySkipSecondsKey)
        let migrated = SeekStepPreferences.load(defaults: defaults)
        XCTAssertEqual(migrated.shortSeconds, 15, accuracy: 0.01)

        var updated = migrated
        updated.shortSeconds = 30
        updated.save(defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: SeekStepPreferences.legacySkipSecondsKey), 30)
        XCTAssertEqual(SeekStepPreferences.load(defaults: defaults).shortSeconds, 30, accuracy: 0.01)
    }
}
