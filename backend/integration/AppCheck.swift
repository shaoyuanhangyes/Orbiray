import CorePlayer
import Foundation

// Run against an isolated helper with the same Xcode package products as the app.
@main @MainActor
struct AppCheck {
    struct Failure: Error { let step: String }

    static func require(_ passed: Bool, _ step: String) throws {
        if !passed { throw Failure(step: step) }
    }

    static func main() async throws {
        let env = AppRuntimeEnvironment.current()
        try require(env.useIsolatedFileTokenStore && env.isAPIBaseOverriddenByEnv
            && env.apiBaseURLString.hasPrefix("http://127.0.0.1:"), "isolated environment")
        let folder = env.initialMediaDirectory
        let name = UUID().uuidString, password = UUID().uuidString
        let app = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        await app.register(username: name, password: password)
        try require(app.isSignedIn && app.authErrorMessage == nil, "register")
        await app.addLocalFolderSource(folderURL: folder)
        try require(app.sourcesErrorMessage == nil && app.sourceRows.count == 1, "first scan")
        let id = app.sourceRows[0].id
        await app.scanSource(sourceId: id)
        await app.refreshLibraryHome()
        try require(app.movies.count == 1 && app.movies[0].title == "Test Film"
            && app.tvShows.count == 1, "NFO and deduplication")
        guard let series = await app.loadLibraryDetail(itemId: app.tvShows[0].id),
              series.episodes.count == 2,
              let episode = series.episodes.first(where: { $0.episodeNumber == 2 }),
              let playback = await app.preparePlaybackRequest(for: episode) else {
            throw Failure(step: "episode selection")
        }
        try require(playback.itemId == episode.fileId && playback.startPosition == 0, "first playback")
        await app.savePlaybackProgress(itemId: episode.fileId, positionSec: 45, durationSec: 120)
        try require(app.pendingOfflineEventsCount == 0 && app.progressConflicts.isEmpty, "sync")
        await app.stopRealtimeSync()

        let restored = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        await restored.restoreSessionIfAvailable()
        try require(restored.isSignedIn && restored.continueWatching.count == 1, "restore session")
        guard let request = await restored.preparePlaybackRequest(for: restored.continueWatching[0]) else {
            throw Failure(step: "restore binding")
        }
        try require(request.startPosition == 45 && request.itemId == episode.fileId
            && request.baseRevision == 1, "restore file and position")
        let player = restored.libraryPlayerController
        try await player.load(url: request.url, startPosition: request.startPosition,
                              hints: .inferred(from: request.url))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while player.currentTime <= 45.1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        player.pause()
        try require(player.activeBackendType == .avPlayer && player.currentTime > 45.1
            && player.currentTime < 51, "AVPlayer actual playback at resume position")
        player.stop()

        // A second profile must map the source explicitly before it can play anything.
        let peerEnv = AppRuntimeEnvironment(
            apiBaseURLString: env.apiBaseURLString, isAPIBaseOverriddenByEnv: true,
            profileDirectory: env.profileDirectory.appendingPathComponent("peer"),
            useIsolatedFileTokenStore: true, initialMediaDirectory: folder
        )
        let peer = OrbirayAppState(runtimeEnvironment: peerEnv, skipAutoBootstrap: true)
        await peer.login(username: name, password: password)
        guard let unbound = peer.continueWatching.first else { throw Failure(step: "peer login") }
        try require(!unbound.isSourceBoundLocally && unbound.localURL == nil, "unbound source")
        await peer.rebindLocalFolder(sourceId: id, folderURL: folder)
        guard let bound = peer.continueWatching.first,
              let next = await peer.preparePlaybackRequest(for: bound) else {
            throw Failure(step: "remap source")
        }
        try require(next.itemId == episode.fileId && next.startPosition == 45, "second profile resume")
        await peer.savePlaybackProgress(itemId: episode.fileId, positionSec: 60, durationSec: 120)
        let syncDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while restored.continueWatching.first?.resumePositionSec != 60 && ContinuousClock.now < syncDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(restored.continueWatching.first?.resumePositionSec == 60, "WS progress refresh")
        await peer.logout()
        await restored.logout()
        try require(!restored.isSignedIn && restored.continueWatching.isEmpty, "logout")
        await restored.login(username: name, password: password)
        try require(restored.continueWatching.first?.fileId == episode.fileId, "login again")
        await restored.logout()
        print("PASS Swift app register, scan, NFO, series, restore session, AVPlayer resume, remap, WS refresh, logout and login")
    }
}
