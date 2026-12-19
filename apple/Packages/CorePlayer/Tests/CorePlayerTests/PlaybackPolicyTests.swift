import XCTest
@testable import CorePlayer

final class PlaybackPolicyTests: XCTestCase {
    func testFilterPressureRequiresSustainedLoad() throws {
        var pressure = FilterPressure()
        var tuning = PlaybackTuning()
        tuning.denoise = true
        tuning.bass = 4
        for level in [98, 96, 30, 92, 99] {
            XCTAssertNil(pressure.reduce(tuning, utilization: level, drops: 0))
        }
        tuning.denoise = false
        var original = tuning
        original.denoise = true
        XCTAssertEqual(pressure.reduce(original, utilization: 98, drops: 0), tuning)
        for _ in 0..<2 { XCTAssertNil(pressure.reduce(tuning, utilization: nil, drops: 5)) }
        XCTAssertEqual(pressure.reduce(tuning, utilization: nil, drops: 5)?.scaler, "bilinear")
    }

    func testBlackFramesConfirmWithSoftwareBeforeStayingInFallback() {
        var check = BlackFrameCheck()
        for _ in 0..<2 { XCTAssertEqual(check.sample(black: true), .none) }
        check.interrupt()
        for _ in 0..<2 { XCTAssertEqual(check.sample(black: true), .none) }
        XCTAssertEqual(check.sample(black: true), .trySoftware)
        XCTAssertEqual(check.sample(black: true), .restoreHardware)
        for _ in 0..<6 { XCTAssertEqual(check.sample(black: true), .none) }
        XCTAssertEqual(check.sample(black: false), .none)
        for _ in 0..<2 { XCTAssertEqual(check.sample(black: true), .none) }
        XCTAssertEqual(check.sample(black: true), .trySoftware)
        XCTAssertEqual(check.sample(black: false), .keepSoftware)
    }

    func testRefreshMatching() {
        let modes = [60.0, 100, 120, 144]
        XCTAssertNil(RefreshPolicy.best(fps: 24, current: 144, choices: modes))
        XCTAssertEqual(RefreshPolicy.best(fps: 25, current: 144, choices: modes), 100)
        XCTAssertEqual(RefreshPolicy.best(fps: 60, current: 144, choices: modes), 120)
        XCTAssertEqual(RefreshPolicy.best(fps: 23.976, current: 60, choices: modes + [119.88]), 119.88)
        XCTAssertNil(RefreshPolicy.best(fps: 0, current: 144, choices: modes))
    }

    func testFiltersComposeAndReset() {
        var tuning = PlaybackTuning()
        XCTAssertEqual(tuning.audioGraph, "")
        tuning.compression = true
        tuning.normalize = true
        tuning.mid = -2
        for name in ["acompressor","dynaudnorm","equalizer=f=1000","alimiter"] {
            XCTAssertTrue(tuning.audioGraph.contains(name))
        }
        XCTAssertFalse(tuning.audioGraph.contains("f=8000"))
    }

    func testFormats() {
        XCTAssertTrue(PlaybackPolicy.needsSoftware(codec: "h264", format: "yuv420p10"))
        XCTAssertTrue(PlaybackPolicy.needsSoftware(codec: "vc1", format: "yuv420p"))
        XCTAssertTrue(PlaybackPolicy.needsSoftware(codec: "hevc", format: "yuv420p12"))
        XCTAssertFalse(PlaybackPolicy.needsSoftware(codec: "hevc", format: "p010"))
        XCTAssertFalse(PlaybackPolicy.needsSoftware(codec: "h264", format: "nv12"))
    }

    func testDiscTargets() throws {
        func target(_ path: String) throws -> String? { try PlaybackPolicy.disc(URL(fileURLWithPath: path)) }
        XCTAssertEqual(try target("/Disc A/BDMV/PLAYLIST/00042.mpls"), "bd://mpls/00042//Disc A")
        XCTAssertEqual(try target("/Disc A/BDMV/index.bdmv"), "bd://longest//Disc A")
        XCTAssertEqual(try target("/Disc A/BDMV"), "bd://longest//Disc A")
        XCTAssertEqual(try target("/Disc.iso"), "bd://longest//Disc.iso")
        XCTAssertThrowsError(try target("/Disc A/../foo.mpls"))
        XCTAssertNil(try target("/movie.mkv"))
    }

    func testRecoveryRequiresThreeConsecutiveActiveWindows() {
        var health = DecoderHealth()
        func tick(_ frames: Int, _ dropped: Int = 0, active: Bool = true) -> Bool {
            health.sample(eligible: active, rendered: frames, dropped: dropped, expected: 60)
        }
        XCTAssertFalse(tick(0))
        XCTAssertFalse(tick(0))
        XCTAssertFalse(tick(0, active: false))
        XCTAssertFalse(tick(0))
        XCTAssertFalse(tick(0))
        XCTAssertTrue(tick(0))
        XCTAssertFalse(tick(59, 1))
        XCTAssertFalse(tick(30, 30))
        XCTAssertFalse(tick(30, 30))
        XCTAssertTrue(tick(30, 30))
    }
}
