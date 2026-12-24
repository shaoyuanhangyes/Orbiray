import Foundation
import SharedUI
import XCTest
import VFSKit
@testable import OrbirayApp

// The ephemeral session intercepts every request, including unexpected endpoints.
private final class ServerSyncStub: URLProtocol {
    struct Call {
        let route: String
        let query: [URLQueryItem]
        let body: Data
        let token: String?

        func parameter(_ name: String) -> String? {
            query.first { $0.name == name }?.value
        }

        func payload() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
    }

    final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String: [Call]] = [:]

        func record(_ call: Call, host: String) {
            lock.lock()
            defer { lock.unlock() }
            calls[host, default: []].append(call)
        }

        func take(_ host: String) -> [Call] {
            lock.lock()
            defer { lock.unlock() }
            return calls.removeValue(forKey: host) ?? []
        }
    }

    static let journal = Journal()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func readBody() -> Data {
        if let body = request.httpBody { return body }
        guard let input = request.httpBodyStream else { return Data() }
        input.open()
        defer { input.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = input.read(&buffer, maxLength: 1024)
            if count <= 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host, host.hasSuffix(".invalid") else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let route = "\(request.httpMethod ?? "") \(url.path)"
        let tokenHeader = host.contains(".plex.") ? "X-Plex-Token" : "X-Emby-Token"
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        Self.journal.record(Call(route: route, query: query, body: readBody(),
                                 token: request.value(forHTTPHeaderField: tokenHeader)), host: host)
        let (status, json) = response(for: route, host: host)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func response(for route: String, host: String) -> (Int, String) {
        switch route {
        case "GET /Users/Me":
            return (200, host.hasPrefix("missing.") ? #"{"Id":" "}"# : #"{"Id":"viewer"}"#)
        case "GET /myplex/account":
            return (200, host.hasPrefix("missing.") ? "{}" : #"{"MyPlex":{"username":"viewer"}}"#)
        case "POST /Users/AuthenticateByName":
            return (200, #"{"AccessToken":"stub-token","User":{"Id":"viewer"}}"#)
        default: break
        }
        if host.hasPrefix("unauthorized.") { return (401, "{}") }
        if host.hasPrefix("forbidden.") { return (403, "{}") }
        switch route {
        case "GET /Users/viewer/Items/43":
            if host.hasPrefix("unknown-duration.") {
                return (200, #"{"UserData":{"PlaybackPositionTicks":122500000,"Played":false}}"#)
            }
            return (200, #"{"RunTimeTicks":1000000000,"UserData":{"PlaybackPositionTicks":122500000,"Played":false,"LastPlayedDate":"2025-02-01T23:13:10.000Z"}}"#)
        case "GET /library/sections/9/all":
            return (200, #"{"MediaContainer":{"Metadata":[{"ratingKey":"43","title":"Orbit","type":"movie","Media":[{"Part":[{"key":"/library/parts/88/file.mkv","size":1024,"container":"mkv"}]}]}]}}"#)
        case "GET /library/metadata/43":
            return (200, #"{"MediaContainer":{"Metadata":[{"ratingKey":"43","viewOffset":12250,"duration":100000,"viewCount":1,"lastViewedAt":1750000000}]}}"#)
        case "POST /Sessions/Playing", "POST /Sessions/Playing/Progress", "POST /Sessions/Playing/Stopped",
             "POST /Users/viewer/PlayedItems/43", "POST /Users/another/PlayedItems/43",
             "DELETE /Users/viewer/PlayedItems/43", "GET /:/timeline", "GET /:/scrobble", "GET /:/unscrobble":
            return (200, "{}")
        default: return (404, "{}")
        }
    }
}

@MainActor
final class ServerSyncAcceptanceTests: XCTestCase {
    private let servers: [VFSProtocolKind] = [.emby, .jellyfin, .plex]

    private func makeSession(_ kind: VFSProtocolKind, scenario: String = "ok",
                             login: Bool = false, user: String? = nil) -> (NetworkSourceSession, String) {
        let host = "\(scenario).\(kind.rawValue).\(UUID().uuidString.lowercased()).invalid"
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: kind, host: host,
                                              useHTTPS: true, username: login ? "viewer" : "", remoteUserId: user)
        let secret = login ? NetworkSourceSecret(password: "stub-password") : NetworkSourceSecret(apiToken: "stub-token")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ServerSyncStub.self]
        let network = URLSession(configuration: configuration)
        addTeardownBlock { network.invalidateAndCancel() }
        return (NetworkSourceSession(config: source, secret: secret, urlSession: network), host)
    }

    private func checkAuthentication(_ calls: [ServerSyncStub.Call]) {
        for call in calls {
            XCTAssertEqual(call.token, "stub-token", call.route)
            XCTAssertFalse(call.query.contains { $0.value == "stub-token" }, call.route)
        }
    }

    private func galleryFixture(_ kind: VFSProtocolKind, scenario: String = "gallery") async throws -> (OrbirayAppState, NetworkMediaSourceConfig, VFSEntry) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let host = "\(scenario).\(kind.rawValue).\(UUID().uuidString.lowercased()).invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ServerSyncStub.self]
        let runtime = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let app = OrbirayAppState(runtimeEnvironment: runtime, sessionConfiguration: config, skipAutoBootstrap: true)
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: kind, host: host, useHTTPS: true,
                                              remoteUserId: "viewer")
        try await app.networkSourceStore.upsert(source)
        let secrets = FileNetworkSourceCredentialStore(fileURL: root.appendingPathComponent("network-source-secrets.json"))
        try secrets.saveSecret(NetworkSourceSecret(apiToken: "stub-token"), for: source.id)
        await app.reloadNetworkSources()
        let path = kind == .plex ? "part:/library/parts/88/file.mkv|mkv|43" : "item:43|mkv"
        let entry = VFSEntry(name: "Orbit.mkv", relativePath: path, isDirectory: false, size: 1024)
        app.mediaServerSyncEnabled = true
        return (app, source, entry)
    }

    func testGalleryLaunchRestoresRemoteOffsetAndSaveRespectsSyncSwitch() async throws {
        let (app, source, entry) = try await galleryFixture(.emby)
        let key = GalleryTitle.key(source)
        let host = source.host
        let request = await app.prepareGalleryPlayback(entry, sourceKey: key)
        let launch = try XCTUnwrap(request)
        XCTAssertEqual(launch.startPosition, 12.25)
        XCTAssertEqual(launch.sourceKey, key)
        XCTAssertEqual(launch.relativePath, entry.relativePath)
        let id = try XCTUnwrap(launch.itemId)
        await app.reportMediaServerPlaybackStarted(sourceKey: launch.sourceKey, relativePath: launch.relativePath,
                                                   positionSec: launch.startPosition, durationSec: 100)
        await app.savePlaybackProgress(itemId: id, positionSec: 35, durationSec: 100,
                                       sourceKey: launch.sourceKey, relativePath: launch.relativePath, isPaused: false)
        await app.savePlaybackProgress(itemId: id, positionSec: 43.25, durationSec: 100,
                                       sourceKey: launch.sourceKey, relativePath: launch.relativePath, isStopped: true)
        if let sessionID = launch.playbackSessionId { await app.releasePlaybackSession(id: sessionID) }
        let calls = ServerSyncStub.journal.take(host)
        XCTAssertTrue(calls.contains { $0.route == "GET /Users/viewer/Items/43" })
        let events = calls.filter { $0.route.hasPrefix("POST /Sessions/Playing") }
        XCTAssertEqual(events.map(\.route), ["POST /Sessions/Playing", "POST /Sessions/Playing/Progress", "POST /Sessions/Playing/Stopped"])
        let sessionIDs = try events.compactMap { try $0.payload()["PlaySessionId"] as? String }
        XCTAssertEqual(sessionIDs.count, 3)
        XCTAssertEqual(Set(sessionIDs).count, 1)
        XCTAssertEqual(try events.last?.payload()["PositionTicks"] as? Int, 432_500_000)
        checkAuthentication(calls)
        app.mediaServerSyncEnabled = false
        await app.savePlaybackProgress(itemId: id, positionSec: 95, durationSec: 100,
                                       sourceKey: launch.sourceKey, relativePath: launch.relativePath)
        XCTAssertTrue(app.isEpisodeWatched(sourceKey: key, entry: entry))
        XCTAssertTrue(ServerSyncStub.journal.take(host).isEmpty)
    }

    func testRemoteOffsetWithoutDurationIsNotMarkedComplete() async throws {
        let (app, source, entry) = try await galleryFixture(.jellyfin, scenario: "unknown-duration")
        let key = GalleryTitle.key(source)
        let result = await app.prepareGalleryPlayback(entry, sourceKey: key)
        let launch = try XCTUnwrap(result)
        XCTAssertEqual(launch.startPosition, 12.25)
        XCTAssertFalse(app.isEpisodeWatched(sourceKey: key, entry: entry))
        XCTAssertTrue(ServerSyncStub.journal.take(source.host).contains { $0.route == "GET /Users/viewer/Items/43" })
        if let sessionID = launch.playbackSessionId { await app.releasePlaybackSession(id: sessionID) }
    }

    func testQuickExitBeforeDurationArrivesDoesNotLeaveOpenSession() async throws {
        for kind in servers {
            let (app, source, entry) = try await galleryFixture(kind)
            let key = GalleryTitle.key(source)
            await app.reportMediaServerPlaybackStarted(sourceKey: key, relativePath: entry.relativePath,
                                                       positionSec: 0, durationSec: 0)
            await app.savePlaybackProgress(itemId: app.playbackID(key, entry), positionSec: 0, durationSec: 0,
                                           sourceKey: key, relativePath: entry.relativePath, isStopped: true)
            let calls = ServerSyncStub.journal.take(source.host)
            let events = calls.compactMap { call -> String? in
                switch call.route {
                case "GET /:/timeline": return call.parameter("state")
                case "POST /Sessions/Playing": return "playing"
                case "POST /Sessions/Playing/Stopped": return "stopped"
                default: return nil
                }
            }
            XCTAssertTrue(events.isEmpty || events == ["playing", "stopped"], "\(kind) left events \(events)")
            XCTAssertFalse(calls.contains { $0.route.contains("scrobble") || $0.route.contains("PlayedItems") })
        }
    }

    func testConflictingTokenAndConfiguredAccountCannotMarkAnotherUserWatched() async throws {
        for kind in servers {
            let (session, host) = makeSession(kind, user: "another")
            let path = kind == .plex ? "part:/library/parts/88/file.mkv|mkv|43" : "item:43|mkv"
            do {
                try await session.setServerPlayed(true, for: path)
                XCTFail("\(kind) accepted 'viewer' token for 'another'")
            } catch VFSError.permissionDenied { }
            let calls = ServerSyncStub.journal.take(host)
            XCTAssertFalse(calls.contains { $0.route.contains("scrobble") || $0.route.contains("PlayedItems") }, "\(kind)")
        }
    }

    func testEmbyAndJellyfinReadAndWriteTicksForAuthenticatedUser() async throws {
        for kind in [VFSProtocolKind.emby, .jellyfin] {
            let (session, host) = makeSession(kind, login: kind == .jellyfin)
            let path = "item:43|mkv"
            let result = try await session.fetchServerPlaybackState(for: path)
            let state = try XCTUnwrap(result)
            XCTAssertEqual(state.userIdentity, "viewer")
            XCTAssertEqual(state.positionSeconds, 12.25)
            XCTAssertEqual(state.durationSeconds, 100)
            XCTAssertFalse(state.played)
            XCTAssertEqual(state.updatedAt, ISO8601DateFormatter().date(from: "2025-02-01T23:13:10Z"))
            try await session.reportServerPlaybackStarted(for: path, positionSeconds: 0, durationSeconds: 100)
            for position in [12.25, 90] {
                try await session.reportServerPlaybackProgress(for: path, positionSeconds: position,
                                                               durationSeconds: 100, isPaused: position < 90)
            }
            try await session.reportServerPlaybackStopped(for: path, positionSeconds: 95, durationSeconds: 100)
            try await session.setServerPlayed(false, for: path)
            let calls = ServerSyncStub.journal.take(host)
            XCTAssertEqual(calls.map(\.route), [
                kind == .emby ? "GET /Users/Me" : "POST /Users/AuthenticateByName",
                "GET /Users/viewer/Items/43", "POST /Sessions/Playing", "POST /Sessions/Playing/Progress",
                "POST /Sessions/Playing/Progress", "POST /Users/viewer/PlayedItems/43",
                "POST /Sessions/Playing/Stopped", "DELETE /Users/viewer/PlayedItems/43"
            ])
            checkAuthentication(kind == .emby ? calls : Array(calls.dropFirst()))
            let progress = try XCTUnwrap(calls.first { $0.route == "POST /Sessions/Playing/Progress" })
            let body = try progress.payload()
            XCTAssertEqual(body["ItemId"] as? String, "43")
            XCTAssertEqual(body["UserId"] as? String, "viewer")
            XCTAssertEqual(body["IsPaused"] as? Bool, true)
            XCTAssertEqual(body["PositionTicks"] as? Int, 122_500_000)
            let sessionID = try XCTUnwrap(body["PlaySessionId"] as? String)
            XCTAssertFalse(sessionID.isEmpty)
            for event in calls where event.route.hasPrefix("POST /Sessions/Playing") {
                XCTAssertEqual(try event.payload()["PlaySessionId"] as? String, sessionID)
            }
        }
    }

    func testPlexUsesBrowsedRatingKeyNotFilePartIDAndConvertsMilliseconds() async throws {
        let (session, host) = makeSession(.plex)
        let files = try await session.listDirectory(at: "section:9")
        let path = try XCTUnwrap(files.first?.relativePath)
        let result = try await session.fetchServerPlaybackState(for: path)
        let state = try XCTUnwrap(result)
        XCTAssertEqual(state.userIdentity, "viewer")
        XCTAssertEqual(state.positionSeconds, 12.25)
        XCTAssertEqual(state.durationSeconds, 100)
        XCTAssertTrue(state.played)
        XCTAssertEqual(state.updatedAt, Date(timeIntervalSince1970: 1_750_000_000))
        try await session.reportServerPlaybackStarted(for: path, positionSeconds: 0, durationSeconds: 100)
        try await session.reportServerPlaybackProgress(for: path, positionSeconds: 12.25, durationSeconds: 100, isPaused: true)
        try await session.reportServerPlaybackProgress(for: path, positionSeconds: 90, durationSeconds: 100, isPaused: false)
        try await session.reportServerPlaybackStopped(for: path, positionSeconds: 93.5, durationSeconds: 100)
        try await session.setServerPlayed(false, for: path)
        let calls = ServerSyncStub.journal.take(host)
        checkAuthentication(calls)
        XCTAssertEqual(calls.map(\.route), [
            "GET /library/sections/9/all", "GET /myplex/account", "GET /library/metadata/43",
            "GET /:/timeline", "GET /:/timeline", "GET /:/timeline", "GET /:/scrobble", "GET /:/timeline", "GET /:/unscrobble"
        ])
        let timeline = calls.filter { $0.route == "GET /:/timeline" }
        XCTAssertEqual(timeline.compactMap { $0.parameter("state") }, ["playing", "paused", "playing", "stopped"])
        XCTAssertEqual(timeline.last?.parameter("time"), "93500")
        let progress = try XCTUnwrap(timeline.first { $0.parameter("state") == "paused" })
        XCTAssertEqual(progress.parameter("ratingKey"), "43")
        XCTAssertEqual(progress.parameter("key"), "/library/metadata/43")
        XCTAssertEqual(progress.parameter("state"), "paused")
        XCTAssertEqual(progress.parameter("time"), "12250")
        XCTAssertEqual(progress.parameter("duration"), "100000")
        for call in calls where call.route.contains("scrobble") {
            XCTAssertEqual(call.parameter("key"), "43")
            XCTAssertEqual(call.parameter("identifier"), "com.plexapp.plugins.library")
        }
    }

    func testMissingUserNeverFallsBackToFirstAccountOrMutatesServer() async throws {
        for kind in servers {
            let (session, host) = makeSession(kind, scenario: "missing")
            let path = kind == .plex ? "part:/library/parts/88/file.mkv|mkv|43" : "item:43|mkv"
            do {
                try await session.reportServerPlaybackProgress(for: path, positionSeconds: 91, durationSeconds: 100, isPaused: false)
                XCTFail("Missing identity accepted for \(kind)")
            } catch VFSError.permissionDenied { }
            do {
                try await session.setServerPlayed(false, for: path)
                XCTFail("Anonymous unwatch accepted for \(kind)")
            } catch VFSError.permissionDenied { }
            let calls = ServerSyncStub.journal.take(host)
            XCTAssertFalse(calls.isEmpty)
            XCTAssertTrue(calls.allSatisfy { $0.route == (kind == .plex ? "GET /myplex/account" : "GET /Users/Me") })
        }
    }

    func testRejectedReadAndWriteNeverTriggerWatchedUpdate() async throws {
        for kind in servers {
            for scenario in ["unauthorized", "forbidden"] {
                let (session, host) = makeSession(kind, scenario: scenario)
                let path = kind == .plex ? "part:/library/parts/88/file.mkv|mkv|43" : "item:43|mkv"
                do {
                    _ = try await session.fetchServerPlaybackState(for: path)
                    XCTFail("Rejected read treated as success for \(kind)")
                } catch VFSError.permissionDenied { }
                do {
                    try await session.reportServerPlaybackProgress(for: path, positionSeconds: 95, durationSeconds: 100, isPaused: false)
                    XCTFail("Rejected write treated as success for \(kind)")
                } catch VFSError.permissionDenied { }
                let calls = ServerSyncStub.journal.take(host)
                XCTAssertEqual(calls.map(\.route), kind == .plex
                    ? ["GET /myplex/account", "GET /library/metadata/43", "GET /:/timeline"]
                    : ["GET /Users/Me", "GET /Users/viewer/Items/43", "POST /Sessions/Playing/Progress"])
            }
        }
    }

    func testLegacyPlexFilePartCannotBeMistakenForRatingKey() async throws {
        let (session, host) = makeSession(.plex)
        do {
            try await session.setServerPlayed(true, for: "part:/library/parts/88/file.mkv|mkv")
            XCTFail("Legacy file was used to mark unrelated Plex media as played")
        } catch VFSError.invalidPath { }
        XCTAssertFalse(ServerSyncStub.journal.take(host).contains { $0.route.contains("scrobble") })
    }
}
