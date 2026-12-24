#if os(macOS)
import AVFoundation
import CorePlayer
import XCTest

final class PlayerSessionAcceptanceTests: XCTestCase {
    @MainActor
    private func loadFirstEpisode() async throws -> (PlayerSessionController, URL) {
        guard let path = ProcessInfo.processInfo.environment["ORBIRAY_TEST_MEDIA_DIR"], !path.isEmpty else {
            throw XCTSkip("Set ORBIRAY_TEST_MEDIA_DIR to the directory containing the Orbit MP4 fixtures.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let session = PlayerSessionController(mpvBackend: MPVBackend(driver: UnlinkedLGPLMPVDriver()))
        session.setMuted(true)
        try await session.load(url: directory.appendingPathComponent("Orbit.S01E01.mp4"), autoPlay: false)
        XCTAssertEqual(session.activeBackendType, .avPlayer)
        XCTAssertTrue(session.avBackend.avPlayer.isMuted)
        XCTAssertEqual(session.avBackend.avPlayer.rate, 0)
        return (session, directory)
    }

    @MainActor
    func testPreferenceCallbackMatchesAVPlayerAfterAudioSelection() async throws {
        let (session, _) = try await loadFirstEpisode()
        defer { session.stop() }
        let item = try XCTUnwrap(session.avBackend.avPlayer.currentItem)
        let group = try await item.asset.loadMediaSelectionGroup(for: .audible)
        let audio = try XCTUnwrap(group)
        XCTAssertEqual(audio.options.count, 2)
        let japanese = try XCTUnwrap(session.audioTracks.first { $0.id == 1 })
        XCTAssertTrue(japanese.language?.hasPrefix("ja") == true)

        // Start on English even on Macs where AVFoundation selected Japanese by default.
        var saved: PlaybackTrackPreference?
        session.onPreferenceChanged = { saved = $0 }
        for id in [0, 1] {
            let option = try XCTUnwrap(audio.options.enumerated().first { $0.offset == id }?.element)
            if id == 0, item.currentMediaSelection.selectedMediaOption(in: audio) == option,
               session.audioTracks.first(where: \.isSelected)?.id == id { continue }
            saved = nil
            session.selectAudioTrack(id: id)
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if item.currentMediaSelection.selectedMediaOption(in: audio) == option,
                   session.audioTracks.first(where: \.isSelected)?.id == id,
                   saved?.audioTrackId == id { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(item.currentMediaSelection.selectedMediaOption(in: audio), option)
            XCTAssertEqual(session.audioTracks.first(where: \.isSelected)?.id, id)
            XCTAssertEqual(saved?.audioTrackId, id)
        }
        XCTAssertEqual(saved?.audioLanguage, japanese.language)
        XCTAssertEqual(saved?.audioTitle, japanese.title)
        XCTAssertEqual(session.avBackend.avPlayer.rate, 0)
    }

    @MainActor
    func testAVDelayDisabledAndEpisodePreferencesDoNotLeak() async throws {
        let (session, directory) = try await loadFirstEpisode()
        defer { session.stop() }
        XCTAssertFalse(session.supportsDelayAdjustment)
        session.setAudioDelay(0.5)
        session.setSubtitleDelay(-0.5)
        XCTAssertEqual(session.audioDelay, 0)
        XCTAssertEqual(session.subtitleDelay, 0)
        XCTAssertNil(session.currentTrackPreference().audioDelay)
        XCTAssertNil(session.currentTrackPreference().subtitleDelay)

        var saved: PlaybackTrackPreference?
        session.onPreferenceChanged = { saved = $0 }
        session.setRate(1.5)
        session.selectSubtitleTrack(id: -1)
        let deadline = ContinuousClock.now + .seconds(3)
        while saved?.subtitleDisabled != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(saved?.playbackRate, 1.5)
        XCTAssertEqual(saved?.subtitleDisabled, true)
        XCTAssertNil(saved?.subtitleTrackId)
        XCTAssertTrue(session.didExplicitlyDisableSubtitle)
        XCTAssertEqual(session.avBackend.avPlayer.rate, 0)

        try await session.load(url: directory.appendingPathComponent("Orbit.S02E01.mp4"), autoPlay: false)
        XCTAssertEqual(session.activeBackendType, .avPlayer)
        XCTAssertEqual(session.playbackRate, 1)
        XCTAssertEqual(session.avBackend.playbackRate, 1)
        XCTAssertFalse(session.didExplicitlyDisableSubtitle)
        XCTAssertEqual(session.avBackend.avPlayer.rate, 0)
    }

    @MainActor
    func testJapaneseAudioAndSpeedSurviveAVToMPVAndColdReopenWithSidecar() async throws {
        guard let path = ProcessInfo.processInfo.environment["ORBIRAY_TEST_MEDIA_DIR"], !path.isEmpty else {
            throw XCTSkip("Requires a dual-audio Orbit MP4 and the project's libmpv framework.")
        }
        let url = URL(fileURLWithPath: path).appendingPathComponent("Orbit.S01E01.mp4")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let subtitle = root.appendingPathComponent("Orbit.S01E01.zh-Hans.srt")
        try "1\n00:00:00,000 --> 00:00:05,000\n测试字幕\n\n".write(to: subtitle, atomically: true, encoding: .utf8)

        var stored: Data?
        for _ in 0..<2 {
            let mpv = MPVBackend(driver: DynamicLibMPVDriver(headlessMode: true))
            guard mpv.isAvailable else { throw XCTSkip("LibmpvDynamic.framework unavailable.") }
            let session = PlayerSessionController(mpvBackend: mpv)
            defer { session.stop() }
            session.setMuted(true)
            try await session.load(url: url, autoPlay: false)
            XCTAssertEqual(session.activeBackendType, .avPlayer)
            if let stored {
                session.applySavedPreference(try JSONDecoder().decode(PlaybackTrackPreference.self, from: stored))
                session.offerSubtitles([SubtitleChoice(name: subtitle.lastPathComponent) { subtitle }])
            } else {
                let track = try XCTUnwrap(session.audioTracks.first { $0.language == "ja" })
                session.selectAudioTrack(id: track.id)
                session.setRate(1.5)
                let deadline = ContinuousClock.now + .seconds(3)
                while session.currentTrackPreference().audioLanguage != "ja" && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(session.currentTrackPreference().audioLanguage, "ja")
                session.loadExternalSubtitle(url: subtitle)
            }

            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                let pref = session.currentTrackPreference()
                if pref.subtitleTitle?.hasSuffix(subtitle.lastPathComponent) == true,
                   pref.audioLanguage == "jpn", pref.playbackRate == 1.5 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let pref = session.currentTrackPreference()
            XCTAssertEqual(session.activeBackendType, .mpv)
            XCTAssertEqual(mpv.audioTracks.first(where: \.isSelected)?.language, "jpn")
            XCTAssertEqual(mpv.playbackRate, 1.5)
            XCTAssertEqual(pref.playbackRate, 1.5)
            XCTAssertTrue(pref.subtitleTitle?.hasSuffix(subtitle.lastPathComponent) == true)
            stored = try JSONEncoder().encode(pref)

            // The reconnect policy re-enters load with the same URL and a nonzero position.
            try await session.load(url: url, startPosition: 1.2, autoPlay: false)
            let restoredBy = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < restoredBy {
                if session.currentTrackPreference().subtitleTitle?.hasSuffix(subtitle.lastPathComponent) == true,
                   mpv.audioTracks.first(where: \.isSelected)?.language == "jpn" { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(session.activeBackendType, .mpv)
            XCTAssertEqual(mpv.audioTracks.first(where: \.isSelected)?.language, "jpn")
            XCTAssertEqual(session.playbackRate, 1.5)
            XCTAssertEqual(session.subtitleTracks.filter { $0.title.hasSuffix(subtitle.lastPathComponent) }.count, 1)
            XCTAssertTrue(session.currentTrackPreference().subtitleTitle?.hasSuffix(subtitle.lastPathComponent) == true)
        }
    }

    @MainActor
    func testReopenedEpisodeResolvesSavedSidecarBeforeDefaultMatch() async throws {
        let (session, _) = try await loadFirstEpisode()
        defer { session.stop() }
        let resolved = expectation(description: "Resolve the previously selected subtitle by filename")
        let defaultMatch = SubtitleChoice(name: "Orbit.S01E01.srt") {
            XCTFail("A default subtitle must not replace a saved choice")
            return nil
        }
        let saved = SubtitleChoice(name: "Orbit.S01E01.zh-Hans.ass") {
            resolved.fulfill()
            return nil // Stop before file I/O or an engine switch.
        }
        let preference = PlaybackTrackPreference(subtitleTrackId: 7, subtitleTitle: "外挂 · " + saved.name)
        let data = try JSONEncoder().encode(preference)
        session.applySavedPreference(try JSONDecoder().decode(PlaybackTrackPreference.self, from: data))
        session.offerSubtitles([defaultMatch, saved])
        await fulfillment(of: [resolved], timeout: 2)
        XCTAssertFalse(session.didExplicitlyDisableSubtitle)
        XCTAssertEqual(session.avBackend.avPlayer.rate, 0)
    }

    @MainActor
    func testRestoredSubtitleOffPreventsAutomaticSidecarSelection() async throws {
        let (session, _) = try await loadFirstEpisode()
        defer { session.stop() }
        let sidecar = SubtitleChoice(name: "Orbit.S01E01.zh-Hans.ass") {
            XCTFail("Explicitly disabled subtitles must not be fetched")
            return nil
        }
        // A stale saved title or ID must not override the user's explicit off switch.
        session.applySavedPreference(PlaybackTrackPreference(
            subtitleDisabled: true, subtitleTrackId: 7, subtitleTitle: "外挂 · " + sidecar.name
        ))
        session.offerSubtitles([sidecar])
        XCTAssertTrue(session.didExplicitlyDisableSubtitle)
        XCTAssertNil(session.fetchingChoice)
        XCTAssertEqual(session.subtitleChoices.map(\.id), [sidecar.id])
    }
}
#endif
