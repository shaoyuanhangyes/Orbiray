import XCTest
import AVFoundation
import VFSKit
@testable import OrbirayApp

private actor TestMediaHandle: VFSFileHandle {
    let contentType = "video/mp4"
    let length: UInt64
    private let bytes: Data
    private let failAt: UInt64?
    private(set) var reads: [(UInt64, Int)] = []

    init(_ data: Data, failAt: UInt64? = nil) {
        bytes = data
        length = UInt64(data.count)
        self.failAt = failAt
    }

    func read(at offset: UInt64, length: Int) async throws -> Data {
        reads.append((offset, length))
        if let failAt, offset >= failAt { throw URLError(.networkConnectionLost) }
        return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + length))
    }

    func cancel() async {}
    func close() async {}
}

final class OfflineAcceptanceTests: XCTestCase {
    private func download(to engine: OfflineDownloadEngine, from file: any VFSFileHandle) async throws -> OfflineDownloadItem {
        let item = try await engine.enqueueOrResume(sourceId: "s", sourceKey: "key", relativePath: "season/01.mp4",
            filename: "01.mp4", title: "Episode 1", expectedSize: file.length, openHandle: { file })
        for _ in 0..<500 {
            if let current = await engine.item(sourceKey: item.sourceKey, relativePath: item.relativePath),
               current.state == .completed || current.state == .failed { return current }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.timedOut)
    }

    func testPartialDownloadSurvivesRestartAndKeepsSourceIsolation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data((0..<163849).map { UInt8($0 % 251) })
        let first = OfflineDownloadEngine(storageDirectory: root, chunkSize: 65536)
        let interrupted = try await download(to: first, from: TestMediaHandle(data, failAt: 65536))
        XCTAssertEqual(interrupted.state, .failed)
        XCTAssertEqual(interrupted.downloadedBytes, 65536)
        let unfinished = await first.completedFileURL(sourceKey: "key", relativePath: interrupted.relativePath)
        XCTAssertNil(unfinished)
        let cold = OfflineDownloadEngine(storageDirectory: root, chunkSize: 65536)
        let remote = TestMediaHandle(data)
        let ready = try await download(to: cold, from: remote)
        XCTAssertEqual(ready.state, .completed, ready.errorMessage ?? "")
        let reads = await remote.reads
        // A small validation probe is expected before resuming the payload.
        XCTAssertEqual(reads.first(where: { $0.1 > 4096 })?.0, 65536)
        let local = await cold.completedFileURL(sourceKey: "key", relativePath: ready.relativePath)
        let url = try XCTUnwrap(local)
        XCTAssertEqual(try Data(contentsOf: url), data)
        let other = await cold.completedFileURL(sourceKey: "other", relativePath: ready.relativePath)
        XCTAssertNil(other)
        await cold.delete(id: ready.id)
        let restored = OfflineDownloadEngine(storageDirectory: root)
        let items = await restored.allItems()
        XCTAssertTrue(items.isEmpty)
    }

    @MainActor
    func testWebDAVDownloadedVideoPlaysAfterRestartWithoutSource() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["ORBIRAY_TEST_DAV_PORT"].flatMap(Int.init),
              let folder = env["ORBIRAY_TEST_MEDIA_DIR"] else { throw XCTSkip("Requires local WebDAV fixture") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Orbit.S01E01.mp4"
        let original = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name))
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: .webdav, host: "127.0.0.1", port: port)
        let runtime = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let state = OrbirayAppState(runtimeEnvironment: runtime, skipAutoBootstrap: true)
        await state.saveNetworkSource(source, secret: nil)
        for _ in 0..<500 where !state.scanningNetworkSourceIDs.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let title = try XCTUnwrap(state.galleryTitles.first)
        let entry = try XCTUnwrap(title.seasons[1]?.first)
        state.toggleOfflineDownload(sourceKey: title.sourceKey, entry: entry)
        for _ in 0..<500 {
            if let item = state.offlineDownloads.first, item.state == .completed || item.state == .failed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let cold = OrbirayAppState(runtimeEnvironment: runtime, skipAutoBootstrap: true)
        await cold.refreshOfflineDownloads()
        let item = try XCTUnwrap(cold.offlineDownloads.first)
        XCTAssertEqual(item.state, .completed, item.errorMessage ?? "")
        let launch = await cold.prepareOfflinePlayback(item)
        let request = try XCTUnwrap(launch)
        XCTAssertTrue(request.url.isFileURL)
        XCTAssertEqual(request.itemId, state.playbackID(title.sourceKey, entry))
        XCTAssertEqual(try Data(contentsOf: request.url), original)
        // Decode from the restored file URL, without opening a new network session.
        XCTAssertNil(request.playbackSessionId)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: request.url))
        let frame = try await generator.image(at: .zero)
        XCTAssertGreaterThan(frame.image.width, 0)
        XCTAssertGreaterThan(frame.image.height, 0)
    }
}
