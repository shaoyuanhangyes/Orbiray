import XCTest
@testable import PlatformHUD

final class PlatformHUDTests: XCTestCase {
    func testTimeAndRateFormatting() {
        XCTAssertEqual(PlaybackTimeFormatter.format(0), "00:00")
        XCTAssertEqual(PlaybackTimeFormatter.format(65), "01:05")
        XCTAssertEqual(PlaybackTimeFormatter.format(3661), "1:01:01")
        XCTAssertEqual(PlaybackTimeFormatter.formatRate(1.0), "1x")
        XCTAssertEqual(PlaybackTimeFormatter.formatRate(1.25), "1.25x")
    }

    func testIOSGestureStateMath() {
        var state = IOSHUDGestureState(brightness: 0.5, volume: 0.5)
        state.applyVerticalDrag(deltaY: -125, isLeftHalf: true)
        XCTAssertEqual(state.brightness, 1.0, accuracy: 0.01)
        state.applyVerticalDrag(deltaY: 125, isLeftHalf: false)
        XCTAssertEqual(state.volume, 0.0, accuracy: 0.01)

        state.applyHorizontalSeek(deltaX: 50, baseTime: 100, duration: 200)
        XCTAssertEqual(state.seekPreviewSeconds ?? 0, 120, accuracy: 0.01)
    }

    @MainActor
    func testFullScreenIdleDelayResetsWithoutChangingWindowedDelay() async throws {
        let controller = HUDVisibilityController(autoHideDelay: 2.5, fullScreenAutoHideDelay: 0.5)
        controller.reveal(isPlaying: true, isFullScreen: true)
        try await Task.sleep(for: .milliseconds(300))
        controller.reveal(isPlaying: true, isFullScreen: true)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(controller.isVisible)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(controller.isVisible)
        controller.reveal(isPlaying: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(controller.isVisible)
        // Paused fullscreen should never auto-hide HUD out from under the user.
        controller.reveal(isPlaying: false, isFullScreen: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(controller.isVisible)
        controller.hide()
    }

    @MainActor
    func testHUDVisibilityController() async throws {
        let controller = HUDVisibilityController(autoHideDelay: 0.5)
        XCTAssertTrue(controller.isVisible)
        controller.toggle(isPlaying: false)
        XCTAssertFalse(controller.isVisible)
        controller.reveal(isPlaying: false)
        XCTAssertTrue(controller.isVisible)

        // Mouse exit hides HUD even while paused
        controller.hideAfterMouseExit(delay: 0.05)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(controller.isVisible)

        // Interaction lock (scrubbing / track popover) prevents hiding
        controller.reveal(isPlaying: true, isFullScreen: true)
        controller.isInteractionLocked = true
        controller.hide()
        XCTAssertTrue(controller.isVisible)
        controller.isInteractionLocked = false
        controller.hide()
        XCTAssertFalse(controller.isVisible)
    }

    @MainActor
    func testHUDVisibilityReasonScopedInteractionLockDoesNotStompAcrossReasons() {
        let controller = HUDVisibilityController(autoHideDelay: 0.5)
        controller.reveal(isPlaying: true, isFullScreen: true)
        controller.setInteractionLocked(true, reason: "macHUD")
        controller.setInteractionLocked(true, reason: "signalPanel")
        XCTAssertTrue(controller.isInteractionLocked)

        // Unlocking one reason must NOT clear the lock held by another panel
        controller.setInteractionLocked(false, reason: "signalPanel")
        XCTAssertTrue(controller.isInteractionLocked)
        controller.hide()
        XCTAssertTrue(controller.isVisible)

        // Unlocking the final reason allows hiding again
        controller.setInteractionLocked(false, reason: "macHUD")
        XCTAssertFalse(controller.isInteractionLocked)
        controller.hide()
        XCTAssertFalse(controller.isVisible)
    }
}
