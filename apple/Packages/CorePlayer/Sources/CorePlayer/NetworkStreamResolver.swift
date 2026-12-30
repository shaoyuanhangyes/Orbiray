import Foundation

/// 解析后的网络流清晰度/轨道候选项。
public struct ResolvedStreamQuality: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let streamURL: URL
    public let audioURL: URL?
    public let ext: String?
    public let height: Int?
    public let headers: [String: String]

    public init(
        id: String,
        label: String,
        streamURL: URL,
        audioURL: URL? = nil,
        ext: String? = nil,
        height: Int? = nil,
        headers: [String: String] = [:]
    ) {
        self.id = id
        self.label = label
        self.streamURL = streamURL
        self.audioURL = audioURL
        self.ext = ext
        self.height = height
        self.headers = headers
    }
}

public struct ResolvedNetworkStream: Equatable, Sendable {
    public let originalURL: URL
    public let title: String
    public let qualities: [ResolvedStreamQuality]
    public let subtitleURLs: [(label: String, url: URL)]
    public let usedYTDLP: Bool
    public let note: String?

    public static func == (lhs: ResolvedNetworkStream, rhs: ResolvedNetworkStream) -> Bool {
        lhs.originalURL == rhs.originalURL
            && lhs.title == rhs.title
            && lhs.qualities == rhs.qualities
            && lhs.usedYTDLP == rhs.usedYTDLP
            && lhs.note == rhs.note
            && lhs.subtitleURLs.map(\.url) == rhs.subtitleURLs.map(\.url)
    }
}

/// 浏览器/CLI 唤起深链解析结果（`orbiray://open?url=...&start=30&music=1`）。
public struct OrbirayDeepLink: Equatable, Sendable {
    public let targetURL: URL
    public let startSeconds: Double
    public let musicMode: Bool
    public let newWindow: Bool
    public let title: String?

    public static func parse(_ url: URL) -> OrbirayDeepLink? {
        guard url.scheme?.lowercased() == "orbiray" else { return nil }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        func param(_ name: String) -> String? {
            queryItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
        }
        guard let rawTarget = param("url")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTarget.isEmpty else {
            return nil
        }
        let target: URL
        if let validStream = NetworkStreamResolver.validatedURL(from: rawTarget) {
            target = validStream
        } else if let parsed = URL(string: rawTarget), parsed.scheme?.lowercased() == "file" {
            let host = parsed.host?.lowercased() ?? ""
            guard host.isEmpty || host == "localhost" else { return nil }
            target = parsed.standardizedFileURL
        } else if rawTarget.hasPrefix("/") {
            target = URL(fileURLWithPath: rawTarget).standardizedFileURL
        } else {
            return nil
        }
        let rawStart = param("start").flatMap(Double.init)
        let start: Double = {
            guard let v = rawStart, v.isFinite else { return 0 }
            return min(max(0, v), 86400.0 * 30.0)
        }()
        let music = ["1", "true", "yes"].contains(param("music")?.lowercased() ?? "")
        let newWin = ["1", "true", "yes"].contains(param("new-window")?.lowercased() ?? "")
        return OrbirayDeepLink(
            targetURL: target,
            startSeconds: start,
            musicMode: music,
            newWindow: newWin,
            title: param("title")
        )
    }
}

/// 网络流 URL 验证与 macOS `yt-dlp` 解析器（零 shell 注入、支持清晰度选择与站点字幕提取）。
public enum NetworkStreamResolver {
    public static let allowedStreamSchemes: Set<String> = ["http", "https", "rtsp", "rtmp", "rtmps", "hls", "mms", "mmsh"]
    public static let ytdlpCustomPathKey = "Orbiray.ytdlp.customPath.v1"

    private static let directMediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "m3u8", "mpd", "ts", "m2ts",
        "avi", "flv", "wmv", "mp3", "flac", "aac", "m4a", "wav", "opus", "ogg"
    ]

    public static func validatedURL(from rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedStreamSchemes.contains(scheme),
              url.host != nil else {
            return nil
        }
        return url
    }

    public static func isLikelyDirectMediaURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if ["rtsp", "rtmp", "rtmps", "hls", "mms", "mmsh"].contains(scheme) {
            return true
        }
        let ext = url.pathExtension.lowercased()
        return directMediaExtensions.contains(ext)
    }

    #if os(macOS)
    /// 查找本机可用的 `yt-dlp` 可执行文件路径（优先用户设置，其次 Homebrew / 系统路径）。
    public static func locateYTDLP(defaults: UserDefaults = .standard) -> String? {
        let fm = FileManager.default
        if let custom = defaults.string(forKey: ytdlpCustomPathKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty, fm.isExecutableFile(atPath: custom) {
            return custom
        }
        let candidates = [
            "/opt/homebrew/bin/yt-dlp",
            "/usr/local/bin/yt-dlp",
            "/usr/bin/yt-dlp",
            "\(NSHomeDirectory())/.local/bin/yt-dlp"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }
    #else
    public static func locateYTDLP(defaults: UserDefaults = .standard) -> String? { nil }
    #endif

    /// 解析任意网络流链接：直链直接返回；网页视频链接在 macOS 若检测到 `yt-dlp` 自动解析画质、请求头与字幕。
    public static func resolve(rawInput: String, useYTDLPWhenAvailable: Bool = true) async throws -> ResolvedNetworkStream {
        guard let url = validatedURL(from: rawInput) else {
            throw PlayerError.invalidMediaURL(uiText("请输入有效的 http / https / rtsp / rtmp 链接", "Enter a valid http / https / rtsp / rtmp URL"))
        }

        if isLikelyDirectMediaURL(url) || !useYTDLPWhenAvailable {
            let title = url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent
            let ext = url.pathExtension.isEmpty ? nil : url.pathExtension.lowercased()
            let direct = ResolvedStreamQuality(id: "direct", label: uiText("直连原画", "Direct Stream"), streamURL: url, ext: ext)
            return ResolvedNetworkStream(originalURL: url, title: title, qualities: [direct], subtitleURLs: [], usedYTDLP: false, note: nil)
        }

        #if os(macOS)
        if let binary = locateYTDLP() {
            if let parsed = try await resolveWithYTDLP(binaryPath: binary, url: url) {
                return parsed
            }
        }
        #endif

        let title = url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent
        let fallback = ResolvedStreamQuality(id: "direct", label: uiText("直接尝试播放", "Direct Playback"), streamURL: url, ext: nil)
        #if os(macOS)
        let hint = locateYTDLP() == nil
            ? uiText("未检测到 yt-dlp（可运行 brew install yt-dlp 或在设置中指定路径以解析网页视频）。已尝试直连播放。", "yt-dlp not detected (install via 'brew install yt-dlp' or configure path in Settings). Trying direct playback.")
            : nil
        #else
        let hint = uiText("移动端直接播放标准视频/HLS 流链接（网页站点解析仅支持 macOS yt-dlp）。", "Direct media/HLS stream playback (webpage parsing via yt-dlp is macOS-only).")
        #endif
        return ResolvedNetworkStream(originalURL: url, title: title, qualities: [fallback], subtitleURLs: [], usedYTDLP: false, note: hint)
    }

    #if os(macOS)
    private final class ProcessCancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func isCancelled() -> Bool {
            lock.withLock { cancelled }
        }

        func attach(process: Process) -> Bool {
            lock.withLock {
                if cancelled { return false }
                self.process = process
                return true
            }
        }

        func cancel() {
            let proc: Process? = lock.withLock {
                cancelled = true
                return process
            }
            if let proc, proc.isRunning {
                proc.terminate()
                let pid = proc.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if proc.isRunning && pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
            }
        }

        func clear() {
            lock.withLock {
                process = nil
            }
        }
    }

    private static func resolveWithYTDLP(binaryPath: String, url: URL) async throws -> ResolvedNetworkStream? {
        let cancelBox = ProcessCancelBox()
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: binaryPath)
                    proc.arguments = ["--ignore-config", "--dump-single-json", "--no-playlist", "--no-warnings", "--", url.absoluteString]
                    let outPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = FileHandle.nullDevice
                    guard cancelBox.attach(process: proc) else {
                        continuation.resume(returning: Data())
                        return
                    }
                    defer {
                        cancelBox.clear()
                    }
                    do {
                        try proc.run()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    // 若取消恰好发生在 attach 与 proc.run() 之间，立即终止子进程并等待退出，绝不残留孤儿进程。
                    if cancelBox.isCancelled() {
                        cancelBox.cancel()
                        proc.waitUntilExit()
                        continuation.resume(returning: Data())
                        return
                    }
                    let deadline = DispatchTime.now() + .seconds(20)
                    let group = DispatchGroup()
                    group.enter()
                    var output = Data()
                    DispatchQueue.global(qos: .utility).async {
                        output = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
                        group.leave()
                    }
                    if group.wait(timeout: deadline) == .timedOut {
                        cancelBox.cancel()
                        _ = group.wait(timeout: .now() + 1.5)
                        if !proc.isRunning { proc.waitUntilExit() }
                        continuation.resume(returning: Data())
                        return
                    }
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0, !output.isEmpty else {
                        continuation.resume(returning: Data())
                        return
                    }
                    continuation.resume(returning: output)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        guard !data.isEmpty else { return nil }
        return parseYTDLPJSON(data, originalURL: url)
    }
    #endif

    /// 纯函数解析 `yt-dlp --dump-single-json` 输出（可供单元测试直接验证）。
    public static func parseYTDLPJSON(_ data: Data, originalURL: URL) -> ResolvedNetworkStream? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let title = (root["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? originalURL.host ?? "Stream"
        let rootHeaders = (root["http_headers"] as? [String: String]) ?? [:]

        var qualities: [ResolvedStreamQuality] = []
        if let formats = root["formats"] as? [[String: Any]] {
            // 优先选带音视频合并流（vcodec != none && acodec != none），仅在 HLS 未显式标记无音轨时允许作为候选，绝不把纯视频无声流排为默认最高画质。
            let progressive = formats.compactMap { f -> ResolvedStreamQuality? in
                guard let uStr = f["url"] as? String, let streamURL = validatedURL(from: uStr) else { return nil }
                let rawVCodec = (f["vcodec"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let rawACodec = (f["acodec"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let proto = (f["protocol"] as? String ?? "").lowercased()
                let hasVideo = (rawVCodec ?? "none") != "none"
                let hasAudio: Bool
                if let ac = rawACodec, !ac.isEmpty {
                    hasAudio = (ac != "none")
                } else {
                    hasAudio = proto.contains("m3u8")
                }
                guard hasVideo && hasAudio else { return nil }
                let fid = (f["format_id"] as? String) ?? UUID().uuidString
                let height = f["height"] as? Int
                let ext = f["ext"] as? String
                let note = f["format_note"] as? String
                let labelParts = [height.map { "\($0)p" } ?? note, ext?.uppercased()].compactMap { $0 }
                let label = labelParts.isEmpty ? fid : labelParts.joined(separator: " · ")
                let headers = (f["http_headers"] as? [String: String]) ?? rootHeaders
                return ResolvedStreamQuality(id: fid, label: label, streamURL: streamURL, ext: ext, height: height, headers: headers)
            }
            // 按清晰度降序去重
            var seenHeight = Set<String>()
            for q in progressive.sorted(by: { ($0.height ?? 0) > ($1.height ?? 0) }) {
                let dedupKey = "\(q.height ?? -1)#\(q.ext ?? "")"
                if seenHeight.insert(dedupKey).inserted {
                    qualities.append(q)
                }
            }
        }
        if qualities.isEmpty, let directStr = root["url"] as? String, let directURL = validatedURL(from: directStr) {
            let ext = root["ext"] as? String
            qualities.append(ResolvedStreamQuality(
                id: "best",
                label: uiText("默认最佳", "Best"),
                streamURL: directURL,
                ext: ext,
                headers: rootHeaders
            ))
        }
        guard !qualities.isEmpty else { return nil }

        var subtitles: [(label: String, url: URL)] = []
        if let subsDict = root["subtitles"] as? [String: [[String: Any]]] {
            for (lang, entries) in subsDict.sorted(by: { $0.key < $1.key }) {
                if let preferred = entries.first(where: { ["vtt", "srt", "ass"].contains(($0["ext"] as? String ?? "").lowercased()) }) ?? entries.first,
                   let uStr = preferred["url"] as? String,
                   let subURL = validatedURL(from: uStr) {
                    let name = (preferred["name"] as? String) ?? lang
                    subtitles.append((label: name, url: subURL))
                }
            }
        }
        return ResolvedNetworkStream(
            originalURL: originalURL,
            title: title,
            qualities: qualities,
            subtitleURLs: subtitles,
            usedYTDLP: true,
            note: nil
        )
    }
}
