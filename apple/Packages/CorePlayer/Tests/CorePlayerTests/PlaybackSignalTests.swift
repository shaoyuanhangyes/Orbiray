import XCTest
@testable import CorePlayer

final class PlaybackSignalTests: XCTestCase {
    func testDolbyProfileTakesPrecedenceOverBaseLayer() {
        XCTAssertEqual(PlaybackSignal.range(gamma: "pq", primaries: "bt.2020", dolby: "Profile 8"), "Dolby Vision · Profile 8")
        XCTAssertEqual(PlaybackSignal.range(gamma: "pq", primaries: "bt.2020", dolby: nil), "HDR PQ · BT.2020")
        XCTAssertEqual(PlaybackSignal.range(gamma: "bt.1886", primaries: "bt.709", dolby: nil), "SDR · BT.709")
        XCTAssertEqual(PlaybackSignal.range(gamma: "hlg", primaries: nil, dolby: nil), "HDR HLG")
    }

    func testAudioDoesNotInferObjectMetadata() {
        XCTAssertEqual(PlaybackSignal.codec("eac3"), "Dolby Digital Plus")
        XCTAssertEqual(PlaybackSignal.codec("truehd"), "Dolby TrueHD")
        XCTAssertEqual(PlaybackSignal.codec("dts"), "DTS")
        XCTAssertEqual(PlaybackSignal.codec("dts", profile: "DTS-HD MA"), "DTS-HD MA")
        XCTAssertEqual(PlaybackSignal.codec("truehd", profile: "Dolby TrueHD + Dolby Atmos"), "Dolby TrueHD + Dolby Atmos")
    }

    func testPGSDisplaySetAndTruncatedPackets() throws {
        let header = Data([0x50,0x47, 0,1,0x5f,0x90, 0,0,0,0])
        let pcs = Data([0x16,0,11, 2,128,1,104,16,0,1,0,0,0,0])
        let end = Data([0x80,0,0])
        let sup = header + pcs + header + end
        let result = try PGSSubtitle.wrap(sup)
        XCTAssertNotNil(result.range(of: Data("S_HDMV/PGS".utf8)))
        XCTAssertNotNil(result.range(of: Data([0xe7,0x84,0,0,3,0xe8])))
        XCTAssertTrue(result.suffix(pcs.count + end.count) == pcs + end)
        for length in 0..<sup.count {
            XCTAssertThrowsError(try PGSSubtitle.wrap(sup.prefix(length)))
        }
    }
}
