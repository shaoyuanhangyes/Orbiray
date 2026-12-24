import XCTest
import SharedUI
import VFSKit

private final class SubtitleFixture: URLProtocol {
    static let subtitle = "1\n00:00:00,000 --> 00:00:02,000\n中文字幕\n"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let text: String
        let key = request.value(forHTTPHeaderField: "Api-Key")
        XCTAssertFalse(url.absoluteString.contains("fixture-key"))
        switch url.path {
        case "/api/v1/subtitles":
            XCTAssertEqual(key, "fixture-key")
            let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(params.contains(.init(name: "episode_number", value: "4")))
            XCTAssertTrue(params.contains(.init(name: "season_number", value: "2")))
            text = """
            {"data":[
              {"attributes":{"language":"zh-cn","files":[{"file_id":13,"file_name":"wrong.srt"}],"feature_details":{"season_number":2,"episode_number":3},"download_count":9000}},
              {"attributes":{"language":"zh-tw","files":[{"file_id":14,"file_name":"traditional.srt"}],"feature_details":{"season_number":2,"episode_number":4},"download_count":3}},
              {"attributes":{"language":"zh-cn","files":[{"file_id":15,"file_name":"simplified.srt"}],"feature_details":{"season_number":2,"episode_number":4},"download_count":2}}
            ]}
            """
        case "/api/v1/download":
            XCTAssertEqual(key, "fixture-key")
            XCTAssertEqual(request.httpMethod, "POST")
            text = #"{"link":"https://files.invalid/fixture.srt","file_name":"../episode.srt"}"#
        case "/fixture.srt":
            XCTAssertNil(key)
            text = Self.subtitle
        default:
            XCTFail("Unexpected subtitle request")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class TestCloud: KeyValueSyncBacking, @unchecked Sendable {
    var stored: Data?
    var calls = 0
    func readData(forKey key: String) -> Data? { calls += 1; return stored }
    func writeData(_ data: Data, forKey key: String) { calls += 1; stored = data }
    func synchronize() -> Bool { calls += 1; return true }
}

final class SubtitleAndCloudAcceptanceTests: XCTestCase {
    func testEpisodeFilterAndDownloadAreScopedToMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SubtitleFixture.self]
        let service = OnlineSubtitleService(cacheDirectory: root, urlSession: URLSession(configuration: cfg))
        let missing = await service.search(query: "Orbit", apiKey: nil)
        XCTAssertTrue(missing.results.isEmpty)
        XCTAssertNotNil(missing.message)
        let report = await service.search(query: "Orbit", season: 2, episode: 4, apiKey: "fixture-key")
        XCTAssertEqual(report.results.map(\.fileId), [15, 14])
        let result = try XCTUnwrap(report.results.first { $0.fileId == 15 })
        let a = try await service.download(result: result, mediaKey: "a", apiKey: "fixture-key")
        let b = try await service.download(result: result, mediaKey: "b", apiKey: "fixture-key")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), SubtitleFixture.subtitle)
    }

    func testSyncIsOptInAndOlderPositionCannotOverwriteNewerOne() throws {
        let backing = TestCloud()
        let first = ICloudSyncCoordinator(backing: backing, isEntitlementAvailable: true)
        let second = ICloudSyncCoordinator(backing: backing, enabled: true, isEntitlementAvailable: true)
        let earlier = EpisodeProgressSnapshot(seconds: 10, duration: 120, updated: Date(timeIntervalSince1970: 10))
        let newer = EpisodeProgressSnapshot(seconds: 75, duration: 120, updated: Date(timeIntervalSince1970: 20))
        let local = CloudSyncPayload(progress: ["episode": earlier])
        XCTAssertFalse(first.push(local: local).pushed)
        XCTAssertFalse(first.pullAndMerge(local: local).synced)
        XCTAssertEqual(backing.calls, 0)
        XCTAssertTrue(second.push(local: CloudSyncPayload(progress: ["episode": newer])).pushed)
        first.setEnabled(true)
        XCTAssertEqual(first.pullAndMerge(local: local).merged.progress["episode"], newer)
        XCTAssertEqual(first.push(local: local).merged.progress["episode"], newer)
    }

    func testCloudIdentityIsStableWithoutSourceUUIDAndExcludesServers() throws {
        let one = NetworkMediaSourceConfig(name: "NAS", protocolKind: .webdav, host: "demo.invalid")
        var two = NetworkMediaSourceConfig(name: "Videos", protocolKind: .webdav, host: "DEMO.invalid")
        XCTAssertNotEqual(one.id, two.id)
        let path = "Series/Orbit.S01E01.mp4"
        let key = try XCTUnwrap(CrossDeviceSyncKey.episodeKey(for: one, relativePath: path))
        XCTAssertEqual(key, CrossDeviceSyncKey.episodeKey(for: two, relativePath: path))
        two.rootPath = "Other"
        XCTAssertNotEqual(key, CrossDeviceSyncKey.episodeKey(for: two, relativePath: path))
        for kind in [VFSProtocolKind.emby, .plex, .jellyfin] {
            two.protocolKind = kind
            XCTAssertNil(CrossDeviceSyncKey.episodeKey(for: two, relativePath: path))
        }
        let fake = TestCloud()
        let unavailable = ICloudSyncCoordinator(backing: fake, enabled: true, isEntitlementAvailable: false)
        XCTAssertFalse(unavailable.push(local: CloudSyncPayload()).pushed)
        XCTAssertEqual(fake.calls, 0)
    }
}
