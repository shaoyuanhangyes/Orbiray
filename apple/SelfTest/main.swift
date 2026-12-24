import AVFoundation
import CoreMedia
import CorePlayer
import CoreVideo
import Foundation
import NetworkClient
import PlatformHUD
import QuartzCore
import SharedUI
import VFSKit

// MARK: - Minimal Assertion Harness

private struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw Failure(message: message)
    }
}

private func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw Failure(message: "\(message) (got \(lhs), expected \(rhs))")
    }
}

// MARK: - Test Doubles

@MainActor
private final class MockMPVDriver: MPVEngineDriver {
    var isDynamicLibraryAvailable: Bool = true
    var unavailableReason: String? = nil
    var shouldFailLoad: Bool = false
    var configured: MPVConfiguration?
    var paused: Bool = true
    var lastSeek: (Double, Bool)?

    func configure(_ configuration: MPVConfiguration) throws { configured = configuration }
    func attachMetalLayer(_ layer: CAMetalLayer) {}
    func load(url: URL, startPosition: Double, headers: [String: String]?) async throws -> MPVLoadedMetadata {
        if shouldFailLoad { throw PlayerError.loadFailed("Simulated MPV load failure") }
        return MPVLoadedMetadata(
            duration: 120,
            audioTracks: [MediaTrack(id: 1, kind: .audio, title: "JP FLAC", language: "jpn", codec: "flac", isDefault: true, isSelected: true)],
            subtitleTracks: [MediaTrack(id: 1, kind: .subtitle, title: "CHS ASS", language: "zho", codec: "ass", isDefault: true, isSelected: true)]
        )
    }
    func setPaused(_ paused: Bool) { self.paused = paused }
    func seek(to seconds: Double, exact: Bool) { lastSeek = (seconds, exact) }
    func setRate(_ rate: Float) {}
    func setAudioTrack(id: Int) {}
    func setSubtitleTrack(id: Int) {}
    func setSubtitleDelay(_ seconds: Double) {}
    func setAudioDelay(_ seconds: Double) {}
    func replaceExternalSubtitle(url: URL) -> (tracks: [MediaTrack], loaded: Bool) { ([], false) }
    func stop() { paused = true }
}

private actor MockLibSMB2Client: LibSMB2ClientProtocol {
    var files: [String: Data]
    var cancelCount = 0
    var closedCount = 0
    private var nextId: UInt64 = 1
    private var openMap: [SMBRemoteFileHandleID: Data] = [:]

    init(files: [String: Data]) { self.files = files }
    func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {}
    func listDirectory(smbPath: String) async throws -> [VFSEntry] {
        files.keys.sorted().map { path in
            let name = URL(fileURLWithPath: path).lastPathComponent
            return VFSEntry(name: name, relativePath: path, isDirectory: false, size: UInt64(files[path]?.count ?? 0), contentType: VFSMimeType.forFilename(name))
        }
    }
    func stat(smbPath: String) async throws -> VFSEntry {
        guard let d = files[smbPath] else { throw VFSError.notFound(smbPath) }
        let name = URL(fileURLWithPath: smbPath).lastPathComponent
        return VFSEntry(name: name, relativePath: smbPath, isDirectory: false, size: UInt64(d.count), contentType: VFSMimeType.forFilename(name))
    }
    func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
        guard let d = files[smbPath] else { throw VFSError.notFound(smbPath) }
        let id = SMBRemoteFileHandleID(nextId); nextId += 1
        openMap[id] = d
        return (id, UInt64(d.count))
    }
    func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
        guard let d = openMap[handle] else { throw VFSError.closed }
        let s = Int(offset)
        guard s < d.count else { return Data() }
        return d.subdata(in: s..<min(s + length, d.count))
    }
    func cancelInFlight(handle: SMBRemoteFileHandleID) async { cancelCount += 1 }
    func close(handle: SMBRemoteFileHandleID) async { openMap.removeValue(forKey: handle); closedCount += 1 }
    func disconnect() async {}
}

private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let h = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try h(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private actor SlowReentrancyClient: OrbirayAPIClientProtocol {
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

// MARK: - Media Generators

private func generateSyntheticMP4(durationSeconds: Int) async throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("orbiray-selftest-\(UUID().uuidString).mp4")
    let width = 320
    let height = 180
    let fps: Int32 = 15

    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
    )
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
    )
    writer.add(input)
    try expect(writer.startWriting(), "AVAssetWriter failed to start")
    writer.startSession(atSourceTime: .zero)

    for frameIdx in 0..<(durationSeconds * Int(fps)) {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        try expectEqual(status, kCVReturnSuccess, "CVPixelBufferCreate failed")
        if let pb = pixelBuffer {
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32((frameIdx * 11) % 255), CVPixelBufferGetBytesPerRow(pb) * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            try expect(adaptor.append(pb, withPresentationTime: pts), "Append frame failed")
        }
    }

    input.markAsFinished()
    await withCheckedContinuation { continuation in
        writer.finishWriting { continuation.resume() }
    }
    try expectEqual(writer.status, .completed, "AVAssetWriter status not completed")
    return url
}

/// 生成本地 4K (3840x2160) HEVC MKV + AAC 音轨 + ASS 特效字幕 测试样片。
private func generateSynthetic4KHEVCMKVWithASS() throws -> (mkvURL: URL, assURL: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-4k-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let assURL = dir.appendingPathComponent("sample.ass")
    let assContent = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 3840
    PlayResY: 2160

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Arial,72,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,3,1,2,40,40,40,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:02.50,Default,,0,0,0,,{\\fad(200,200)}Orbiray 4K HEVC ASS Verification
    """
    try assContent.write(to: assURL, atomically: true, encoding: .utf8)

    let mkvURL = dir.appendingPathComponent("sample_4k_hevc.mkv")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.standardInput = FileHandle.nullDevice
    proc.arguments = [
        "ffmpeg", "-nostdin", "-y", "-hide_banner", "-loglevel", "error",
        "-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=24:duration=3",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
        "-i", assURL.path,
        "-map", "0:v:0", "-map", "1:a:0", "-map", "2:s:0",
        "-c:v", "hevc_videotoolbox", "-b:v", "4M", "-tag:v", "hvc1",
        "-c:a", "aac", "-b:a", "128k",
        "-c:s", "ass",
        "-metadata:s:a:0", "language=jpn", "-metadata:s:a:0", "title=Japanese AAC",
        "-metadata:s:s:0", "language=zho", "-metadata:s:s:0", "title=简体中文 ASS",
        mkvURL.path
    ]
    let errPipe = Pipe()
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw Failure(message: "ffmpeg 4K HEVC MKV synthesis failed: \(errText)")
    }
    return (mkvURL, assURL)
}

private func runFFmpeg(_ args: [String], label: String) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.standardInput = FileHandle.nullDevice
    proc.arguments = ["ffmpeg", "-nostdin", "-y", "-hide_banner", "-loglevel", "error"] + args
    let errPipe = Pipe()
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw Failure(message: "ffmpeg \(label) failed: \(errText)")
    }
}

private func generateMultiCodecSyntheticSamples() throws -> (
    dir: URL,
    mp4H264: URL,
    movHEVC: URL,
    mkvDualAudioSRT: URL,
    webmVP9Opus: URL
) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("orbiray-multicodec-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let mp4H264 = dir.appendingPathComponent("sample_h264_aac.mp4")
    try runFFmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=4",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=4",
        "-c:v", "h264_videotoolbox", "-b:v", "1M",
        "-c:a", "aac", "-b:a", "96k",
        "-movflags", "+faststart",
        mp4H264.path
    ], label: "mp4 h264+aac")

    let movHEVC = dir.appendingPathComponent("sample_hevc_aac.mov")
    try runFFmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=4",
        "-f", "lavfi", "-i", "sine=frequency=520:duration=4",
        "-c:v", "hevc_videotoolbox", "-b:v", "1M", "-tag:v", "hvc1",
        "-c:a", "aac", "-b:a", "96k",
        movHEVC.path
    ], label: "mov hevc+aac")

    let srtURL = dir.appendingPathComponent("sample.srt")
    let srtText = """
    1
    00:00:00,000 --> 00:00:03,500
    Orbiray Multi-Track SRT Verification
    """
    try srtText.write(to: srtURL, atomically: true, encoding: .utf8)

    let mkvDualAudioSRT = dir.appendingPathComponent("sample_h264_dual_flac_aac_srt.mkv")
    try runFFmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=4",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=4",
        "-f", "lavfi", "-i", "sine=frequency=880:duration=4",
        "-i", srtURL.path,
        "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0", "-map", "3:s:0",
        "-c:v", "h264_videotoolbox", "-b:v", "1M",
        "-c:a:0", "flac",
        "-c:a:1", "aac", "-b:a:1", "96k",
        "-c:s", "srt",
        "-metadata:s:a:0", "language=jpn", "-metadata:s:a:0", "title=Japanese FLAC",
        "-metadata:s:a:1", "language=eng", "-metadata:s:a:1", "title=English AAC",
        "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=English SRT",
        mkvDualAudioSRT.path
    ], label: "mkv h264+dual-audio+srt")

    let webmVP9Opus = dir.appendingPathComponent("sample_vp9_opus.webm")
    try runFFmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=4",
        "-f", "lavfi", "-i", "sine=frequency=660:duration=4",
        "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "400k",
        "-c:a", "libopus", "-b:a", "64k",
        webmVP9Opus.path
    ], label: "webm vp9+opus")

    return (dir, mp4H264, movHEVC, mkvDualAudioSRT, webmVP9Opus)
}

// MARK: - Test Suite Runner

@main
struct OrbiraySelfTestMain {
    static func main() async {
        let suite: [(String, () async throws -> Void)] = [
            ("[REAL-DYLIB] DynamicLibMPVDriver: 4K HEVC MKV + ASS subtitles + loopback stream + resume", testRealDynamicMPV4KMKV),
            ("[REAL-LOCAL] Multi-container/codec matrix (MP4 H.264, MOV HEVC, MKV Dual-Audio+SRT, WebM VP9+Opus): clock, seek, resume", testMultiContainerCodecMatrix),
            ("[REAL-DYLIB] DynamicLibSMB2Client: LGPL-2.1 dylib dlopen & smb2_context lifecycle", testRealDynamicLibSMB2),
            ("[REAL-LOCAL] CorePlayer: AVBackend fallback & local MP4 playback", testCorePlayerAVFallback),
            ("[SIM-SMB+REAL-LOOPBACK] VFSKit: LocalVFS, Mock SMB -> Loopback Proxy (HEAD/206/416/403/query) -> AVBackend", testVFSAndLoopbackPlayback),
            ("[CONTRACT] NetworkClient + VFSScanner: M1/M2 scan batching, library home/detail, 409 & reentrancy", testM1M2ContractAndScanner),
            ("[UNIT] PlatformHUD & SharedUI: formatting, gestures, badges", testHUDAndSharedUI)
        ]

        var passed = 0
        for (name, fn) in suite {
            let start = Date()
            do {
                try await fn()
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                print("[PASS] \(name) (\(ms) ms)")
                passed += 1
            } catch {
                print("[FAIL] \(name): \(error)")
                exit(1)
            }
        }
        print("\nALL \(passed)/\(suite.count) SELF-TESTS PASSED.")
    }

    static func testRealDynamicMPV4KMKV() async throws {
        let (mkvURL, assURL) = try generateSynthetic4KHEVCMKVWithASS()
        defer { try? FileManager.default.removeItem(at: mkvURL.deletingLastPathComponent()) }

        let driver = await MainActor.run { DynamicLibMPVDriver(headlessMode: true) }
        try await MainActor.run {
            try expect(driver.isDynamicLibraryAvailable, "LibmpvDynamic.framework must be loaded via dlopen")
            try expect(driver.clientAPIVersion > 0, "mpv_client_api_version must be > 0")
        }

        let mpv = await MainActor.run { MPVBackend(driver: driver) }
        let t0 = Date()
        try await mpv.load(url: mkvURL, startPosition: 0.75, headers: nil)
        let loadMs = Int(Date().timeIntervalSince(t0) * 1000)

        try await MainActor.run {
            try expectEqual(mpv.state, .ready, "MPVBackend state should be .ready")
            try expect(mpv.duration >= 2.5, "4K MKV duration should be >= 2.5s (got \(mpv.duration))")
            try expectEqual(driver.lastLoadedWidth, 3840, "4K width must be 3840")
            try expectEqual(driver.lastLoadedHeight, 2160, "4K height must be 2160")
            try expect(driver.lastLoadedVideoCodec?.lowercased().contains("hevc") == true, "Video codec must be HEVC (got \(driver.lastLoadedVideoCodec ?? "nil"))")
            try expect(mpv.audioTracks.count >= 1, "Audio track must be detected")
            try expect(mpv.subtitleTracks.contains(where: { $0.codec?.lowercased() == "ass" }), "Embedded ASS subtitle track must be detected")

            mpv.play()
            try expectEqual(mpv.state, .playing, "MPVBackend playing")
        }

        // 真实播放推进回归：让 libmpv 真实播放 ~700ms，验证采样时钟与暂停前取最新 time-pos 均推进
        let timeAtPlayStart = await MainActor.run { mpv.currentTime }
        try await Task.sleep(nanoseconds: 700_000_000)

        try await MainActor.run {
            let sampledWhilePlaying = mpv.currentTime
            try expect(sampledWhilePlaying > timeAtPlayStart + 0.25, "MPV periodic clock sampling must advance currentTime while playing (start=\(timeAtPlayStart), sampled=\(sampledWhilePlaying))")

            mpv.pause()
            try expectEqual(mpv.state, .paused, "MPVBackend paused")
            let timeAtPause = mpv.currentTime
            try expect(timeAtPause >= sampledWhilePlaying, "MPV pause() must capture latest time-pos (paused=\(timeAtPause), sampled=\(sampledWhilePlaying))")

            mpv.seek(to: 1.5, exact: true)
            mpv.setRate(1.25)
            mpv.setSubtitleDelay(0.2)
            let embeddedCount = mpv.subtitleTracks.count
            mpv.loadExternalSubtitle(url: assURL)
            let second = assURL.deletingLastPathComponent().appendingPathComponent("replacement.ass")
            try FileManager.default.copyItem(at: assURL, to: second)
            mpv.loadExternalSubtitle(url: second)
            try expectEqual(mpv.subtitleTracks.count, embeddedCount + 1, "only one external track")
            try expectEqual(mpv.subtitleTracks.filter(\.isSelected).map(\.title), ["外挂 · replacement.ass"], "actual MPV selection")
            let codecs = driver.queryStringProperty("decoder-list") ?? ""
            for codec in ["vvc", "theora", "dnxhd"] {
                try expect(codecs.contains(codec), "Missing decoder " + codec + ". Rebuild LibmpvDynamic.")
            }
            let smi = second.deletingPathExtension().appendingPathExtension("smi")
            try """
            <SAMI>
            <HEAD><TITLE>Orbiray</TITLE></HEAD>
            <BODY>
            <SYNC Start=0><P>Orbiray
            <SYNC Start=2200><P>&nbsp;
            </BODY>
            </SAMI>
            """.write(to: smi, atomically: true, encoding: .utf8)
            mpv.loadExternalSubtitle(url: smi)
            try expectEqual(mpv.subtitleTracks.count, embeddedCount + 1, "SMI replaces previous external subtitle")
            try expectEqual(mpv.subtitleTracks.first(where: \.isSelected)?.codec, "sami", "SMI selected")
            var settings = PlaybackTuning()
            settings.secondary = mpv.subtitleTracks.first(where: { !$0.isSelected })?.id ?? -1
            settings.normalize = true
            settings.compression = true
            settings.mid = -2
            settings.mapping = "bt.2390"
            settings.peak = 600
            settings.deband = true
            settings.scaler = "ewa_lanczossharp"
            settings.subtitleSize = 120
            try expect(settings.secondary >= 0 && driver.apply(settings), "Apply advanced playback settings")
            try expectEqual(driver.queryStringProperty("secondary-sid"), String(settings.secondary), "Secondary subtitle active")
            try expect(driver.queryStringProperty("af")?.contains("acompressor") == true, "Audio filter chain active")
            try expectEqual(driver.queryStringProperty("target-peak"), "600", "Target peak")
            try expect(driver.apply(PlaybackTuning()), "Reset playback settings")
            try expectEqual(driver.queryStringProperty("secondary-sid"), "no", "Secondary subtitle reset")
            mpv.selectSubtitleTrack(id: -1)
            try expect(!mpv.subtitleTracks.contains(where: \.isSelected), "subtitle off")
            mpv.stop()
            try expectEqual(mpv.state, .idle, "MPV stop() should reset to idle and release handle")
            print("       (dylib: \(driver.loadedDylibPath ?? "unknown"), api: \(driver.clientAPIVersion), 4K HEVC MKV+ASS load: \(loadMs) ms, clock advanced \(String(format: "%.2f", timeAtPlayStart))s -> \(String(format: "%.2f", timeAtPause))s)")
        }

        // Verify streaming the same 4K HEVC MKV via LocalVFS -> LocalHTTPStreamProxy -> DynamicLibMPVDriver with resume position
        let localVFS = LocalVFS(rootURL: mkvURL.deletingLastPathComponent())
        let handle = try await localVFS.openFile(at: mkvURL.lastPathComponent)
        let proxy = LocalHTTPStreamProxy(chunkSize: 128 * 1024, maxCacheBytesPerResource: 1024 * 1024)
        let reg = try await proxy.register(handle: handle, filename: "stream")
        defer { Task { await proxy.stop() } }

        let router = await MainActor.run { PlayerSessionController(mpvBackend: mpv) }
        try await router.load(url: reg.url, startPosition: 1.0, autoPlay: false)
        try await MainActor.run {
            try expectEqual(driver.lastLoadedWidth, 3840, "Loopback-streamed MKV width must be 3840")
            try expect(mpv.duration >= 2.5, "Loopback-streamed MKV duration >= 2.5s")
            mpv.stop()
        }
        await proxy.unregister(token: reg.token)
    }

    static func testMultiContainerCodecMatrix() async throws {
        let samples = try generateMultiCodecSyntheticSamples()
        defer { try? FileManager.default.removeItem(at: samples.dir) }

        // 1. MP4 (H.264 + AAC) via AVBackend: clock advancement, rapid forward/back seek, pause clock capture, resume
        let av = await MainActor.run { AVBackend() }
        try await av.load(url: samples.mp4H264, startPosition: 0.4)
        await MainActor.run { av.play() }
        try await Task.sleep(nanoseconds: 600_000_000)
        try await MainActor.run {
            av.pause()
            try expect(av.currentTime > 0.7, "MP4 AVBackend clock must advance before pause (got \(av.currentTime))")
            // Rapid seek forward then backward; final position must win
            av.seek(to: 2.8, exact: true)
            av.seek(to: 1.5, exact: true)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        try await MainActor.run {
            try expect(abs(av.currentTime - 1.5) < 0.25, "MP4 AVBackend rapid seek should settle near 1.5s (got \(av.currentTime))")
            av.stop()
        }
        // Resume at 2.1s
        try await av.load(url: samples.mp4H264, startPosition: 2.1)
        try await MainActor.run {
            try expect(abs(av.currentTime - 2.1) < 0.2, "MP4 AVBackend resume startPosition=2.1s (got \(av.currentTime))")
            av.stop()
        }

        // 2. MOV (HEVC + AAC) via AVBackend: clock, seek, resume
        try await av.load(url: samples.movHEVC, startPosition: 0.5)
        await MainActor.run { av.play() }
        try await Task.sleep(nanoseconds: 500_000_000)
        try await MainActor.run {
            av.pause()
            try expect(av.currentTime > 0.75, "MOV HEVC AVBackend clock must advance (got \(av.currentTime))")
            av.seek(to: 2.0, exact: true)
            av.stop()
        }

        // 3. MKV (H.264 + Dual Audio FLAC/AAC + Embedded SRT) via DynamicLibMPVDriver
        let mpvDriver = await MainActor.run { DynamicLibMPVDriver(headlessMode: true) }
        let mpv = await MainActor.run { MPVBackend(driver: mpvDriver) }
        try await mpv.load(url: samples.mkvDualAudioSRT, startPosition: 0.5)
        try await MainActor.run {
            try expect(mpv.audioTracks.count == 2, "MKV dual-audio must expose 2 audio tracks (got \(mpv.audioTracks.count))")
            try expect(mpv.subtitleTracks.count >= 1, "MKV embedded SRT must be exposed")
            mpv.selectAudioTrack(id: 2)
            mpv.play()
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        try await MainActor.run {
            mpv.pause()
            let pausedAt = mpv.currentTime
            try expect(pausedAt > 0.8, "MKV H.264/FLAC MPV clock must advance (got \(pausedAt))")
            mpv.seek(to: 2.2, exact: true)
            mpv.stop()
        }
        // Resume MKV at 2.2s
        try await mpv.load(url: samples.mkvDualAudioSRT, startPosition: 2.2)
        try await MainActor.run {
            try expect(abs(mpv.currentTime - 2.2) < 0.35, "MKV resume startPosition=2.2s (got \(mpv.currentTime))")
            mpv.stop()
        }

        // Hi10P cannot rely on the native H.264 hardware path.
        let high10 = samples.mkvDualAudioSRT.deletingLastPathComponent()
            .appendingPathComponent("[GB][1080P][H.264-10bit flac].mkv")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=24:duration=3",
                       "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
                       "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
                       "-c:a", "flac", high10.path], label: "Hi10P FLAC")
        let router = await MainActor.run { PlayerSessionController(mpvBackend: mpv) }
        try await router.load(url: high10)
        try await Task.sleep(for: .milliseconds(900))
        try await MainActor.run {
            try expect(router.activeBackendType == .mpv && mpv.currentTime > 0.3 && !mpv.audioTracks.isEmpty,
                       "Hi10P MKV playback must advance with FLAC")
            router.stop()
        }

        // 4. WebM (VP9 + Opus) via DynamicLibMPVDriver
        try await mpv.load(url: samples.webmVP9Opus, startPosition: 0.4)
        await MainActor.run { mpv.play() }
        try await Task.sleep(nanoseconds: 600_000_000)
        try await MainActor.run {
            mpv.pause()
            try expect(mpv.currentTime > 0.7, "WebM VP9+Opus MPV clock must advance (got \(mpv.currentTime))")
            try expect(mpvDriver.lastLoadedVideoCodec?.lowercased().contains("vp9") == true, "WebM codec must be vp9 (got \(mpvDriver.lastLoadedVideoCodec ?? "nil"))")
            mpv.seek(to: 2.0, exact: true)
            mpv.stop()
        }

        // 5. Real DynamicLibMPVDriver genuine EOF vs truncated-MKV premature EOF regression
        let shortMkv = samples.dir.appendingPathComponent("short-eof.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15:duration=1.2",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1.2",
            "-c:v", "h264_videotoolbox", "-b:v", "300k",
            "-c:a", "aac", "-b:a", "64k",
            shortMkv.path
        ], label: "short-eof.mkv")
        try await mpv.load(url: shortMkv, startPosition: 0.5)
        await MainActor.run { mpv.play() }
        var reachedRealEnd = false
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 150_000_000)
            let isEnded = await MainActor.run { mpv.state == .ended }
            if isEnded {
                reachedRealEnd = true
                break
            }
        }
        let didReachRealEnd = reachedRealEnd
        try await MainActor.run {
            try expect(didReachRealEnd, "Healthy short MKV must reach .ended at natural EOF (state=\(mpv.state), t=\(mpv.currentTime)/\(mpv.duration))")
            try expect(mpv.currentTime >= mpv.duration - 0.1, "Natural EOF should advance currentTime to duration")
            mpv.stop()
        }

        // Truncated 12s MKV (~30% bytes): seeking/playing into truncation must NOT falsely mark .ended or inflate to 100%
        let fullLongMkv = samples.dir.appendingPathComponent("long-full.mkv")
        let truncatedMkv = samples.dir.appendingPathComponent("long-truncated.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15:duration=12",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=12",
            "-c:v", "h264_videotoolbox", "-b:v", "400k",
            "-c:a", "aac", "-b:a", "64k",
            fullLongMkv.path
        ], label: "long-full.mkv")
        let fullBytes = try Data(contentsOf: fullLongMkv)
        let cutLength = max(32 * 1024, (fullBytes.count * 30) / 100)
        try fullBytes.prefix(cutLength).write(to: truncatedMkv)

        try await mpv.load(url: truncatedMkv, startPosition: 0)
        await MainActor.run {
            mpv.play()
            mpv.seek(to: 7.5, exact: false)
        }
        var observedPrematureFailure = false
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 150_000_000)
            let snap: (PlayerState, Double, Double) = await MainActor.run {
                mpv.refreshClockFromDriver()
                return (mpv.state, mpv.currentTime, mpv.duration)
            }
            if snap.0 == .ended {
                throw Failure(message: "Truncated MKV must NEVER be marked .ended (t=\(snap.1)/\(snap.2))")
            }
            if case .failed = snap.0 {
                try expect(snap.1 < snap.2 - 1.5, "Truncated MKV failure must preserve actual time without inflating to duration (t=\(snap.1)/\(snap.2))")
                observedPrematureFailure = true
                break
            }
        }
        let didObservePrematureFailure = observedPrematureFailure
        try await MainActor.run {
            try expect(didObservePrematureFailure, "Truncated MKV must report .failed on premature EOF (state=\(mpv.state), t=\(mpv.currentTime)/\(mpv.duration))")
            mpv.stop()
        }
        print("       (verified MP4 H.264/AAC, MOV HEVC/AAC, MKV H.264/FLAC+AAC+SRT, WebM VP9/Opus, Real EOF & Truncated MKV Premature EOF)")
    }

    static func testRealDynamicLibSMB2() async throws {
        let client = DynamicLibSMB2Client()
        try expect(client.isDynamicLibraryAvailable, "Libsmb2.framework must be loaded via dlopen")
        let ok = try await client.probeContextLifecycle()
        try expect(ok, "smb2_init_context + smb2_destroy_context must succeed")
        print("       (dylib: \(client.loadedDylibPath ?? "unknown"))")
    }

    static func testCorePlayerAVFallback() async throws {
        let mp4URL = try await generateSyntheticMP4(durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: mp4URL) }

        let failingDriver = await MainActor.run {
            let d = MockMPVDriver()
            d.shouldFailLoad = true
            return d
        }
        let controller = await MainActor.run {
            PlayerSessionController(mpvBackend: MPVBackend(driver: failingDriver), avBackend: AVBackend())
        }

        try await controller.load(
            url: mp4URL,
            startPosition: 0.5,
            hints: MediaRoutingHints(containerExtension: "mkv"),
            autoPlay: true
        )

        try await MainActor.run {
            try expectEqual(controller.activeBackendType, .avPlayer, "Router must fall back to AVBackend when MPV fails")
            try expect(controller.lastFallbackNotice != nil, "Fallback notice should be recorded")
            try expect(controller.duration > 1.5, "Synthetic MP4 duration should be > 1.5s")
            try expectEqual(controller.state, .playing, "Controller should enter playing state")
            controller.seek(to: 1.0, exact: true)
            controller.pause()
            controller.stop()
        }
    }

    static func testVFSAndLoopbackPlayback() async throws {
        let mp4URL = try await generateSyntheticMP4(durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: mp4URL) }
        let mp4Bytes = try Data(contentsOf: mp4URL)

        let dir = mp4URL.deletingLastPathComponent()
        let localVFS = LocalVFS(rootURL: dir)
        var traversalBlocked = false
        do {
            _ = try await localVFS.stat(at: "../etc/passwd")
        } catch let e as VFSError {
            if case .invalidPath = e { traversalBlocked = true }
        }
        try expect(traversalBlocked, "LocalVFS must block path traversal")

        let smbClient = MockLibSMB2Client(files: ["Movies/sample.mp4": mp4Bytes])
        let smbVFS = SMBVFS(
            endpoint: SMBEndpoint(host: "nas.local", port: 445, share: "media", rootPath: "Movies"),
            client: smbClient
        )
        let handle = try await smbVFS.openFile(at: "sample.mp4")
        let proxy = LocalHTTPStreamProxy(chunkSize: 64 * 1024, maxCacheBytesPerResource: 256 * 1024)
        let reg = try await proxy.register(handle: handle, filename: "sample.mp4")

        let session = URLSession(configuration: .ephemeral)

        var headReq = URLRequest(url: reg.url)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await session.data(for: headReq)
        try expectEqual((headResp as? HTTPURLResponse)?.statusCode, 200, "HEAD status")

        // Verify query string on proxy URL does not break token extraction
        let queryURL = URL(string: "\(reg.url.absoluteString)?cachebust=1")!
        var queryHeadReq = URLRequest(url: queryURL)
        queryHeadReq.httpMethod = "HEAD"
        let (_, queryHeadResp) = try await session.data(for: queryHeadReq)
        try expectEqual((queryHeadResp as? HTTPURLResponse)?.statusCode, 200, "HEAD with query string must return 200")

        var rangeReq = URLRequest(url: reg.url)
        rangeReq.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await session.data(for: rangeReq)
        try expectEqual((partialResp as? HTTPURLResponse)?.statusCode, 206, "206 Partial Content")
        try expectEqual(partialData, mp4Bytes.subdata(in: 0..<1024), "Partial byte range content")

        var badRangeReq = URLRequest(url: reg.url)
        badRangeReq.setValue("bytes=999999999-", forHTTPHeaderField: "Range")
        let (_, badRangeResp) = try await session.data(for: badRangeReq)
        try expectEqual((badRangeResp as? HTTPURLResponse)?.statusCode, 416, "416 Range Not Satisfiable")

        let wrongTokenURL = URL(string: "http://127.0.0.1:\(reg.url.port!)/stream/invalid-token/sample.mp4")!
        let (_, forbiddenResp) = try await session.data(from: wrongTokenURL)
        try expectEqual((forbiddenResp as? HTTPURLResponse)?.statusCode, 403, "403 Forbidden for wrong token")

        let av = await MainActor.run { AVBackend() }
        try await av.load(url: reg.url, startPosition: 0)
        try await MainActor.run {
            try expect(av.duration > 1.5, "AVBackend must load duration over LocalHTTPStreamProxy")
            av.play()
            av.stop()
        }

        await proxy.unregister(token: reg.token)
        let (_, revokedResp) = try await session.data(from: reg.url)
        try expectEqual((revokedResp as? HTTPURLResponse)?.statusCode, 403, "Revoked token must return 403")
        let closedCount = await smbClient.closedCount
        try expectEqual(closedCount, 1, "Unregister must close underlying SMB file handle")
        await proxy.stop()
    }

    static func testM1M2ContractAndScanner() async throws {
        // 1. Test VFSScanner recursive discovery, .nfo + local poster pairing, and <=200 / <=4MiB batching
        let scanRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-scan-\(UUID().uuidString)", isDirectory: true)
        let showDir = scanRoot.appendingPathComponent("ThreeBody", isDirectory: true)
        try FileManager.default.createDirectory(at: showDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scanRoot) }

        try Data("fake-mkv".utf8).write(to: showDir.appendingPathComponent("ThreeBody.S01E01.mkv"))
        try Data("<episodedetails><title>Ep 1</title></episodedetails>".utf8).write(to: showDir.appendingPathComponent("ThreeBody.S01E01.nfo"))
        try Data("fake-jpg".utf8).write(to: showDir.appendingPathComponent("poster.jpg"))

        let scanned = try await VFSScanner().scan(fileSystem: LocalVFS(rootURL: scanRoot))
        try expectEqual(scanned.count, 1, "Scanner should find 1 playable video")
        try expectEqual(scanned.first?.relativePath, "ThreeBody/ThreeBody.S01E01.mkv", "Relative path")
        try expectEqual(scanned.first?.posterPath, "ThreeBody/poster.jpg", "Local poster relative path")
        try expect(scanned.first?.nfoXML?.contains("<title>Ep 1</title>") == true, "NFO XML read")

        let syntheticMany = (0..<205).map { ScannedVFSFile(relativePath: "Show/S01E\($0).mkv") }
        let batches = VFSScanner.makeBatches(from: syntheticMany)
        try expectEqual(batches.count, 2, "205 items must split into 2 batches (<=200 each)")
        try expectEqual(batches[0].count, 200, "First batch size 200")
        try expectEqual(batches[1].count, 5, "Second batch size 5")

        // 2. Test NetworkClient M2 scan/home/item + M1 409
        StubURLProtocol.handler = { req in
            let url = req.url!
            let key = "\(req.httpMethod ?? "GET") \(url.path)"
            let payload: (Int, Any)
            switch key {
            case "POST /api/v1/auth/login":
                payload = (200, ["access_token": "tok_1", "refresh_token": "ref_1", "expires_in": 900, "user_id": "u_1"])
            case "POST /api/v1/sources/s_1/scan":
                payload = (200, ["added": 1, "updated": 0, "unchanged": 0, "skipped": 0, "warnings": 0])
            case "GET /api/v1/library/home":
                let card: [String: Any] = [
                    "id": "lib_1", "source_id": "s_1", "file_id": "file_1",
                    "relative_path": "ThreeBody/ThreeBody.S01E01.mkv",
                    "media_type": "tv_show", "title": "三体", "updated_at": 1797268000,
                    "season_number": 1, "episode_number": 1,
                    "progress": [
                        "item_id": "file_1", "position_sec": 900.0, "duration_sec": 2700.0,
                        "is_watched": false, "revision": 2, "updated_at": 1797268000
                    ]
                ]
                payload = (200, ["continue_watching": [card], "recently_added": [card], "movies": [], "tv_shows": [card]])
            case "GET /api/v1/library/items/lib_1":
                let ep: [String: Any] = [
                    "id": "lib_1", "source_id": "s_1", "file_id": "file_1",
                    "relative_path": "ThreeBody/ThreeBody.S01E01.mkv",
                    "media_type": "tv_show", "title": "三体", "updated_at": 1797268000,
                    "season_number": 1, "episode_number": 1
                ]
                payload = (200, [
                    "id": "lib_1", "source_id": "s_1", "file_id": "file_1",
                    "relative_path": "ThreeBody/ThreeBody.S01E01.mkv",
                    "media_type": "tv_show", "title": "三体", "updated_at": 1797268000,
                    "files": [ep]
                ])
            case "PUT /api/v1/progress/file_1":
                payload = (409, ["item_id": "file_1", "position_sec": 900.0, "duration_sec": 2700.0, "is_watched": false, "revision": 3, "updated_at": 1797268010])
            default:
                payload = (404, ["error": "not found"])
            }
            let data = try JSONSerialization.data(withJSONObject: payload.1)
            let http = HTTPURLResponse(url: url, statusCode: payload.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (http, data)
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let client = OrbirayAPIClient(session: URLSession(configuration: cfg))

        _ = try await client.login(username: "u", password: "password123")
        let scanResp = try await client.scanSourceBatched(
            id: "s_1",
            files: scanned.map { ScanFilePayload(relativePath: $0.relativePath, sizeBytes: $0.sizeBytes, modifiedAt: $0.modifiedAt, nfoXML: $0.nfoXML, posterPath: $0.posterPath) }
        )
        try expectEqual(scanResp.added, 1, "scan added count")

        let home = try await client.getLibraryHome()
        try expectEqual(home.continueWatching.first?.fileId, "file_1", "home continue_watching file_id")
        try expectEqual(home.continueWatching.first?.progress?.positionSec, 900.0, "home progress resume position")

        let detail = try await client.getLibraryItem(id: "lib_1")
        try expectEqual(detail.files.count, 1, "detail files count")
        try expectEqual(detail.files.first?.fileId, "file_1", "episode file_id")

        // Reentrancy regression
        let slow = SlowReentrancyClient()
        let queue = OfflineProgressQueue()
        let e1 = PendingProgressEvent(itemId: "i_1", eventId: "evt_1", positionSec: 10, durationSec: 100, isWatched: false, baseRevision: 0)
        let e2 = PendingProgressEvent(itemId: "i_1", eventId: "evt_2", positionSec: 25, durationSec: 100, isWatched: false, baseRevision: 1)
        await queue.enqueue(e1)
        async let f1 = queue.flush(using: slow)
        try await Task.sleep(nanoseconds: 30_000_000)
        await queue.enqueue(e2)
        let concurrent = await queue.flush(using: slow)
        let r1 = await f1
        try expectEqual(r1.syncedCount, 1, "First flush synced e1")
        try expectEqual(concurrent.syncedCount, 0, "Concurrent flush skipped")
        let pendingAfter1 = await queue.allPendingEvents()
        try expectEqual(pendingAfter1.map(\.eventId), ["evt_2"], "New event preserved during await")
    }

    static func testHUDAndSharedUI() async throws {
        try expectEqual(PlaybackTimeFormatter.format(3661), "1:01:01", "Time formatter")
        try expectEqual(PlaybackTimeFormatter.formatRate(1.25), "1.25x", "Rate formatter")
        var g = IOSHUDGestureState(brightness: 0.5, volume: 0.5)
        g.applyHorizontalSeek(deltaX: 50, baseTime: 100, duration: 200)
        try expect(abs((g.seekPreviewSeconds ?? 0) - 120) < 0.01, "Horizontal seek preview")

        try await MainActor.run {
            let vis = HUDVisibilityController(autoHideDelay: 5)
            vis.toggle(isPlaying: false)
            try expect(!vis.isVisible, "HUD should hide after toggle")
            vis.reveal(isPlaying: false)
            try expect(vis.isVisible, "HUD should reveal")

            let badges = MediaSpecBadges(resolution: "4k", hdrType: "dolby_vision", videoCodec: "hevc", audioCodec: "atmos")
            try expectEqual(badges.badgeLabels, ["4K", "Dolby Vision", "HEVC", "Dolby Atmos"], "Spec badge labels")
        }
    }
}
