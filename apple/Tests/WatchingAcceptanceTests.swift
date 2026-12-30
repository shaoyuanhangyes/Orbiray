import XCTest
import VFSKit
import SharedUI
@testable import OrbirayApp

@MainActor
final class WatchingAcceptanceTests: XCTestCase {
    // Use the real on-disk source, gallery and playback paths without scanning or contacting TMDB.
    private func library() async throws -> OrbirayAppState {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: media)
        let state = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        let binding = try await state.bindingStore.bind(url: media, userId: "local-device", sourceId: "fixture")
        let source = NetworkMediaSourceConfig(id: binding.sourceId, name: "Media", protocolKind: .local,
                                              host: "", rootPath: binding.displayPath)
        let files = try ["S02E02", "S01E02", "S02E01", "S01E01"].map { code in
            let name = "Orbit.\(code).mkv"
            try Data([1]).write(to: media.appendingPathComponent(name))
            return VFSEntry(name: name, relativePath: name, isDirectory: false, size: 1)
        }
        try await state.tmdbMetadataCache.rememberGallery(source: source, files: files, replaceAll: true)
        await state.refreshSources()
        await state.refreshGallery()
        XCTAssertEqual(state.galleryTitles.count, 1)
        XCTAssertEqual(state.galleryTitles.first?.seasonNumbers, [1, 2])
        return state
    }

    private func restart(_ state: OrbirayAppState) async -> OrbirayAppState {
        let cold = OrbirayAppState(runtimeEnvironment: state.runtimeEnvironment, skipAutoBootstrap: true)
        await cold.refreshSources()
        await cold.refreshGallery()
        return cold
    }

    private func request(_ state: OrbirayAppState, _ code: String) async throws -> PlaybackLaunchRequest {
        let title = try XCTUnwrap(state.galleryTitles.first)
        let file = try XCTUnwrap(title.seasons.values.joined().first { $0.name == "Orbit.\(code).mkv" })
        let launch = await state.prepareGalleryPlayback(file, sourceKey: title.sourceKey)
        let result = try XCTUnwrap(launch)
        if let id = result.playbackSessionId { await state.releasePlaybackSession(id: id) }
        return result
    }

    func testCompletedEpisodesAdvanceAcrossSeasonsUntilSeriesEnds() async throws {
        let state = try await library()
        let title = try XCTUnwrap(state.galleryTitles.first)
        XCTAssertNil(state.watching[title.id])
        for (index, pair) in [("S01E01", "S01E02"), ("S01E02", "S02E01"), ("S02E01", "S02E02")].enumerated() {
            let launch = try await request(state, pair.0)
            let id = try XCTUnwrap(launch.itemId)
            await state.savePlaybackProgress(itemId: id, positionSec: 108, durationSec: 120)
            XCTAssertNotNil(state.watching[title.id], "Missing next episode after \(pair.0)")
            XCTAssertEqual(state.preferredFile(title)?.name, "Orbit.\(pair.1).mkv")
            XCTAssertEqual(state.unwatchedCounts[title.id], 3 - index)
            if pair.0 == "S01E02" {
                let cold = await restart(state)
                let restored = try XCTUnwrap(cold.galleryTitles.first)
                XCTAssertNotNil(cold.watching[restored.id])
                XCTAssertEqual(cold.preferredFile(restored)?.name, "Orbit.S02E01.mkv")
                XCTAssertEqual(cold.preferredSelection(restored)?.season, 2)
                XCTAssertEqual(cold.unwatchedCounts[restored.id], 2)
            }
        }
        let last = try await request(state, "S02E02")
        let lastID = try XCTUnwrap(last.itemId)
        await state.savePlaybackProgress(itemId: lastID, positionSec: 120, durationSec: 120)
        let cold = await restart(state)
        XCTAssertEqual(cold.galleryTitles.first?.id, title.id)
        XCTAssertNil(cold.watching[title.id])
        XCTAssertEqual(cold.unwatchedCounts[title.id] ?? 0, 0)
        let replay = try await request(cold, "S02E02")
        XCTAssertEqual(replay.startPosition, 0)
    }

    func testHalfWatchedEpisodeResumesAfterRestart() async throws {
        let state = try await library()
        let launch = try await request(state, "S02E01")
        let id = try XCTUnwrap(launch.itemId)
        await state.savePlaybackProgress(itemId: id, positionSec: 60, durationSec: 120,
                                         selectedAudioTrack: 3, selectedSubTrack: 5)
        let cold = await restart(state)
        let title = try XCTUnwrap(cold.galleryTitles.first)
        XCTAssertEqual(cold.watching[title.id], 0.5)
        XCTAssertEqual(cold.preferredFile(title)?.name, "Orbit.S02E01.mkv")
        let resumed = try await request(cold, "S02E01")
        XCTAssertEqual(resumed.itemId, id)
        XCTAssertEqual(resumed.startPosition, 60)
        XCTAssertEqual(resumed.savedPreference?.audioTrackId, 3)
        XCTAssertEqual(resumed.savedPreference?.subtitleTrackId, 5)
        XCTAssertEqual(resumed.savedPreference?.subtitleDisabled, false)
        let untouched = try await request(cold, "S02E02")
        XCTAssertEqual(untouched.startPosition, 0)
        XCTAssertNil(untouched.savedPreference)
    }

    func testWatchedWatchlistAndFavoritesSurviveRestartAndCanBeClearedSeparately() async throws {
        let state = try await library()
        let title = try XCTUnwrap(state.galleryTitles.first)
        let finale = try XCTUnwrap(title.seasons[1]?.last)
        let premiere = try XCTUnwrap(title.seasons[2]?.first)
        state.setEpisodeWatched(true, sourceKey: title.sourceKey, entry: finale)
        state.setTitleBookmarked(true, titleId: title.id)
        state.setTitleFavorited(true, titleId: title.id)

        let cold = await restart(state)
        let restored = try XCTUnwrap(cold.galleryTitles.first)
        XCTAssertTrue(cold.isEpisodeWatched(sourceKey: restored.sourceKey, entry: finale))
        XCTAssertFalse(cold.isEpisodeWatched(sourceKey: restored.sourceKey, entry: premiere))
        XCTAssertFalse(cold.isEpisodeWatched(sourceKey: "other-source", entry: finale))
        XCTAssertEqual(cold.unwatchedCounts[restored.id], 3)
        XCTAssertEqual(cold.preferredSelection(restored)?.season, 2)
        XCTAssertEqual(cold.preferredFile(restored)?.relativePath, premiere.relativePath)
        XCTAssertTrue(cold.isTitleBookmarked(restored.id))
        XCTAssertTrue(cold.isTitleFavorited(restored.id))
        XCTAssertEqual(cold.bookmarkedTitleIDs, [restored.id])
        XCTAssertEqual(cold.favoritedTitleIDs, [restored.id])

        cold.setEpisodeWatched(false, sourceKey: restored.sourceKey, entry: finale)
        cold.setTitleBookmarked(false, titleId: restored.id)
        let afterClear = await restart(cold)
        XCTAssertFalse(afterClear.isEpisodeWatched(sourceKey: restored.sourceKey, entry: finale))
        XCTAssertEqual(afterClear.unwatchedCounts[restored.id], 4)
        XCTAssertNil(afterClear.watching[restored.id])
        XCTAssertTrue(afterClear.bookmarkedTitleIDs.isEmpty)
        XCTAssertTrue(afterClear.isTitleFavorited(restored.id))
        afterClear.setTitleFavorited(false, titleId: restored.id)
        let finalState = await restart(afterClear)
        XCTAssertTrue(finalState.favoritedTitleIDs.isEmpty)
    }

    func testPlaybackTuningAndExplicitSubtitleOffSurviveProgressUpdates() async throws {
        let state = try await library()
        let launch = try await request(state, "S02E02")
        let id = try XCTUnwrap(launch.itemId)
        state.savePlaybackPreference(.init(audioTrackId: 3, audioLanguage: "ja", subtitleTrackId: 5,
                                           playbackRate: 1.25, subtitleDelay: -0.5, audioDelay: 0.25), for: id)
        await state.savePlaybackProgress(itemId: id, positionSec: 30, durationSec: 120, selectedSubTrack: -1)
        await state.savePlaybackProgress(itemId: id, positionSec: 45, durationSec: 120)
        let cold = await restart(state)
        let launchAfterRestart = try await request(cold, "S02E02")
        let preference = try XCTUnwrap(launchAfterRestart.savedPreference)
        XCTAssertEqual(launchAfterRestart.startPosition, 45)
        XCTAssertEqual(preference.audioTrackId, 3)
        XCTAssertEqual(preference.audioLanguage, "ja")
        XCTAssertTrue(preference.subtitleDisabled)
        XCTAssertNil(preference.subtitleTrackId)
        XCTAssertEqual(preference.playbackRate, 1.25)
        XCTAssertEqual(preference.subtitleDelay, -0.5)
        XCTAssertEqual(preference.audioDelay, 0.25)

        await cold.savePlaybackProgress(itemId: id, positionSec: 60, durationSec: 120, selectedSubTrack: 2)
        let restored = await restart(cold)
        let enabled = try await request(restored, "S02E02")
        XCTAssertEqual(enabled.savedPreference?.subtitleDisabled, false)
        XCTAssertEqual(enabled.savedPreference?.subtitleTrackId, 2)
    }

    func testMarkingEveryEpisodeWatchedInReverseOrderClearsContinueWatching() async throws {
        let state = try await library()
        let title = try XCTUnwrap(state.galleryTitles.first)
        let files = title.seasonNumbers.flatMap { title.seasons[$0] ?? [] }
        for file in files.reversed() {
            state.setEpisodeWatched(true, sourceKey: title.sourceKey, entry: file)
        }
        let cold = await restart(state)
        let restored = try XCTUnwrap(cold.galleryTitles.first)
        XCTAssertEqual(cold.unwatchedCounts[restored.id] ?? 0, 0)
        XCTAssertNil(cold.watching[restored.id])
        XCTAssertEqual(cold.preferredSelection(restored)?.isContinueWatching, false)
    }

    func testLegacyProgressWithoutTrackOrMarkFieldsStillResumes() async throws {
        let state = try await library()
        let launch = try await request(state, "S01E02")
        let id = try XCTUnwrap(launch.itemId)
        let legacy = [id: ["seconds": 35.0, "duration": 120.0, "updated": Date().timeIntervalSinceReferenceDate]]
        let file = state.runtimeEnvironment.profileDirectory.appendingPathComponent("local-progress.json")
        try JSONEncoder().encode(legacy).write(to: file, options: .atomic)
        let cold = await restart(state)
        let resumed = try await request(cold, "S01E02")
        XCTAssertEqual(resumed.startPosition, 35)
        XCTAssertNil(resumed.savedPreference)
    }

    func testTVMirrorRestoresLibraryAndPreferencesAfterEntireCacheDirectoryIsEvicted() async throws {
        try await checkTVMirrorRecovery(damagedFileData: nil)
    }

    func testTVMirrorRepairsZeroByteFilesAndSurvivesAnotherLaunch() async throws {
        try await checkTVMirrorRecovery(damagedFileData: Data())
    }

    func testTVMirrorRepairsUndecodableFilesAndSurvivesAnotherLaunch() async throws {
        try await checkTVMirrorRecovery(damagedFileData: Data("{\"truncated\":".utf8))
    }

    private func checkTVMirrorRecovery(damagedFileData: Data?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suiteName = "Orbiray.WatchingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let mirror = BoundedPersistentStateMirror(suiteName: suiteName, maxBytes: 4096)
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let app = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true, persistentStateMirror: mirror)
        let source = NetworkMediaSourceConfig(name: "TV", protocolKind: .webdav, host: "tv.invalid")
        try await app.networkSourceStore.upsert(source)
        await app.reloadNetworkSources()
        app.preferNativeDolbyMode = true
        let files = ["Orbit.S01E01.mkv", "Orbit.S01E02.mkv"].map {
            VFSEntry(name: $0, relativePath: $0, isDirectory: false, size: 1)
        }
        try await app.tmdbMetadataCache.rememberGallery(source: source, files: files, replaceAll: true)
        await app.refreshGallery()
        let title = try XCTUnwrap(app.galleryTitles.first)
        let itemID = app.playbackID(title.sourceKey, files[1])
        app.setEpisodeWatched(true, sourceKey: title.sourceKey, entry: files[0])
        app.setTitleBookmarked(true, titleId: title.id)
        app.setTitleFavorited(true, titleId: title.id)
        await app.savePlaybackProgress(itemId: itemID, positionSec: 30, durationSec: 120,
                                       selectedAudioTrack: 3, selectedSubTrack: -1)
        let data = try XCTUnwrap(defaults.data(forKey: mirror.storageKey))
        XCTAssertLessThanOrEqual(data.count, mirror.maxBytes)
        let sourceData = try XCTUnwrap(mirror.load()?.networkSourcesData)
        let mirroredSources = try JSONDecoder().decode([NetworkMediaSourceConfig].self, from: sourceData)
        XCTAssertEqual(mirroredSources.map(\.id), [source.id])

        if let damagedFileData {
            for name in ["preferences.json", "network-sources.json", "local-progress.json",
                         "title-flags.json", "playback-preferences.json"] {
                try damagedFileData.write(to: root.appendingPathComponent(name), options: .atomic)
            }
        } else {
            try FileManager.default.removeItem(at: root)
        }

        func assertRestored(_ state: OrbirayAppState, line: UInt = #line) {
            XCTAssertEqual(state.networkSources.map(\.id), [source.id], line: line)
            XCTAssertEqual(state.networkSources.first?.host, source.host, line: line)
            XCTAssertTrue(state.preferNativeDolbyMode, line: line)
            XCTAssertTrue(state.isEpisodeWatched(sourceKey: title.sourceKey, entry: files[0]), line: line)
            XCTAssertTrue(state.isTitleBookmarked(title.id), line: line)
            XCTAssertTrue(state.isTitleFavorited(title.id), line: line)
            XCTAssertEqual(state.playbackPreference(for: itemID)?.audioTrackId, 3, line: line)
            XCTAssertEqual(state.playbackPreference(for: itemID)?.subtitleDisabled, true, line: line)
        }

        let cold = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true, persistentStateMirror: mirror)
        await cold.reloadNetworkSources()
        assertRestored(cold)
        if let recovered = cold.networkSources.first {
            try await cold.tmdbMetadataCache.rememberGallery(source: recovered, files: files, replaceAll: true)
        }
        await cold.refreshGallery()
        XCTAssertEqual(cold.galleryTitles.first?.id, title.id)
        XCTAssertEqual(cold.watching[title.id], 0.25)
        XCTAssertEqual(cold.unwatchedCounts[title.id], 1)
        XCTAssertEqual(cold.preferredFile(title)?.relativePath, files[1].relativePath)

        // Restored state must also survive the next launch from disk without the mirror.
        mirror.clear()
        let disk = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        await disk.reloadNetworkSources()
        await disk.refreshGallery()
        assertRestored(disk)
        XCTAssertEqual(disk.watching[title.id], 0.25)
    }

    func testTVMirrorTrimsOlderTrackPreferencesBeforeLosingPlaybackProgress() throws {
        let limit = 4096
        let now = Date()
        var snapshot = BoundedPersistentStateMirror.Snapshot()
        snapshot.titleFlags["series"] = .init(bookmarked: true)
        snapshot.progress["current"] = .init(seconds: 30, duration: 120)
        for i in 0..<32 {
            snapshot.trackPreferences["item-\(i)"] = .init(
                audioTitle: String(repeating: "x", count: 256), updated: now.addingTimeInterval(Double(i))
            )
        }
        XCTAssertGreaterThan(try JSONEncoder().encode(snapshot).count, limit)
        let bytes = try XCTUnwrap(BoundedPersistentStateMirror.boundedData(for: snapshot, maxBytes: limit))
        XCTAssertLessThanOrEqual(bytes.count, limit)
        let trimmed = try JSONDecoder().decode(BoundedPersistentStateMirror.Snapshot.self, from: bytes)
        XCTAssertNil(trimmed.trackPreferences["item-0"])
        XCTAssertNotNil(trimmed.trackPreferences["item-31"])
        XCTAssertEqual(trimmed.progress["current"]?.seconds, 30)
        XCTAssertEqual(trimmed.titleFlags["series"]?.bookmarked, true)
    }

    func testClearContinueWatchingPreservesWatchedHistoryAndTracksPerSeasonWatchedCards() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-audit-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let app = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        let source = NetworkMediaSourceConfig(name: "NAS", protocolKind: .webdav, host: "nas.invalid")
        try await app.networkSourceStore.upsert(source)
        await app.reloadNetworkSources()

        let ep1 = VFSEntry(name: "Starlight.S01E01.mkv", relativePath: "Starlight/Starlight.S01E01.mkv", isDirectory: false, size: 100)
        let ep2 = VFSEntry(name: "Starlight.S01E02.mkv", relativePath: "Starlight/Starlight.S01E02.mkv", isDirectory: false, size: 100)
        let s2ep1 = VFSEntry(name: "Starlight.S02E01.mkv", relativePath: "Starlight/Starlight.S02E01.mkv", isDirectory: false, size: 100)
        let movieFile = VFSEntry(name: "Arrival.2016.mkv", relativePath: "Movies/Arrival.2016.mkv", isDirectory: false, size: 100)
        try await app.tmdbMetadataCache.rememberGallery(source: source, files: [ep1, ep2, s2ep1, movieFile], replaceAll: true)
        await app.refreshGallery()

        let series = try XCTUnwrap(app.galleryTitles.first(where: \.isSeries))
        let movie = try XCTUnwrap(app.galleryTitles.first(where: { !$0.isSeries }))

        // Unwatched movie must NOT be marked watched
        XCTAssertFalse(app.watchedTitleIDs.contains(movie.id))
        XCTAssertFalse(app.watchedCardIDs.contains(movie.id))
        app.setTitleWatched(true, title: movie)
        XCTAssertTrue(app.watchedTitleIDs.contains(movie.id))
        XCTAssertTrue(app.watchedCardIDs.contains(movie.id))

        // Watch S01E01 fully, S01E02 halfway -> series is in Continue Watching
        app.setEpisodeWatched(true, sourceKey: series.sourceKey, entry: ep1)
        let ep2ID = app.playbackID(series.sourceKey, ep2)
        await app.savePlaybackProgress(itemId: ep2ID, positionSec: 40, durationSec: 100, selectedAudioTrack: nil, selectedSubTrack: nil)
        XCTAssertNotNil(app.watching[series.id])

        // Removing from Continue Watching must preserve S01E01 watched history!
        app.clearTitleFromContinueWatching(series)
        XCTAssertNil(app.watching[series.id])
        XCTAssertTrue(app.isEpisodeWatched(sourceKey: series.sourceKey, entry: ep1), "Clearing Continue Watching must never wipe already-watched episodes")
        XCTAssertNil(app.entryProgressSnapshot(sourceKey: series.sourceKey, entry: ep2))

        // Per-season watchedCardIDs: mark S1 watched while S2 stays unwatched
        app.setSeasonWatched(true, title: series, season: 1)
        XCTAssertTrue(app.watchedCardIDs.contains("\(series.id)#s1"))
        XCTAssertFalse(app.watchedCardIDs.contains("\(series.id)#s2"))
        XCTAssertFalse(app.watchedTitleIDs.contains(series.id))
    }

    func testFlatMovieFolderManualMatchDoesNotHijackSiblingMovie() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-flat-movie-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let app = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        let source = NetworkMediaSourceConfig(name: "NAS", protocolKind: .webdav, host: "nas.invalid")
        try await app.networkSourceStore.upsert(source)
        await app.reloadNetworkSources()

        let tenet = VFSEntry(name: "Tenet.2020.mkv", relativePath: "Movies/Tenet.2020.mkv", isDirectory: false, size: 100)
        let inception = VFSEntry(name: "Inception.2010.mkv", relativePath: "Movies/Inception.2010.mkv", isDirectory: false, size: 100)
        try await app.tmdbMetadataCache.rememberGallery(source: source, files: [tenet, inception], replaceAll: true)
        await app.refreshGallery()
        XCTAssertEqual(app.galleryTitles.count, 2)

        let tenetTitle = try XCTUnwrap(app.galleryTitles.first(where: { $0.title.localizedCaseInsensitiveContains("Tenet") }))
        let manualTenet = MetadataSearchCandidate(
            provider: .manual,
            remoteId: UUID().uuidString,
            mediaType: "movie",
            title: "信条",
            year: "2020"
        )
        _ = await app.applyMetadataCandidate(manualTenet, forGalleryTitle: tenetTitle, entry: tenet)

        // Flat sibling movie in the exact same "Movies" folder must NOT be hijacked into "信条"
        XCTAssertEqual(app.galleryTitles.count, 2, "Manual match on one movie in a flat Movies/ folder must not merge sibling movies")
        XCTAssertTrue(app.galleryTitles.contains(where: { $0.title == "信条" }))
        XCTAssertTrue(app.galleryTitles.contains(where: { $0.title.localizedCaseInsensitiveContains("Inception") }))
    }

    func testClearContinueWatchingHidesSeasonCardPreservesCompletedSiblingAndResumesOnNewWatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-cw-dismiss-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = AppRuntimeEnvironment(profileDirectory: root, useIsolatedFileTokenStore: true, initialMediaDirectory: root)
        let app = OrbirayAppState(runtimeEnvironment: env, skipAutoBootstrap: true)
        let source = NetworkMediaSourceConfig(name: "NAS", protocolKind: .webdav, host: "nas.invalid")
        try await app.networkSourceStore.upsert(source)
        await app.reloadNetworkSources()

        let ep1v4k = VFSEntry(name: "Orbit.S01E01.2160p.mkv", relativePath: "Orbit/Orbit.S01E01.2160p.mkv", isDirectory: false, size: 400)
        let ep1v1080 = VFSEntry(name: "Orbit.S01E01.1080p.mkv", relativePath: "Orbit/Orbit.S01E01.1080p.mkv", isDirectory: false, size: 100)
        let ep2 = VFSEntry(name: "Orbit.S01E02.2160p.mkv", relativePath: "Orbit/Orbit.S01E02.2160p.mkv", isDirectory: false, size: 400)
        try await app.tmdbMetadataCache.rememberGallery(source: source, files: [ep1v4k, ep1v1080, ep2], replaceAll: true)
        await app.refreshGallery()

        let series = try XCTUnwrap(app.galleryTitles.first)
        // Complete 4K version of E01, then start rewatching 1080p version halfway
        app.setEpisodeWatched(true, sourceKey: series.sourceKey, entry: ep1v4k)
        let ep1v1080ID = app.playbackID(series.sourceKey, ep1v1080)
        await app.savePlaybackProgress(itemId: ep1v1080ID, positionSec: 40, durationSec: 100, selectedAudioTrack: nil, selectedSubTrack: nil)
        XCTAssertNotNil(app.watching[series.id])
        XCTAssertNotNil(app.cardWatching["\(series.id)#s1"])

        // Dismiss from Continue Watching: hides BOTH title and season card progress AND preserves 4K E01 watched status
        app.clearTitleFromContinueWatching(series)
        XCTAssertNil(app.watching[series.id])
        XCTAssertNil(app.cardWatching["\(series.id)#s1"], "Dismissed series must also clear per-season cardWatching progress")
        XCTAssertTrue(app.isEpisodeWatched(sourceKey: series.sourceKey, entry: ep1v4k), "Clearing unfinished alternate-version rewatch must keep completed sibling watched")

        // Watching E02 later clears the dismissal watermark so Continue Watching reappears
        let ep2ID = app.playbackID(series.sourceKey, ep2)
        await app.savePlaybackProgress(itemId: ep2ID, positionSec: 25, durationSec: 100, selectedAudioTrack: nil, selectedSubTrack: nil)
        XCTAssertNotNil(app.watching[series.id])
        XCTAssertNotNil(app.cardWatching["\(series.id)#s1"])
    }
}
