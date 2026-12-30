import CorePlayer
import CryptoKit
import Foundation
import SwiftUI

public struct OnlineSubtitleResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let fileId: Int
    public let fileName: String
    public let language: String
    public let releaseName: String
    public let downloadCount: Int
    public let season: Int?
    public let episode: Int?
    public let hearingImpaired: Bool
    public let score: Int

    public init(
        id: String,
        fileId: Int,
        fileName: String,
        language: String,
        releaseName: String,
        downloadCount: Int,
        season: Int? = nil,
        episode: Int? = nil,
        hearingImpaired: Bool = false,
        score: Int = 0
    ) {
        self.id = id
        self.fileId = fileId
        self.fileName = fileName
        self.language = language
        self.releaseName = releaseName
        self.downloadCount = downloadCount
        self.season = season
        self.episode = episode
        self.hearingImpaired = hearingImpaired
        self.score = score
    }
}

public struct OnlineSubtitleSearchReport: Equatable, Sendable {
    public let results: [OnlineSubtitleResult]
    public let message: String?

    public init(results: [OnlineSubtitleResult], message: String? = nil) {
        self.results = results
        self.message = message
    }
}

public enum OnlineSubtitleError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case unauthorized
    case rateLimited
    case emptyResponse
    case fileTooLarge
    case invalidSubtitleContent
    case invalidDownloadURL
    case networkFailure

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return uiText("请先在「设置 → 在线字幕」中配置 OpenSubtitles API Key。", "Configure your OpenSubtitles API Key in Settings → Online Subtitles first.")
        case .unauthorized:
            return uiText("OpenSubtitles 授权失败（HTTP 401/403），请检查 API Key。", "OpenSubtitles authorization failed (HTTP 401/403). Check your API Key.")
        case .rateLimited:
            return uiText("OpenSubtitles 请求频率受限（HTTP 429），请稍后再试。", "OpenSubtitles rate limit reached (HTTP 429). Try again later.")
        case .emptyResponse:
            return uiText("字幕文件内容为空或已失效。", "Subtitle file is empty or unavailable.")
        case .fileTooLarge:
            return uiText("字幕文件体积异常过大，已拒绝下载。", "Subtitle file exceeds size limit and was rejected.")
        case .invalidSubtitleContent:
            return uiText("下载内容不是有效的字幕文件。", "Downloaded content is not a valid subtitle file.")
        case .invalidDownloadURL:
            return uiText("无法获取有效的字幕下载地址。", "Could not resolve a valid subtitle download URL.")
        case .networkFailure:
            return uiText("网络连接失败，请稍后重试。", "Network request failed. Please try again.")
        }
    }
}

/// OpenSubtitles REST API v1 在线字幕搜索与下载服务。
/// 密钥仅由调用方从 Keychain 读取后以内存态 HTTP Header 传入，绝不硬编码、绝不写入 URL 或日志。
public actor OnlineSubtitleService {
    private let cacheDirectory: URL
    private let session: URLSession
    private let baseURL: URL

    public init(
        cacheDirectory: URL,
        urlSession: URLSession = URLSession(configuration: .ephemeral),
        baseURL: URL = URL(string: "https://api.opensubtitles.com/api/v1")!
    ) {
        self.cacheDirectory = cacheDirectory
        self.session = urlSession
        self.baseURL = baseURL
    }

    public func search(
        query: String,
        season: Int? = nil,
        episode: Int? = nil,
        languages: [String] = ["zh-cn", "zh-tw", "en"],
        apiKey: String?
    ) async -> OnlineSubtitleSearchReport {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedKey.isEmpty else {
            return OnlineSubtitleSearchReport(results: [], message: OnlineSubtitleError.missingAPIKey.localizedDescription)
        }
        let cleanedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedQuery.isEmpty else {
            return OnlineSubtitleSearchReport(results: [], message: uiText("请输入影片关键词后再搜索。", "Enter a title keyword to search."))
        }

        var comps = URLComponents(url: baseURL.appendingPathComponent("subtitles"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "query", value: cleanedQuery),
            URLQueryItem(name: "order_by", value: "download_count"),
            URLQueryItem(name: "order_direction", value: "desc")
        ]
        let langParam = languages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        if !langParam.isEmpty {
            items.append(URLQueryItem(name: "languages", value: langParam))
        }
        if let season, season > 0 {
            items.append(URLQueryItem(name: "season_number", value: String(season)))
        }
        if let episode, episode > 0 {
            items.append(URLQueryItem(name: "episode_number", value: String(episode)))
        }
        comps?.queryItems = items
        guard let url = comps?.url else {
            return OnlineSubtitleSearchReport(results: [], message: OnlineSubtitleError.networkFailure.localizedDescription)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Orbiray v1.0", forHTTPHeaderField: "User-Agent")
        req.setValue(trimmedKey, forHTTPHeaderField: "Api-Key")

        do {
            let (data, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200...299:
                let results = Self.parseSearchResults(
                    data: data,
                    targetSeason: season,
                    targetEpisode: episode,
                    preferredLanguages: languages
                )
                if results.isEmpty {
                    return OnlineSubtitleSearchReport(results: [], message: uiText("未找到匹配的在线字幕。", "No matching subtitles found."))
                }
                return OnlineSubtitleSearchReport(results: results, message: nil)
            case 401, 403:
                NSLog("[Orbiray.OnlineSub] search auth_error HTTP %ld", code)
                return OnlineSubtitleSearchReport(results: [], message: OnlineSubtitleError.unauthorized.localizedDescription)
            case 429:
                NSLog("[Orbiray.OnlineSub] search rate_limited HTTP %ld", code)
                return OnlineSubtitleSearchReport(results: [], message: OnlineSubtitleError.rateLimited.localizedDescription)
            default:
                NSLog("[Orbiray.OnlineSub] search http_error HTTP %ld", code)
                return OnlineSubtitleSearchReport(results: [], message: uiText("字幕服务异常（HTTP \(code)）。", "Subtitle service error (HTTP \(code))."))
            }
        } catch {
            NSLog("[Orbiray.OnlineSub] search network_error")
            return OnlineSubtitleSearchReport(results: [], message: OnlineSubtitleError.networkFailure.localizedDescription)
        }
    }

    public func download(
        result: OnlineSubtitleResult,
        mediaKey: String,
        apiKey: String?
    ) async throws -> URL {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedKey.isEmpty else { throw OnlineSubtitleError.missingAPIKey }

        var req = URLRequest(url: baseURL.appendingPathComponent("download"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Orbiray v1.0", forHTTPHeaderField: "User-Agent")
        req.setValue(trimmedKey, forHTTPHeaderField: "Api-Key")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": result.fileId])

        let (linkData, linkResp): (Data, URLResponse)
        do {
            (linkData, linkResp) = try await session.data(for: req)
        } catch {
            NSLog("[Orbiray.OnlineSub] download_link network_error")
            throw OnlineSubtitleError.networkFailure
        }
        let code = (linkResp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            NSLog("[Orbiray.OnlineSub] download_link auth_error HTTP %ld", code)
            throw OnlineSubtitleError.unauthorized
        }
        if code == 429 {
            NSLog("[Orbiray.OnlineSub] download_link rate_limited HTTP %ld", code)
            throw OnlineSubtitleError.rateLimited
        }
        guard (200...299).contains(code),
              let json = try? JSONSerialization.jsonObject(with: linkData) as? [String: Any],
              let linkString = json["link"] as? String,
              let downloadURL = URL(string: linkString),
              ["http", "https"].contains(downloadURL.scheme?.lowercased() ?? "") else {
            throw OnlineSubtitleError.invalidDownloadURL
        }

        let fileData: Data
        let fileHTTP: HTTPURLResponse?
        do {
            var fileReq = URLRequest(url: downloadURL)
            fileReq.setValue("Orbiray v1.0", forHTTPHeaderField: "User-Agent")
            let (byteStream, fileResp) = try await session.bytes(for: fileReq)
            defer { byteStream.task.cancel() }
            fileHTTP = fileResp as? HTTPURLResponse
            let fileCode = fileHTTP?.statusCode ?? 0
            guard (200...299).contains(fileCode) else {
                throw OnlineSubtitleError.emptyResponse
            }
            if fileResp.expectedContentLength > Int64(Self.maxSubtitleBytes) {
                throw OnlineSubtitleError.fileTooLarge
            }
            if let contentType = fileHTTP?.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               contentType.contains("text/html") {
                throw OnlineSubtitleError.invalidSubtitleContent
            }
            // 流式限额读取，超出 10 MiB 立即中止，避免异常大响应体占满内存。
            var buffer = Data()
            if fileResp.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(fileResp.expectedContentLength), Self.maxSubtitleBytes))
            }
            for try await byte in byteStream {
                if buffer.count >= Self.maxSubtitleBytes {
                    throw OnlineSubtitleError.fileTooLarge
                }
                buffer.append(byte)
            }
            fileData = buffer
        } catch let subError as OnlineSubtitleError {
            throw subError
        } catch {
            NSLog("[Orbiray.OnlineSub] download_file network_error")
            throw OnlineSubtitleError.networkFailure
        }
        guard !fileData.isEmpty else {
            throw OnlineSubtitleError.emptyResponse
        }
        guard Self.isValidSubtitleContent(fileData) else {
            throw OnlineSubtitleError.invalidSubtitleContent
        }

        let safeHash = SHA256.hash(data: Data(mediaKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = cacheDirectory.appendingPathComponent(safeHash, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let rawName = (json["file_name"] as? String) ?? result.fileName
        let safeFileName = Self.sanitizedSubtitleFilename(rawName, fileId: result.fileId, language: result.language)
        let destination = folder.appendingPathComponent(safeFileName)
        try fileData.write(to: destination, options: .atomic)
        return destination
    }

    public nonisolated func cachedSubtitles(for mediaKey: String) -> [URL] {
        let safeHash = SHA256.hash(data: Data(mediaKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = cacheDirectory.appendingPathComponent(safeHash, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let allowed: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi", "sami", "idx", "sup"]
        return files
            .filter { allowed.contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let dl = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let dr = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return dl > dr
            }
    }

    public nonisolated func cacheStats() async -> (fileCount: Int, totalBytes: UInt64) {
        let root = cacheDirectory
        return await Task.detached(priority: .utility) {
            Self.computeCacheStatsSync(at: root)
        }.value
    }

    private nonisolated static func computeCacheStatsSync(at root: URL) -> (fileCount: Int, totalBytes: UInt64) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return (0, 0)
        }
        var count = 0
        var bytes: UInt64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            count += 1
            bytes += UInt64(max(0, vals.fileSize ?? 0))
        }
        return (count, bytes)
    }

    public func clearCache() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    public static let maxSubtitleBytes = 10 * 1024 * 1024

    public static func isValidSubtitleContent(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxSubtitleBytes else { return false }
        // 拒绝常见二进制伪装文件（PNG/JPEG/PDF/ZIP/GZIP/ELF/Mach-O）
        let headerBytes = [UInt8](data.prefix(8))
        if headerBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) || // PNG
           headerBytes.starts(with: [0xFF, 0xD8, 0xFF]) ||       // JPEG
           headerBytes.starts(with: [0x25, 0x50, 0x44, 0x46]) || // PDF
           headerBytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) || // ZIP
           headerBytes.starts(with: [0x1F, 0x8B]) {              // GZIP
            return false
        }
        // 解码前缀文本校验非空且不是 HTML 错误页面
        let sampleData = data.prefix(65_536)
        let decoded: String? = String(data: sampleData, encoding: .utf8)
            ?? String(data: sampleData, encoding: .utf16)
            ?? String(data: sampleData, encoding: .isoLatin1)
        guard var text = decoded else { return false }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") || lower.contains("<head>") {
            return false
        }
        // 常见文本字幕格式特征：SRT/VTT 时间轴、ASS/SSA 节头、MicroDVD {n}{n}、SAMI <sami
        let hasCueMarker = lower.contains("-->")
            || lower.contains("[script info]")
            || lower.contains("dialogue:")
            || lower.contains("webvtt")
            || lower.contains("<sami")
            || (trimmed.first == "{" && trimmed.contains("}{"))
        return hasCueMarker
    }

    private static func normalizedSubtitleLanguage(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        switch lower {
        case "zh-cn", "zh-hans", "zh-sg", "chs", "sc", "zhs":
            return "zh-cn"
        case "zh-tw", "zh-hant", "zh-hk", "cht", "tc", "zht":
            return "zh-tw"
        default:
            return lower
        }
    }

    public static func sanitizedSubtitleFilename(_ raw: String, fileId: Int, language: String) -> String {
        let base = (raw as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedExts: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi", "sami"]
        let ext = (base as NSString).pathExtension.lowercased()
        let rawStem = (base as NSString).deletingPathExtension
        let strippedStem = String(rawStem.drop(while: { $0 == "." || $0.isWhitespace }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeStem = strippedStem.isEmpty ? "sub-\(fileId)-\(language)" : String(strippedStem.prefix(96))
        let safeExt = allowedExts.contains(ext) ? ext : "srt"
        return "\(safeStem).\(fileId).\(safeExt)"
    }

    public static func parseSearchResults(
        data: Data,
        targetSeason: Int?,
        targetEpisode: Int?,
        preferredLanguages: [String]
    ) -> [OnlineSubtitleResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else {
            return []
        }
        let prefLangs = preferredLanguages.map(normalizedSubtitleLanguage)
        var results: [OnlineSubtitleResult] = []
        for entry in entries {
            guard let attrs = entry["attributes"] as? [String: Any],
                  let files = attrs["files"] as? [[String: Any]],
                  let firstFile = files.first,
                  let fileId = firstFile["file_id"] as? Int else { continue }
            let fileName = (firstFile["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "subtitle-\(fileId).srt"
            let rawLang = (attrs["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "unknown"
            let normLang = normalizedSubtitleLanguage(rawLang)
            let release = (attrs["release"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fileName
            let downloads = attrs["download_count"] as? Int ?? 0
            let hi = attrs["hearing_impaired"] as? Bool ?? false
            let feature = attrs["feature_details"] as? [String: Any]
            let s = feature?["season_number"] as? Int
            let e = feature?["episode_number"] as? Int

            // 1. 明确标注了不同季或不同集号的字幕直接过滤（仅在文件名/release 含显式季标识时校验季号，避免将第 2+ 季仅写集号的字幕误判为第 1 季过滤）。
            if let targetSeason, targetSeason > 0, let s, s != targetSeason { continue }
            if let targetEpisode, targetEpisode > 0, let e, e != targetEpisode { continue }
            if targetSeason != nil || targetEpisode != nil {
                let sourceText: String?
                let parsedSE: (season: Int, episode: Int)?
                if let rSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: release) {
                    sourceText = release
                    parsedSE = rSE
                } else if let fSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: fileName) {
                    sourceText = fileName
                    parsedSE = fSE
                } else {
                    sourceText = nil
                    parsedSE = nil
                }
                if let parsedSE, let sourceText {
                    let hasExplicitSeason = TMDBMetadataCacheService.explicitSeason(in: sourceText) != nil
                        || sourceText.range(of: #"(?i)\b\d{1,2}x\d{1,3}\b"#, options: .regularExpression) != nil
                    if hasExplicitSeason, let targetSeason, targetSeason > 0, parsedSE.season != targetSeason { continue }
                    if let targetEpisode, targetEpisode > 0, parsedSE.episode != targetEpisode { continue }
                }
            }

            var score = min(downloads / 50, 50)
            // 2. 简繁准确匹配严格优先于主语种前缀匹配与下载量权重（防止高下载量繁体反超首选简体）。
            if let exactIdx = prefLangs.firstIndex(of: normLang) {
                score += max(60, 200 - exactIdx * 60)
            } else if let prefixIdx = prefLangs.firstIndex(where: {
                let p = String($0.prefix(2))
                return !p.isEmpty && normLang.hasPrefix(p) && !($0 == "zh-cn" && normLang == "zh-tw") && !($0 == "zh-tw" && normLang == "zh-cn")
            }) {
                score += max(10, 40 - prefixIdx * 10)
            }
            if let targetSeason, let s, s == targetSeason { score += 30 }
            if let targetEpisode, let e, e == targetEpisode { score += 40 }
            if !hi { score += 5 }

            let id = (entry["id"] as? String) ?? String(fileId)
            results.append(OnlineSubtitleResult(
                id: "\(id)-\(fileId)",
                fileId: fileId,
                fileName: fileName,
                language: rawLang,
                releaseName: release,
                downloadCount: downloads,
                season: s,
                episode: e,
                hearingImpaired: hi,
                score: score
            ))
        }
        return results.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.downloadCount > $1.downloadCount
        }
    }
}

/// 三端（macOS / iOS / tvOS）通用的在线字幕搜索与一键加载弹窗。
public struct OnlineSubtitleSearchSheet: View {
    public let initialQuery: String
    public let season: Int?
    public let episode: Int?
    public let onSearch: (String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport
    public let onDownloadAndLoad: (OnlineSubtitleResult) async -> String?
    public let onClose: () -> Void

    @State private var queryText: String
    @State private var languageChoice: String = "zh-cn,zh-tw,en"
    @State private var excludeHI = false
    @State private var isSearching = false
    @State private var downloadingId: String?
    @State private var results: [OnlineSubtitleResult] = []
    @State private var statusMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var downloadTask: Task<Void, Never>?

    public init(
        initialQuery: String,
        season: Int? = nil,
        episode: Int? = nil,
        onSearch: @escaping (String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport,
        onDownloadAndLoad: @escaping (OnlineSubtitleResult) async -> String?,
        onClose: @escaping () -> Void
    ) {
        self.initialQuery = initialQuery
        self.season = season
        self.episode = episode
        self.onSearch = onSearch
        self.onDownloadAndLoad = onDownloadAndLoad
        self.onClose = onClose
        _queryText = State(initialValue: initialQuery)
    }

    private var selectedLanguages: [String] {
        languageChoice == "all" ? [] : languageChoice.split(separator: ",").map(String.init)
    }

    private var displayedResults: [OnlineSubtitleResult] {
        excludeHI ? results.filter { !$0.hearingImpaired } : results
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TextField(uiText("影片名或关键词", "Title or keyword"), text: $queryText)
                        .onSubmit { triggerSearch() }
                    Picker(uiText("语言", "Language"), selection: $languageChoice) {
                        Text(uiText("中/英", "ZH/EN")).tag("zh-cn,zh-tw,en")
                        Text(uiText("简体中文", "ZH-Hans")).tag("zh-cn")
                        Text(uiText("繁体中文", "ZH-Hant")).tag("zh-tw")
                        Text(uiText("仅英文", "English")).tag("en")
                        Text(uiText("日语", "Japanese")).tag("ja")
                        Text(uiText("韩语", "Korean")).tag("ko")
                        Text(uiText("法/德/西", "FR/DE/ES")).tag("fr,de,es")
                        Text(uiText("全部语言", "All")).tag("all")
                    }
                    .labelsHidden()
                    Button(uiText("搜索", "Search")) { triggerSearch() }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSearching || queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal)

                HStack(spacing: 12) {
                    if let season, let episode, season > 0, episode > 0 {
                        Text(uiText("自动匹配：第 \(season) 季 · 第 \(episode) 集", "Matching: S\(String(format: "%02d", season))E\(String(format: "%02d", episode))"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(uiText("过滤听障 (HI)", "Exclude HI"), isOn: $excludeHI)
                        .font(.caption)
                        .fixedSize()
                }
                .padding(.horizontal)

                if let statusMessage, !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }

                if isSearching {
                    Spacer()
                    ProgressView(uiText("正在搜索在线字幕…", "Searching online subtitles…"))
                    Spacer()
                } else if displayedResults.isEmpty {
                    Spacer()
                    if statusMessage == nil {
                        Text(uiText("暂无搜索结果", "No results yet"))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    List(displayedResults) { item in
                        Button {
                            guard downloadingId == nil else { return }
                            downloadingId = item.id
                            statusMessage = nil
                            downloadTask?.cancel()
                            downloadTask = Task {
                                let err = await onDownloadAndLoad(item)
                                guard !Task.isCancelled else { return }
                                downloadingId = nil
                                if let err {
                                    statusMessage = err
                                } else {
                                    onClose()
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.releaseName.isEmpty ? item.fileName : item.releaseName)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                    HStack(spacing: 8) {
                                        Text(item.language.uppercased())
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.secondary.opacity(0.22), in: Capsule())
                                        if item.hearingImpaired {
                                            Text("HI")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(.orange.opacity(0.22), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                        if let s = item.season, let e = item.episode {
                                            Text(String(format: "S%02dE%02d", s, e))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(uiText("下载 \(item.downloadCount)", "\(item.downloadCount) downloads"))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if downloadingId == item.id {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.down.circle")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .disabled(downloadingId != nil)
                    }
                }
            }
            .padding(.top, 12)
            .navigationTitle(uiText("在线字幕", "Online Subtitles"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("关闭", "Close"), action: onClose)
                }
            }
            .onChange(of: languageChoice) { _, _ in
                if !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    triggerSearch()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
        .task {
            if !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                triggerSearch()
            }
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
            downloadTask?.cancel()
            downloadTask = nil
        }
    }

    private func triggerSearch() {
        let q = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchTask?.cancel()
        isSearching = true
        statusMessage = nil
        searchTask = Task {
            let report = await onSearch(q, season, episode, selectedLanguages)
            guard !Task.isCancelled else { return }
            results = report.results
            statusMessage = report.message
            isSearching = false
        }
    }
}
