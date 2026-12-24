import XCTest
@testable import VFSKit

final class NetworkDiscTests: XCTestCase {
    func testDiscRandomAccess() async throws {
        guard let path = ProcessInfo.processInfo.environment["ORBIRAY_TEST_DISC"] else { throw XCTSkip("Supply generated disc fixture") }
        try await verify(LocalVFS(rootURL: URL(fileURLWithPath: path)))
    }

    func testLoopbackWebDAV() async throws {
        guard ProcessInfo.processInfo.environment["ORBIRAY_TEST_DISC_NETWORK"] == "1" else { throw XCTSkip() }
        try await verify(WebDAVVFS(baseURL: URL(string: "http://127.0.0.1:19634/")!))
    }

    func testLoopbackSMB() async throws {
        guard ProcessInfo.processInfo.environment["ORBIRAY_TEST_DISC_NETWORK"] == "1" else { throw XCTSkip() }
        let smb = SMBVFS(endpoint: SMBEndpoint(host: "127.0.0.1", port: 19635, share: "fixture"),
                         credentials: SMBCredentials(username: "guest", password: ""))
        try await verify(smb)
        await smb.disconnect()
    }

    private func verify(_ local: any VFSFileSystem) async throws {
        for name in ["disc.iso","Disc/BDMV/index.bdmv","Disc/BDMV/PLAYLIST/00001.mpls"] {
            print("fixture", local.protocolKind, name)
            let handle = try await NetworkDisc.open(vfs: local, path: name)
            let start = try await handle.read(at: 0, length: 32768)
            XCTAssertGreaterThan(start.count, 2048)
            XCTAssertEqual(start[4], 0x47)
            let slice = try await handle.read(at: 1000, length: 2500)
            XCTAssertEqual(slice, start.subdata(in: 1000..<3500))
            let proxy = LocalHTTPStreamProxy()
            let registration = try await proxy.register(handle: handle, filename: "main.m2ts")
            var request = URLRequest(url: registration.url)
            request.setValue("bytes=0-32767", forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
            XCTAssertEqual(data, start)
            await proxy.stop()
            await handle.close()
        }
    }
}

extension NetworkDiscTests {
    func testExtensionlessMediaHints() {
        for (mime, expected) in [("VIDEO/X-MATROSKA; charset=binary", "mkv"),
                                 ("application/x-matroska", "mkv"), ("video/webm", "webm"),
                                 ("video/mp4", "mp4"), ("application/vnd.apple.mpegurl", "m3u8")] {
            let entry = VFSEntry(name: "stream", relativePath: "stream", isDirectory: false,
                                 size: 0, contentType: mime)
            XCTAssertEqual(entry.mediaContainer, expected)
            XCTAssertTrue(entry.isPlayableVideo)
        }
    }
}

extension NetworkDiscTests {
    func testPlaybackIssuesAreScopedAndRedacted() {
        XCTAssertEqual(PlaybackIssue.classify(VFSError.permissionDenied("hidden")), .authentication)
        XCTAssertEqual(PlaybackIssue.classify("WebDAV HTTP 401"), .authentication)
        XCTAssertEqual(PlaybackIssue.classify("HTTP 403"), .authentication)
        XCTAssertNil(PlaybackIssue.classify("mpv failed to load Episode401.mkv"))
        XCTAssertEqual(PlaybackIssue.classify(URLError(.timedOut)), .timeout)
        XCTAssertEqual(PlaybackIssue.classify("Video decoder failed"), .decoding)
        XCTAssertNil(PlaybackIssue.classify(URLError(.cancelled)))
        let store = StreamIssues()
        store.record(.timeout, token: "first")
        let first = URL(string: "http://127.0.0.1:1234/stream/first/file")
        XCTAssertEqual(store.issue(for: first), .timeout)
        XCTAssertNil(store.issue(for: URL(string: "http://127.0.0.1:1234/stream/second/file")))
        XCTAssertNil(store.issue(for: URL(string: "https://example.com/stream/first/file")))
        store.record(nil, token: "first")
        XCTAssertNil(store.issue(for: first))
    }
}
