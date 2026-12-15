import Foundation
import XCTest
@testable import NetworkClient

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class NetworkClientTests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func readBodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    func testAuthSourcesFilesAndProgressContract() async throws {
        var capturedPaths: [String] = []
        var capturedAuthHeaders: [String?] = []
        var capturedPayloads: [String: [String: Any]] = [:]

        MockURLProtocol.handler = { [weak self] request in
            let url = try XCTUnwrap(request.url)
            let method = request.httpMethod ?? "GET"
            let key = "\(method) \(url.path)"
            capturedPaths.append(key)
            capturedAuthHeaders.append(request.value(forHTTPHeaderField: "Authorization"))

            let bodyData = self?.readBodyData(from: request) ?? Data()
            if !bodyData.isEmpty,
               let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                capturedPayloads[key] = obj
            }

            let resp: (Int, Any)
            switch key {
            case "POST /api/v1/auth/login":
                resp = (200, [
                    "access_token": "tok_abc",
                    "refresh_token": "ref_xyz",
                    "expires_in": 3600,
                    "user_id": "usr_1"
                ])
            case "POST /api/v1/sources":
                resp = (200, [
                    "id": "src_1",
                    "name": "Living Room NAS",
                    "protocol": "smb",
                    "host": "192.168.1.10",
                    "port": 445,
                    "root_path": "/media",
                    "created_at": 1797266400
                ])
            case "GET /api/v1/sources":
                resp = (200, [[
                    "id": "src_1",
                    "name": "Living Room NAS",
                    "protocol": "smb",
                    "host": "192.168.1.10",
                    "port": 445,
                    "root_path": "/media",
                    "created_at": 1797266400
                ]])
            case "POST /api/v1/sources/src_1/files":
                resp = (200, [
                    "id": "item_42",
                    "source_id": "src_1",
                    "relative_path": "Movies/Interstellar.mkv"
                ])
            case "PUT /api/v1/progress/item_42":
                resp = (200, [
                    "item_id": "item_42",
                    "position_sec": 900.5,
                    "duration_sec": 10140.0,
                    "is_watched": false,
                    "selected_audio_track": 1,
                    "selected_sub_track": 2,
                    "revision": 1,
                    "updated_at": 1797266500
                ])
            case "GET /api/v1/progress/item_42":
                resp = (200, [
                    "item_id": "item_42",
                    "position_sec": 900.5,
                    "duration_sec": 10140.0,
                    "is_watched": false,
                    "selected_audio_track": 1,
                    "selected_sub_track": 2,
                    "revision": 1,
                    "updated_at": 1797266500
                ])
            default:
                resp = (404, ["error": "not found"])
            }

            let data = try JSONSerialization.data(withJSONObject: resp.1)
            let http = HTTPURLResponse(url: url, statusCode: resp.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (http, data)
        }

        let client = OrbirayAPIClient(session: makeMockSession())

        let auth = try await client.login(username: "alice", password: "pw")
        XCTAssertEqual(auth.accessToken, "tok_abc")
        XCTAssertEqual(auth.userId, "usr_1")

        let createdSource = try await client.createSource(
            MediaSourcePayload(name: "Living Room NAS", protocol: "smb", host: "192.168.1.10", port: 445, rootPath: "/media")
        )
        XCTAssertEqual(createdSource.id, "src_1")
        XCTAssertNil(capturedPayloads["POST /api/v1/sources"]?["password"])

        let sources = try await client.listSources()
        XCTAssertEqual(sources.count, 1)

        let reg = try await client.registerSourceFile(sourceId: "src_1", relativePath: "Movies/Interstellar.mkv")
        XCTAssertEqual(reg.id, "item_42")
        XCTAssertEqual(capturedPayloads["POST /api/v1/sources/src_1/files"]?["relative_path"] as? String, "Movies/Interstellar.mkv")

        let eventUUID = UUID().uuidString.lowercased()
        let updated = try await client.putProgress(
            itemId: "item_42",
            request: UpdatePlaybackProgressRequest(
                positionSec: 900.5,
                durationSec: 10140.0,
                isWatched: false,
                selectedAudioTrack: 1,
                selectedSubTrack: 2,
                baseRevision: 0,
                eventId: eventUUID
            )
        )
        XCTAssertEqual(updated.revision, 1)
        XCTAssertEqual(capturedPayloads["PUT /api/v1/progress/item_42"]?["base_revision"] as? Int, 0)
        XCTAssertEqual(capturedPayloads["PUT /api/v1/progress/item_42"]?["event_id"] as? String, eventUUID)

        let fetched = try await client.getProgress(itemId: "item_42")
        XCTAssertEqual(fetched.positionSec, 900.5)

        XCTAssertEqual(capturedAuthHeaders.first ?? nil, nil)
        XCTAssertEqual(capturedAuthHeaders.last ?? nil, "Bearer tok_abc")
        XCTAssertEqual(capturedPaths.count, 6)
    }

    func testOfflineProgressQueuePreservesLocalRecordOn409Conflict() async throws {
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let serverLatest: [String: Any] = [
                "item_id": "item_99",
                "position_sec": 1200.0,
                "duration_sec": 3600.0,
                "is_watched": false,
                "revision": 5,
                "updated_at": 1797266900
            ]
            let data = try JSONSerialization.data(withJSONObject: serverLatest)
            let http = HTTPURLResponse(url: url, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (http, data)
        }

        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-queue-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }

        let client = OrbirayAPIClient(session: makeMockSession(), accessToken: "tok_123")
        let queue = OfflineProgressQueue(storageURL: storeURL)
        let staleEvent = PendingProgressEvent(
            itemId: "item_99",
            positionSec: 300,
            durationSec: 3600,
            isWatched: false,
            baseRevision: 2
        )

        await queue.enqueue(staleEvent)
        // Duplicate event_id should be ignored idempotently
        await queue.enqueue(staleEvent)
        let pendingBefore = await queue.allPendingEvents()
        XCTAssertEqual(pendingBefore.count, 1)

        let summary = await queue.flush(using: client)
        XCTAssertEqual(summary.conflictCount, 1)
        XCTAssertEqual(summary.syncedCount, 0)

        let conflicts = await queue.allConflicts()
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.localEvent.positionSec, 300)
        XCTAssertEqual(conflicts.first?.serverProgress?.revision, 5)

        let rev = await queue.knownRevision(for: "item_99")
        XCTAssertEqual(rev, 5)
    }

    func testOfflineProgressQueueReentrancyPreservesNewEventsAndPreventsConcurrentFlush() async throws {
        actor SlowClient: OrbirayAPIClientProtocol {
            var putCallCount = 0
            func setAccessToken(_ token: String?) async {}
            func register(username: String, password: String) async throws -> AuthTokenResponse { fatalError() }
            func login(username: String, password: String) async throws -> AuthTokenResponse { fatalError() }
            func listSources() async throws -> [MediaSourceDTO] { [] }
            func createSource(_ payload: MediaSourcePayload) async throws -> MediaSourceDTO { fatalError() }
            func updateSource(id: String, payload: MediaSourcePayload) async throws -> MediaSourceDTO { fatalError() }
            func deleteSource(id: String) async throws {}
            func registerSourceFile(sourceId: String, relativePath: String) async throws -> RegisteredSourceFileDTO { fatalError() }
            func getProgress(itemId: String) async throws -> PlaybackProgressDTO { fatalError() }
            func putProgress(itemId: String, request: UpdatePlaybackProgressRequest) async throws -> PlaybackProgressDTO {
                putCallCount += 1
                try await Task.sleep(nanoseconds: 120_000_000)
                return PlaybackProgressDTO(
                    itemId: itemId,
                    positionSec: request.positionSec,
                    durationSec: request.durationSec,
                    isWatched: request.isWatched,
                    selectedAudioTrack: request.selectedAudioTrack,
                    selectedSubTrack: request.selectedSubTrack,
                    revision: request.baseRevision + 1,
                    updatedAt: 1797267000
                )
            }
        }

        let client = SlowClient()
        let queue = OfflineProgressQueue()
        let first = PendingProgressEvent(itemId: "item_1", eventId: "evt_1", positionSec: 10, durationSec: 100, isWatched: false, baseRevision: 0)
        let second = PendingProgressEvent(itemId: "item_1", eventId: "evt_2", positionSec: 25, durationSec: 100, isWatched: false, baseRevision: 1)

        await queue.enqueue(first)

        async let flush1 = queue.flush(using: client)
        try await Task.sleep(nanoseconds: 25_000_000)
        // Enqueue a new event while flush1 is suspended at await, and attempt a concurrent flush
        await queue.enqueue(second)
        let concurrentFlush = await queue.flush(using: client)
        let result1 = await flush1

        XCTAssertEqual(result1.syncedCount, 1)
        XCTAssertEqual(concurrentFlush.syncedCount, 0)

        let remaining = await queue.allPendingEvents()
        XCTAssertEqual(remaining.map(\.eventId), ["evt_2"])

        let calls = await client.putCallCount
        XCTAssertEqual(calls, 1)

        let result2 = await queue.flush(using: client)
        XCTAssertEqual(result2.syncedCount, 1)
        let remainingAfterSecondFlush = await queue.allPendingEvents()
        XCTAssertTrue(remainingAfterSecondFlush.isEmpty)
    }

    func testM2ScanLibraryTMDBAndWebSocketSyncContract() async throws {
        var capturedQuery: String?

        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let method = request.httpMethod ?? "GET"
            let key = "\(method) \(url.path)"
            if key == "GET /api/v1/library/home" {
                capturedQuery = url.query
            }

            let resp: (Int, Any)
            switch key {
            case "POST /api/v1/sources/src_1/scan":
                resp = (200, ["added": 2, "updated": 0, "unchanged": 0, "skipped": 0, "warnings": 0])
            case "GET /api/v1/library/home":
                let card: [String: Any] = [
                    "id": "lib_1", "source_id": "src_1", "file_id": "file_1",
                    "relative_path": "Example/Example.S01E01.mkv", "media_type": "tv_show",
                    "title": "Example", "updated_at": 1797268000, "metadata_source": "nfo",
                    "season_number": 1, "episode_number": 1, "episode_title": "Pilot"
                ]
                resp = (200, [
                    "continue_watching": [card], "recently_added": [card],
                    "movies": [], "tv_shows": [card]
                ])
            case "GET /api/v1/library/items/lib_1":
                let ep: [String: Any] = [
                    "id": "lib_1", "source_id": "src_1", "file_id": "file_1",
                    "relative_path": "Example/Example.S01E01.mkv", "media_type": "tv_show",
                    "title": "Example", "updated_at": 1797268000, "season_number": 1, "episode_number": 1
                ]
                resp = (200, [
                    "id": "lib_1", "source_id": "src_1", "file_id": "file_1",
                    "relative_path": "Example/Example.S01E01.mkv", "media_type": "tv_show",
                    "title": "Example", "updated_at": 1797268000, "files": [ep]
                ])
            case "GET /api/v1/proxy/tmdb/search":
                resp = (200, [
                    "cached": true, "stale": false,
                    "results": [[
                        "title": "Example", "tmdb_id": 12345, "media_type": "tv_show", "release_year": 2024
                    ]]
                ])
            default:
                resp = (404, ["error": "not found"])
            }
            let data = try JSONSerialization.data(withJSONObject: resp.1)
            let http = HTTPURLResponse(url: url, statusCode: resp.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (http, data)
        }

        let client = OrbirayAPIClient(session: makeMockSession(), accessToken: "tok_m2")
        let scanRes = try await client.scanSourceBatched(
            id: "src_1",
            files: [ScanFilePayload(relativePath: "Example/Example.S01E01.mkv", sizeBytes: 1024, modifiedAt: 1797268000, posterPath: "Example/poster.jpg")]
        )
        XCTAssertEqual(scanRes.added, 2)

        let home = try await client.getLibraryHome(offset: 10, limit: 25)
        XCTAssertEqual(capturedQuery, "offset=10&limit=25")
        XCTAssertEqual(home.tvShows.first?.metadataSource, "nfo")
        XCTAssertEqual(home.tvShows.first?.episodeTitle, "Pilot")

        let detail = try await client.getLibraryItem(id: "lib_1")
        XCTAssertEqual(detail.files.first?.fileId, "file_1")

        let tmdb = try await client.searchTMDB(query: "Example")
        XCTAssertTrue(tmdb.cached)
        XCTAssertEqual(tmdb.results.first?.tmdbId, 12345)

        // Verify WS URL builder & SyncEventMessage decoding (including explicit since=0 and reset cursor rewind)
        let initialWS = try SyncWebSocketClient.makeWebSocketURL(baseURL: OrbirayAPIClient.defaultBaseURL, since: nil)
        XCTAssertEqual(initialWS.absoluteString, "ws://127.0.0.1:8787/api/v1/ws/sync")
        let explicitZeroWS = try SyncWebSocketClient.makeWebSocketURL(baseURL: OrbirayAPIClient.defaultBaseURL, since: 0)
        XCTAssertEqual(explicitZeroWS.absoluteString, "ws://127.0.0.1:8787/api/v1/ws/sync?since=0")
        let resumeWS = try SyncWebSocketClient.makeWebSocketURL(baseURL: OrbirayAPIClient.defaultBaseURL, since: 42)
        XCTAssertEqual(resumeWS.absoluteString, "ws://127.0.0.1:8787/api/v1/ws/sync?since=42")

        let json = Data(#"{"type":"progress_changed","cursor":43,"item_id":"file_1","revision":7}"#.utf8)
        let event = try JSONDecoder().decode(SyncEventMessage.self, from: json)
        XCTAssertEqual(event.type, .progressChanged)
        XCTAssertEqual(event.cursor, 43)
        XCTAssertEqual(event.itemId, "file_1")
        XCTAssertEqual(event.revision, 7)

        let syncClient = SyncWebSocketClient()
        await syncClient.applyIncomingEvent(event)
        let afterProgress = await syncClient.lastProcessedCursor
        XCTAssertEqual(afterProgress, 43)
        // Reset may carry a smaller cursor (e.g. after DB restore) and must rewind cursor
        await syncClient.applyIncomingEvent(SyncEventMessage(type: .reset, cursor: 5))
        let afterReset = await syncClient.lastProcessedCursor
        XCTAssertEqual(afterReset, 5)
    }

    func testOfflineProgressQueueSurfaces401WithoutDroppingPendingEventsAndFileTokenStore() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-authstore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = FileAuthTokenStore(fileURL: tmpDir.appendingPathComponent("session.json"))
        XCTAssertNil(try store.load())
        let session = StoredAuthSession(userId: "u_1", username: "alice", refreshToken: "ref_tok", serverBaseURL: "http://127.0.0.1:8787/api/v1")
        try store.save(session)
        XCTAssertEqual(try store.load(), session)
        try store.clear()
        XCTAssertNil(try store.load())

        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let http = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (http, Data(#"{"error":"expired"}"#.utf8))
        }

        let client = OrbirayAPIClient(session: makeMockSession(), accessToken: "expired_tok")
        let queue = OfflineProgressQueue()
        let ev = PendingProgressEvent(itemId: "file_1", eventId: "evt_401", positionSec: 950, durationSec: 3600, isWatched: false, baseRevision: 1)
        await queue.enqueue(ev)

        let summary = await queue.flush(using: client)
        XCTAssertTrue(summary.encounteredUnauthorized)
        XCTAssertEqual(summary.syncedCount, 0)
        XCTAssertEqual(summary.deferredCount, 1)
        let pending = await queue.allPendingEvents()
        XCTAssertEqual(pending.map(\.eventId), ["evt_401"])
    }
}
