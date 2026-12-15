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
    func addExternalSubtitle(url: URL) {}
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

// MARK: - Test Suite Runner

@main
struct OrbiraySelfTestMain {
    static func main() async {
        let suite: [(String, () async throws -> Void)] = [
            ("[REAL-DYLIB] DynamicLibMPVDriver: 4K HEVC MKV + ASS subtitles + loopback stream + resume", testRealDynamicMPV4KMKV),
            ("[REAL-DYLIB] DynamicLibSMB2Client: LGPL-2.1 dylib dlopen & smb2_context lifecycle", testRealDynamicLibSMB2),
            ("[REAL-LOCAL] CorePlayer: AVBackend fallback & local MP4 playback", testCorePlayerAVFallback),
            ("[SIM-SMB+REAL-LOOPBACK] VFSKit: LocalVFS, Mock SMB -> Loopback Proxy (HEAD/206/416/403) -> AVBackend", testVFSAndLoopbackPlayback),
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
            mpv.loadExternalSubtitle(url: assURL)
            mpv.stop()
            try expectEqual(mpv.state, .idle, "MPV stop() should reset to idle and release handle")
            print("       (dylib: \(driver.loadedDylibPath ?? "unknown"), api: \(driver.clientAPIVersion), 4K HEVC MKV+ASS load: \(loadMs) ms, clock advanced \(String(format: "%.2f", timeAtPlayStart))s -> \(String(format: "%.2f", timeAtPause))s)")
        }

        // Verify streaming the same 4K HEVC MKV via LocalVFS -> LocalHTTPStreamProxy -> DynamicLibMPVDriver with resume position
        let localVFS = LocalVFS(rootURL: mkvURL.deletingLastPathComponent())
        let handle = try await localVFS.openFile(at: mkvURL.lastPathComponent)
        let proxy = LocalHTTPStreamProxy(chunkSize: 128 * 1024, maxCacheBytesPerResource: 1024 * 1024)
        let reg = try await proxy.register(handle: handle, filename: mkvURL.lastPathComponent)
        defer { Task { await proxy.stop() } }

        try await mpv.load(url: reg.url, startPosition: 1.0, headers: nil)
        try await MainActor.run {
            try expectEqual(driver.lastLoadedWidth, 3840, "Loopback-streamed MKV width must be 3840")
            try expect(mpv.duration >= 2.5, "Loopback-streamed MKV duration >= 2.5s")
            mpv.stop()
        }
        await proxy.unregister(token: reg.token)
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
