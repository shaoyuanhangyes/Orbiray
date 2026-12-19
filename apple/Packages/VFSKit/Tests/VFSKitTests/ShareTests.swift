import XCTest
@testable import VFSKit

final class ShareTests: XCTestCase {
    func testBonjourService() throws {
        let dav = try XCTUnwrap(AdvertisedShare(name: "demo", host: "demo.local.", port: 5006, type: "_webdavs._tcp.", path: "/dav"))
        let config = dav.source(username: "demo", directory: "Media/Films")
        XCTAssertEqual(config.rootPath, "dav/Media/Films")
        XCTAssertTrue(config.useHTTPS)
        XCTAssertEqual(config.port, 5006)
        XCTAssertEqual(config.host, "demo.local")
        XCTAssertNil(AdvertisedShare(name: "demo", host: "example.com", port: 445, type: "_smb._tcp."))
    }

    func testShareFixture() async throws {
        guard let port = ProcessInfo.processInfo.environment["ORBIRAY_TEST_SHARE_PORT"].flatMap(Int.init) else { throw XCTSkip("Local SMB fixture not running") }
        let list = try await DynamicLibSMB2Client.sharedFolders(host: "127.0.0.1", port: port, credentials: SMBCredentials(username: "guest", password: ""))
        XCTAssertTrue(list.map { $0.uppercased() }.contains("ORBIRAYDEMO"))
        XCTAssertFalse(list.contains("IPC$"))
        let share = try XCTUnwrap(list.first { $0.uppercased() == "ORBIRAYDEMO" })
        let config = NetworkMediaSourceConfig(name: "demo", protocolKind: .smb, host: "127.0.0.1",
                                              port: port, shareName: share, username: "guest")
        let session = NetworkSourceSession(config: config, secret: NetworkSourceSecret(password: ""))
        let entries = try await session.listDirectory()
        await session.disconnect()
        XCTAssertFalse(entries.isEmpty)
    }
}
