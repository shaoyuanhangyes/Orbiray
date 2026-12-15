import Foundation

@MainActor
public protocol PlayerProtocol: AnyObject {
    var backendType: PlayerBackendType { get }
    var state: PlayerState { get }
    var currentTime: Double { get }
    var duration: Double { get }
    var playbackRate: Float { get }
    var volume: Float { get }
    var isMuted: Bool { get }
    var audioTracks: [MediaTrack] { get }
    var subtitleTracks: [MediaTrack] { get }
    var subtitleDelay: Double { get }
    var audioDelay: Double { get }
    var externalSubtitleURLs: [URL] { get }

    var onStateChange: ((PlayerState) -> Void)? { get set }
    var onTimeUpdate: ((Double, Double) -> Void)? { get set }
    var onTracksChange: (([MediaTrack], [MediaTrack]) -> Void)? { get set }

    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws
    func play()
    func pause()
    func seek(to seconds: Double, exact: Bool)
    func setRate(_ rate: Float)
    func setVolume(_ volume: Float)
    func setMuted(_ muted: Bool)
    func selectAudioTrack(id: Int)
    func selectSubtitleTrack(id: Int)
    func setSubtitleDelay(_ seconds: Double)
    func setAudioDelay(_ seconds: Double)
    func loadExternalSubtitle(url: URL)
    func stop()
}
