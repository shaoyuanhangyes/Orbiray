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

    func configure(_ configuration: MPVConfiguration) throws {
        configured = configuration
    }

    func attachMetalLayer(_ layer: CAMetalLayer) {}

    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        if shouldFailLoad {
            throw PlayerError.loadFailed("Simulated MPV load failure")
        }
        loadedURL = url
        loadedStartPosition = startPosition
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
    func seek(to seconds: Double, exact: Bool) { lastSeek = (seconds, exact) }
    func setRate(_ rate: Float) { self.rate = rate }
    func setAudioTrack(id: Int) { selectedAudioId = id }
    func setSubtitleTrack(id: Int) { selectedSubId = id }
    func setSubtitleDelay(_ seconds: Double) { subtitleDelay = seconds }
    func setAudioDelay(_ seconds: Double) { audioDelay = seconds }
    func addExternalSubtitle(url: URL) { addedExternalSubtitles.append(url) }
    func stop() { paused = true }
}

final class CorePlayerTests: XCTestCase {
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
        XCTAssertEqual(mpv.subtitleDelay, 0.4)
        XCTAssertEqual(mpv.audioDelay, -0.1)

        mpv.pause()
        XCTAssertEqual(mpv.state, .paused)
        mpv.stop()
        XCTAssertEqual(mpv.state, .idle)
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
