import XCTest
@testable import SharedUI

final class SharedUITests: XCTestCase {
    func testMediaSpecBadgesFormatting() {
        let badges = MediaSpecBadges(
            resolution: "4k",
            hdrType: "dolby_vision",
            videoCodec: "hevc",
            audioCodec: "atmos"
        )
        XCTAssertEqual(badges.badgeLabels, ["4K", "Dolby Vision", "HEVC", "Dolby Atmos"])
    }
}
