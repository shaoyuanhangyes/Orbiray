import XCTest
import VFSKit
@testable import OrbirayApp

private final class LibraryFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let data: String
        if request.httpMethod == "PROPFIND" {
            XCTAssertFalse(url.path.hasPrefix("/Unopened"), "Folder thumbnail triggered a directory request")
            data = """
            <D:multistatus xmlns:D="DAV:">
            <D:response><D:href>/Orbit.S01E01.mkv</D:href><D:propstat><D:prop><D:getcontentlength>1000</D:getcontentlength></D:prop></D:propstat></D:response>
            </D:multistatus>
            """
        } else { switch url.path {
        case let path where path.hasSuffix("/search/tv"):
            data = #"{"results":[{"id":123,"name":"Orbit","first_air_date":"2011-04-17"}]}"#
        case let path where path.hasSuffix("/tv/123"):
            data = #"{"name":"Orbit","first_air_date":"2011-04-17","poster_path":"/show.jpg"}"#
        case let path where path.contains("/season/"):
            data = #"{"air_date":"2011-04-01","episodes":[{"episode_number":1,"name":"Pilot"}]}"#
        case let path where path.hasSuffix("/show.jpg"): data = "POSTER"
        default: data = "{}"
        }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: request.httpMethod == "PROPFIND" ? 207 : 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class LibraryTests: XCTestCase {
    func testAutomaticScanResumeAndRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Media")
        let nested = folder.appendingPathComponent("Season 1")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for name in ["Orbit.S01E01.mkv", "Orbit.S01E02.mp4", "Orbit.S01E02.srt"] {
            try Data([1]).write(to: nested.appendingPathComponent(name))
        }
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: folder)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LibraryFixture.self]
        let state = OrbirayAppState(runtimeEnvironment: env, sessionConfiguration: config, skipAutoBootstrap: true)
        state.saveTMDBAPIKey("fixture")
        await state.addLocalFolderSource(folderURL: folder)
        for _ in 0..<300 where !state.scanningNetworkSourceIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(state.sourcesErrorMessage)
        XCTAssertEqual(state.galleryTitles.count, 1)
        let title = try XCTUnwrap(state.galleryTitles.first)
        XCTAssertNotNil(title.poster)
        XCTAssertEqual(title.seasons[1]?.count, 2)
        let file = try XCTUnwrap(title.seasons[1]?.first)
        let request = await state.prepareGalleryPlayback(file, sourceKey: title.sourceKey)
        let id = try XCTUnwrap(request?.itemId)
        await state.savePlaybackProgress(itemId: id, positionSec: 41, durationSec: 120)
        if let key = request?.playbackSessionId { await state.releasePlaybackSession(id: key) }
        let cold = OrbirayAppState(runtimeEnvironment: env, sessionConfiguration: config, skipAutoBootstrap: true)
        await cold.refreshSources()
        await cold.refreshGallery()
        XCTAssertEqual(cold.galleryTitles.count, 1)
        let resumed = await cold.prepareGalleryPlayback(file, sourceKey: title.sourceKey)
        XCTAssertEqual(resumed?.startPosition, 41)
        XCTAssertEqual(cold.watching.count, 1)
        if let key = resumed?.playbackSessionId { await cold.releasePlaybackSession(id: key) }
        let source = try XCTUnwrap(cold.sourceRows.first)
        await cold.deleteSource(sourceId: source.id)
        XCTAssertTrue(cold.galleryTitles.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testWebDAVWithoutAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LibraryFixture.self]
        let state = OrbirayAppState(runtimeEnvironment: env, sessionConfiguration: config, skipAutoBootstrap: true)
        state.saveTMDBAPIKey("fixture")
        let source = NetworkMediaSourceConfig(name: "Test", protocolKind: .webdav, host: "media.invalid")
        await state.saveNetworkSource(source, secret: nil)
        for _ in 0..<300 where !state.scanningNetworkSourceIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(state.sourcesErrorMessage)
        let title = try XCTUnwrap(state.galleryTitles.first)
        XCTAssertNotNil(title.poster)
        let entry = try XCTUnwrap(title.seasons[1]?.first)
        let request = await state.prepareGalleryPlayback(entry, sourceKey: title.sourceKey)
        XCTAssertEqual(request?.url.lastPathComponent, "Orbit.S01E01.mkv")
        if let key = request?.playbackSessionId { await state.releasePlaybackSession(id: key) }
        await state.openNetworkSource(source)
        XCTAssertEqual(state.remoteBrowserEntries.map(\.name), ["Orbit.S01E01.mkv"])
        for i in 1...8 {
            let folder = VFSEntry(name: "Unopened", relativePath: "Unopened\(i)", isDirectory: true, size: 0)
            _ = await state.loadRemoteFolderCardInfo(for: folder)
        }
        await state.closeRemoteBrowser()
        let offline = URLSessionConfiguration.ephemeral
        offline.protocolClasses = [OfflineFixture.self]
        let cold = OrbirayAppState(runtimeEnvironment: env, sessionConfiguration: offline, skipAutoBootstrap: true)
        await cold.reloadNetworkSources()
        await cold.refreshGallery()
        await cold.openNetworkSource(source)
        XCTAssertFalse(cold.isRemoteBrowserLoading)
        XCTAssertEqual(cold.remoteBrowserEntries.map(\.name), ["Orbit.S01E01.mkv"])
        await cold.closeRemoteBrowser()
        cold.rescanAll()
        for _ in 0..<300 where !cold.scanningNetworkSourceIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(cold.sourcesErrorMessage)
        XCTAssertEqual(cold.galleryTitles.count, 1)
        // An unreachable directory must not prevent preparing the cached video URL.
        let cached = await cold.prepareGalleryPlayback(entry, sourceKey: title.sourceKey)
        XCTAssertEqual(cached?.url.lastPathComponent, "Orbit.S01E01.mkv")
        let sessionID = try XCTUnwrap(cached?.playbackSessionId)
        let choices = await cold.playbackExternalSubtitles(for: sessionID)
        XCTAssertTrue(choices.isEmpty)
        await cold.releasePlaybackSession(id: sessionID)
        await cold.deleteNetworkSource(id: source.id)
        XCTAssertTrue(cold.galleryTitles.isEmpty)
    }
}

private final class OfflineFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
}
