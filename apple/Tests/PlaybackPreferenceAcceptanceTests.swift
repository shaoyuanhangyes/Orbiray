import CorePlayer
import XCTest

final class PlaybackPreferenceAcceptanceTests: XCTestCase {
    func testEquivalentLabelsDoNotOverrideTrackIdentityOrLanguageVariant() {
        let saved = PlaybackTrackPreference(audioTrackId: 2, audioLanguage: "yue", audioTitle: "Chinese",
                                            subtitleTrackId: 2, subtitleLanguage: "zh-Hant", subtitleTitle: "Chinese")
        let mandarin = MediaTrack(id: 1, kind: .audio, title: "Chinese", language: "cmn")
        let cantonese = MediaTrack(id: 2, kind: .audio, title: "Chinese", language: "yue")
        XCTAssertEqual(saved.matchedAudioTrackId(in: [mandarin, cantonese]), 2)
        XCTAssertNil(saved.matchedAudioTrackId(in: [mandarin]))
        let simplified = MediaTrack(id: 1, kind: .subtitle, title: "Chinese", language: "zh-Hans")
        let traditional = MediaTrack(id: 2, kind: .subtitle, title: "Chinese", language: "zh-Hant")
        XCTAssertEqual(saved.matchedSubtitleTrackId(in: [simplified, traditional]), 2)
        let other = MediaTrack(id: 3, kind: .subtitle, title: "Chinese", language: "zh-Hant")
        XCTAssertEqual(saved.matchedSubtitleTrackId(in: [other, traditional]), 2)
    }

    func testAVAndMPVLanguageCodesCanMatchInBothDirections() {
        for (short, long) in [("ja", "jpn"), ("en", "eng"), ("zh", "chi"), ("zh", "zho")] {
            for (saved, current) in [(short, long), (long, short)] {
                let pref = PlaybackTrackPreference(audioTrackId: 1, audioLanguage: saved)
                let tracks = [
                    MediaTrack(id: 1, kind: .audio, title: "Default", language: "fr"),
                    MediaTrack(id: 2, kind: .audio, title: "Alternate", language: current)
                ]
                XCTAssertEqual(pref.matchedAudioTrackId(in: tracks), 2, "\(saved) to \(current)")
            }
        }
    }

    func testTrackNumbersCanBeReusedAfterChangingPlayer() throws {
        // AVPlayer indexes and mpv stream IDs are not interchangeable.
        let preference = PlaybackTrackPreference(
            audioTrackId: 1, audioLanguage: "ja", audioTitle: "Japanese",
            subtitleTrackId: 2, subtitleLanguage: "zh", subtitleTitle: "简体中文"
        )
        let saved = try JSONEncoder().encode(preference)
        let cold = try JSONDecoder().decode(PlaybackTrackPreference.self, from: saved)
        XCTAssertEqual(cold.matchedAudioTrackId(in: [
            MediaTrack(id: 1, kind: .audio, title: "English", language: "en"),
            MediaTrack(id: 2, kind: .audio, title: "Japanese", language: "ja")
        ]), 2)
        XCTAssertEqual(cold.matchedSubtitleTrackId(in: [
            MediaTrack(id: 2, kind: .subtitle, title: "English", language: "en"),
            MediaTrack(id: 3, kind: .subtitle, title: "简体中文", language: "zh")
        ]), 3)
    }

    func testExplicitlyDisabledSubtitlesDifferFromNoPreference() {
        let tracks = [MediaTrack(id: 1, kind: .subtitle, title: "Default", isDefault: true)]
        XCTAssertNil(PlaybackTrackPreference().matchedSubtitleTrackId(in: tracks))
        let disabled = PlaybackTrackPreference(subtitleDisabled: true, subtitleTrackId: 1)
        XCTAssertEqual(disabled.matchedSubtitleTrackId(in: tracks), -1)
    }
}
