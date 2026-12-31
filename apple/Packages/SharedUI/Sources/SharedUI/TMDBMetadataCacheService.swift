import CorePlayer
import CryptoKit
import ImageIO

public struct MetadataSearchReport: Sendable {
    public let items: [MetadataSearchCandidate]
    public let message: String
    var seasons: (@Sendable (MetadataSearchCandidate) async -> [MetadataSearchCandidate])?
}
import Foundation
import VFSKit

/// 手动修改元数据时返回的候选影视条目（支持 TMDB 与免 Key 公开库 Cinemeta）。
public struct MetadataSearchCandidate: Identifiable, Equatable, Hashable, Sendable {
    public enum Provider: String, Codable, Sendable, Equatable, Hashable {
        case manual = "手动填写"
        case tmdb = "TMDB"
        case cinemeta = "Cinemeta"
    }

    public var season: Int?
    public var id: String { "\(provider.rawValue)#\(mediaType)#\(remoteId)#\(season ?? -1)" }
    public let provider: Provider
    public let remoteId: String
    public let mediaType: String // "movie" | "tv" | "series"
    public let title: String
    public let year: String?
    public let overview: String?
    public let posterURLString: String?

    public var isTV: Bool {
        mediaType == "tv" || mediaType == "series"
    }

    public init(
        provider: Provider,
        remoteId: String,
        mediaType: String,
        title: String,
        year: String? = nil,
        overview: String? = nil,
        posterURLString: String? = nil
    ) {

        self.provider = provider
        self.remoteId = remoteId
        self.mediaType = mediaType
        self.title = title
        self.year = year
        self.overview = overview
        self.posterURLString = posterURLString
    }
}

/// 持久化保存在用户数据目录下的 TMDB/Cinemeta 元数据记录（与图片文件同目录存放，二次打开零网络毫秒级加载）。
private struct CachedTMDBRecord: Codable, Sendable {
    let tmdbId: Int
    let mediaType: String
    var displayTitle: String
    let year: String?
    let runtimeText: String?
    let contentRating: String?
    let rating: String?
    let genres: [String]
    var overview: String?
    let cast: [CachedCastMember]
    let episodes: [CachedEpisodeRecord]?
    let cachedAt: Date
    var imdbId: String? = nil
    var originalTitle: String? = nil
    var collectionId: Int? = nil
    var collectionName: String? = nil

    struct CachedCastMember: Codable, Sendable {
        var profilePath: String? = nil
        let name: String
        let role: String
        let kind: String
    }

    struct CachedEpisodeRecord: Codable, Sendable {
        let season: Int
        let episode: Int
        let title: String
        let overview: String?
        let airDate: String?
        let runtimeText: String?
        let stillURLString: String?
    }
}

/// 海报墙网格卡片快速展示信息（海报图 + 刮削年份 + 规范标题 + 媒体归组标识 + 是否为纯收纳合集文件夹）。
public struct FolderPosterCardInfo: Equatable, Sendable {
    public let posterData: Data?
    public let year: String?
    public let originalTitle: String?
    public let displayTitle: String?
    public let isCollectionFolder: Bool
    public let needsReview: Bool
    public let subtitleOverride: String?
    /// 已刮削电影的规范归组标识（如 `"movie:tmdb:1045944"`），用于在「文件」海报网格中将同一部电影的不同版本/文件合并为 1 张海报。
    public let mediaIdentity: String?
    /// 单片叶子文件夹对应的主视频条目（用于合并同片目录卡片后直接打开多版本详情页）。
    public let resolvedVideo: VFSEntry?

    public init(
        posterData: Data?,
        year: String? = nil,
        displayTitle: String? = nil,
        originalTitle: String? = nil,
        isCollectionFolder: Bool = false,
        needsReview: Bool = false,
        subtitleOverride: String? = nil,
        mediaIdentity: String? = nil,
        resolvedVideo: VFSEntry? = nil
    ) {
        self.posterData = posterData
        self.year = year
        self.originalTitle = originalTitle
        self.displayTitle = displayTitle
        self.isCollectionFolder = isCollectionFolder
        self.needsReview = needsReview
        self.subtitleOverride = subtitleOverride
        self.mediaIdentity = mediaIdentity
        self.resolvedVideo = resolvedVideo
    }

    public func withResolvedVideo(_ video: VFSEntry?) -> FolderPosterCardInfo {
        FolderPosterCardInfo(
            posterData: posterData,
            year: year,
            displayTitle: displayTitle,
            originalTitle: originalTitle,
            isCollectionFolder: isCollectionFolder,
            needsReview: needsReview,
            subtitleOverride: subtitleOverride,
            mediaIdentity: mediaIdentity,
            resolvedVideo: video
        )
    }
}

/// TMDB 在线刮削与用户数据本地持久化二级缓存服务（内存 L1 + 磁盘 L2）：
/// - 数据存于用户数据目录 `metadata-cache/<cacheKey>/`（含 `meta.json`、`backdrop.jpg`、`poster.jpg`、`logo.png`、`episodes/sXeY.jpg`）
/// - 自动兼容 TMDB v3 API Key 与 v4 Read Access Token（Bearer）
/// - 合并并发请求、支持中英文件名清洗、精准标题年份打分匹配与剧集分集剧照持久化缓存
public actor TMDBMetadataCacheService {
    public let cacheDirectory: URL
    private let session: URLSession
    private struct Binding: Codable, Sendable {
        let provider: MetadataSearchCandidate.Provider
        let remoteId: String
        let isTV: Bool
        var season: Int?
        var key: String { "\(provider.rawValue)-\(isTV ? "tv" : "movie")-\(remoteId)" }
    }

    /// 供主屏幕冷启动 `gallery(sources:)` 使用的轻量元数据摘要（跳过 `episodes`/`overview` 巨量 JSON 反序列化）。
    private struct GalleryRecordSummary: Decodable, Sendable {
        struct CastNameOnly: Decodable, Sendable {
            let name: String
        }
        let tmdbId: Int
        let mediaType: String
        let displayTitle: String
        let year: String?
        let rating: String?
        let contentRating: String?
        let genres: [String]
        let cast: [CastNameOnly]?
        let cachedAt: Date
        let imdbId: String?
        let originalTitle: String?
        let collectionId: Int?
        let collectionName: String?
    }

    private struct GalleryLocalText: Decodable, Sendable {
        let title: String?
        let genres: [String]?
    }

    private struct SeasonYearOnly: Decodable, Sendable {
        let year: String?
    }

    private static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)

    private static func fastSHA256Hex(_ input: String, prefixBytes: Int? = nil) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        let count = prefixBytes ?? 32
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count * 2)
        var n = 0
        for byte in digest {
            if n >= count { break }
            bytes.append(hexTable[Int(byte >> 4)])
            bytes.append(hexTable[Int(byte & 0x0F)])
            n += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // Store only opaque identifiers, separately from disposable artwork and metadata.
    private var bindings: [String: Binding] = [:]
    private var bindingURL: URL { cacheDirectory.appendingPathExtension("matches.json") }
    private static func itemBindingKey(sourceKey: String, relativePath: String) -> String {
        "item-" + fastSHA256Hex(sourceKey + "\u{0}" + relativePath, prefixBytes: 16)
    }

    private static func fileBindingKey(for filename: String) -> String {
        let stem = URL(fileURLWithPath: filename).lastPathComponent.lowercased()
        return "file-" + fastSHA256Hex(stem, prefixBytes: 16)
    }

    private static func folderKey(sourceKey: String, path: String) -> String {
        "folder:" + sourceKey + ":" + fastSHA256Hex(path)
    }

    public static func normalizedRelativeDirectory(of relativePath: String) -> String {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parent = (normalized as NSString).deletingLastPathComponent
        return (parent == "." || parent == "/") ? "" : parent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func isTechnicalSubfolderName(_ name: String) -> Bool {
        name.range(
            of: #"(?i)^(?:[48]k|2160p|1080p|720p|hdr10?\+?|dolby[ .-]?vision|hevc|x26[45]|remux|web[ .-]?dl|蓝光|高清|超清|正片|视频|修复版|重制版|重置版|典藏版|高清版|tv版|电视版|剧集版)$"#,
            options: .regularExpression
        ) != nil || name.hasPrefix("_")
    }

    private struct DirectoryConsistencyInfo {
        let promotedTVBinding: Binding?
        let primaryTVCacheKey: String?
    }

    /// 懒加载的目录一致性映射：`sourceKey -> parentDir -> DirectoryConsistencyInfo`。
    /// 保证单季/单剧目录以文件夹绑定与主视频刮削为准，避免同一文件夹内单集漂移成 1 集孤岛或错误剧集。
    private var directoryConsistencyCache: [String: [String: DirectoryConsistencyInfo]] = [:]

    private func invalidateDirectoryConsistency() {
        directoryConsistencyCache.removeAll()
    }

    private func lookupFolderBinding(sourceKey: String, directory: String) -> Binding? {
        guard !directory.isEmpty else { return nil }
        if let direct = bindings[Self.folderKey(sourceKey: sourceKey, path: directory)] {
            return direct
        }
        let trimmed = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed != directory, let found = bindings[Self.folderKey(sourceKey: sourceKey, path: trimmed)] {
            return found
        }
        if let leading = bindings[Self.folderKey(sourceKey: sourceKey, path: "/" + trimmed)] {
            return leading
        }
        return nil
    }

    private func directoryConsistency(sourceKey: String, parentDir: String) -> DirectoryConsistencyInfo? {
        guard !parentDir.isEmpty else { return nil }
        if let cachedSource = directoryConsistencyCache[sourceKey] {
            return cachedSource[parentDir]
        }
        guard let index = try? galleryIndex(), let links = index[sourceKey] else { return nil }
        var byDir: [String: [VFSEntry]] = [:]
        for entry in links.values {
            let dir = Self.normalizedRelativeDirectory(of: entry.relativePath)
            guard !dir.isEmpty else { continue }
            byDir[dir, default: []].append(entry)
        }
        var built: [String: DirectoryConsistencyInfo] = [:]
        for (dir, siblings) in byDir {
            // 仅对「单剧/单季叶子目录」执行目录一致性推广，绝不误伤电影合集目录（如 Film/DCEU）。
            guard let primary = FolderPosterGridHelper.autoDetailPrimaryVideo(in: siblings) else { continue }
            var tvBindings: [Binding] = []
            var hasNonTVBinding = false
            for file in siblings {
                if let b = bindings[Self.itemBindingKey(sourceKey: sourceKey, relativePath: file.relativePath)] {
                    if b.isTV { tvBindings.append(b) } else { hasNonTVBinding = true }
                }
            }
            let promoted: Binding?
            if !hasNonTVBinding, let first = tvBindings.first,
               tvBindings.allSatisfy({ $0.provider == first.provider && $0.remoteId == first.remoteId && $0.season == first.season }) {
                promoted = first
            } else {
                promoted = nil
            }
            let primaryTVKey: String? = {
                if let promoted { return promoted.key }
                let metaName = VideoFilenameMetadataParser.metadataFilename(for: primary)
                let q = Self.extractSearchQuery(from: metaName)
                let localSeason = VideoFilenameMetadataParser.extractSeasonEpisode(from: primary)?.season ?? 1
                let k = bindings[Self.fileBindingKey(for: metaName)]?.key
                    ?? bindings[Self.cacheKey(for: q) + "#s\(localSeason)"]?.key
                    ?? bindings[Self.cacheKey(for: q)]?.key
                    ?? Self.cacheKey(for: q)
                guard let rec = loadSummary(cacheKey: k),
                      rec.mediaType == "tv" || rec.mediaType == "series" else {
                    return nil
                }
                return k
            }()
            if promoted != nil || primaryTVKey != nil {
                built[dir] = DirectoryConsistencyInfo(promotedTVBinding: promoted, primaryTVCacheKey: primaryTVKey)
            }
        }
        directoryConsistencyCache[sourceKey] = built
        return built[parentDir]
    }

    private func folderInheritedBinding(sourceKey: String, relativePath: String) -> Binding? {
        let immediateDir = Self.normalizedRelativeDirectory(of: relativePath)
        guard !immediateDir.isEmpty else { return nil }
        // 1. 直接父目录的显式文件夹绑定（如用户手动绑定了某个剧集/单季文件夹）
        if let direct = lookupFolderBinding(sourceKey: sourceKey, directory: immediateDir) {
            return direct
        }
        // 2. 兼容旧版本手动匹配文件夹时仅写入首集 `item-*` 的情况：同一剧集目录自动沿用该 TV 绑定
        if let promoted = directoryConsistency(sourceKey: sourceKey, parentDir: immediateDir)?.promotedTVBinding {
            return promoted
        }
        // 3. 向上检查祖先目录的显式文件夹绑定（仅穿透技术子目录或季子目录，不跨无关混合目录）
        var current = immediateDir
        var depth = 0
        while depth < 3 {
            let leaf = (current as NSString).lastPathComponent
            let parent = (current as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != ".", parent != "/" else { break }
            let canAscendTechnical = Self.isTechnicalSubfolderName(leaf)
            let canAscendSeason = Self.explicitSeason(in: leaf) != nil
            guard canAscendTechnical || canAscendSeason else { break }
            if let ancestor = lookupFolderBinding(sourceKey: sourceKey, directory: parent) {
                if canAscendTechnical {
                    return ancestor
                }
                if ancestor.isTV, ancestor.season == nil {
                    return ancestor
                }
            }
            current = parent
            depth += 1
        }
        return nil
    }

    private func match(_ query: SearchQuery, _ local: Int?, filename: String? = nil,
                       sourceKey: String? = nil, relativePath: String? = nil,
                       precomputedCacheKey: String? = nil) -> Binding? {
        guard !bindings.isEmpty else { return nil }
        if let sourceKey, let relativePath {
            if let scoped = bindings[Self.itemBindingKey(sourceKey: sourceKey, relativePath: relativePath)] {
                return scoped
            }
            if let inherited = folderInheritedBinding(sourceKey: sourceKey, relativePath: relativePath) {
                return inherited
            }
        }
        if let filename, let bound = bindings[Self.fileBindingKey(for: filename)] {
            return bound
        }
        let key = precomputedCacheKey ?? Self.cacheKey(for: query)
        return bindings[key + "#s" + String(local ?? 1)] ?? bindings[key]
    }

    private func storageKey(_ query: SearchQuery, _ local: Int? = nil, filename: String? = nil,
                            sourceKey: String? = nil, relativePath: String? = nil) -> String {
        let ownKey = Self.cacheKey(for: query)
        let bound = match(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath, precomputedCacheKey: ownKey)
        return resolvedStorageKey(query, bound: bound, ownCacheKey: ownKey, sourceKey: sourceKey, relativePath: relativePath)
    }

    private func resolvedStorageKey(_ query: SearchQuery, bound: Binding?, ownCacheKey: String,
                                    sourceKey: String?, relativePath: String?) -> String {
        if let bound {
            return bound.key
        }
        if let sourceKey, let relativePath {
            let dir = Self.normalizedRelativeDirectory(of: relativePath)
            if let folderTVKey = directoryConsistency(sourceKey: sourceKey, parentDir: dir)?.primaryTVCacheKey {
                // 不吞并目录中已独立刮削为电影的剧场版/特别篇（如 Sherlock 文件夹里的《可恶的新娘》）。
                let ownIsScrapedMovie = !query.isTV && loadSummary(cacheKey: ownCacheKey)?.mediaType == "movie"
                if !ownIsScrapedMovie {
                    return folderTVKey
                }
            }
        }
        return ownCacheKey
    }

    private struct ParsedVideo {
        let file: VFSEntry
        let metaFilename: String
        let query: SearchQuery
        let parsedSE: (season: Int, episode: Int)?
        let season: Int
        let key: String
    }
    private var parsedSources: [String: [ParsedVideo]] = [:]
    private var cachedIndex: [String: [String: VFSEntry]]?
    /// 轻量元数据摘要与单季年份内存缓存，加速冷启动与重复 `gallery()` 刷新（在任何写入/失效时同步清理）。
    private var summaryCache: [String: GalleryRecordSummary?] = [:]
    private var seasonYearCache: [String: String?] = [:]
    private var cachedGalleryMemory: (signature: GallerySnapshotSignature, titles: [GalleryTitle])?
    // Share the first season response between the episode list and season artwork.
    private var seasonResponses: [String: Data] = [:]
    private var memoryCache: [String: VideoEntryDetailMetadata] = [:]
    private var episodeStillCache: [String: Data] = [:]
    private var inFlightTasks: [String: Task<VideoEntryDetailMetadata?, Never>] = [:]

    public init(cacheDirectory: URL, urlSession: URLSession = URLSession(configuration: .default)) {
        self.cacheDirectory = cacheDirectory
        self.session = urlSession
        if let bytes = try? Data(contentsOf: cacheDirectory.appendingPathExtension("matches.json")),
           let saved = try? JSONDecoder().decode([String: Binding].self, from: bytes) {
            bindings = saved.filter { _, binding in
                if binding.provider == .manual { return UUID(uuidString: binding.remoteId) != nil }
                return binding.remoteId.range(of: #"^(tt)?[0-9]+$"#, options: .regularExpression) != nil
            }
        }
    }

    /// 解析元数据：剧集文件在剧集级元数据基础上叠加「当前季」的海报、年份、简介与分集列表（按季单独持久化）。
    public func resolveMetadata(for filename: String, apiKey: String?, folderSeason: Int? = nil,
                                sourceKey: String? = nil, relativePath: String? = nil) async -> VideoEntryDetailMetadata? {
        let local = folderSeason ?? Self.extractSeasonNumber(from: filename)
        let query = Self.extractSearchQuery(from: filename)
        let binding = match(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
        guard var base = await resolveShowMetadata(for: filename, apiKey: apiKey, local: local,
                                                   sourceKey: sourceKey, relativePath: relativePath) else { return nil }
        let key = storageKey(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
        let recordIsTV = loadRecord(cacheKey: key).map { $0.mediaType == "tv" || $0.mediaType == "series" } ?? false
        if binding?.isTV ?? (recordIsTV || query.isTV), let season = binding?.season ?? local ?? (recordIsTV ? 1 : nil) {
            base = await applySeasonOverlay(base: base, cacheKey: key, season: season, apiKey: apiKey)
        }
        base.originalTitle = loadRecord(cacheKey: key)?.originalTitle
        return await localized(base, key: key, apiKey: apiKey)
    }

    private struct TranslationJob: Hashable {
        let key: String
        let season: Int?
    }
    private var pendingTranslations = Set<TranslationJob>()
    private var translationWorker: Task<Void, Never>?
    private var translationKey: String?
    private var onTranslation: (@Sendable () async -> Void)?

    public func configureTranslations(apiKey: String?, changed: @escaping @Sendable () async -> Void) {
        translationWorker?.cancel()
        translationWorker = nil
        pendingTranslations.removeAll()
        translationKey = apiKey
        onTranslation = changed
        guard let apiKey, !apiKey.isEmpty else { return }
        for dir in (try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? [] {
            enqueueTranslation(dir.lastPathComponent)
        }
    }

    private func enqueueTranslation(_ key: String, season: Int? = nil) {
        guard let token = translationKey, !token.isEmpty else { return }
        pendingTranslations.insert(TranslationJob(key: key, season: season))
        guard translationWorker == nil else { return }
        translationWorker = Task(priority: .utility) {
            var dirty = false
            var last = ContinuousClock.now
            while !Task.isCancelled, let job = pendingTranslations.popFirst() {
                if await cacheEnglish(job, token: token) { dirty = true }
                if dirty && ContinuousClock.now - last > .seconds(2) {
                    await onTranslation?()
                    dirty = false
                    last = .now
                }
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            translationWorker = nil
            if dirty { await onTranslation?() }
        }
    }

    func waitForTranslations() async { await translationWorker?.value }

    private func cacheEnglish(_ job: TranslationJob, token: String) async -> Bool {
        let key = job.key
        guard let record = loadRecord(cacheKey: key), record.tmdbId > 0 else { return false }
        let root = entryDirectory(for: key)
        let dir = job.season.map { root.appendingPathComponent("seasons/s\($0)") } ?? root
        let json = variant(record, dir, "en-US", "json")
        let image = variant(record, dir, "en-US", "jpg")
        if job.season == nil && record.mediaType != "movie" {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("seasons").path)) ?? [] {
                if name.hasPrefix("s"), let number = Int(name.dropFirst()) { enqueueTranslation(key, season: number) }
            }
        }
        let existing = localText(record, dir, "en-US")
        let hasImage = FileManager.default.fileExists(atPath: image.path)
        if existing != nil && (hasImage || existing?.noPoster == true) { return false }
        let type = record.mediaType == "movie" ? "movie" : "tv"
        let path = "\(type)/\(record.tmdbId)" + (job.season.map { "/season/\($0)" } ?? "")
        guard let req = buildRequest(path: path, queryItems: [.init(name: "language", value: "en-US")], apiKey: token),
              let bytes = await searchData(req), !Task.isCancelled,
              let response = try? JSONDecoder().decode(EnglishResponse.self, from: bytes) else { return false }
        let title = response.title ?? response.name
        guard job.season != nil || title?.isEmpty == false else { return false }
        let copy = LocalText(title: title, overview: response.overview, language: response.original_language,
                             genres: response.genres?.map { $0.name }, episodes: response.episodes,
                             noPoster: response.poster_path == nil)
        let poster = hasImage ? nil : await downloadTMDBImage(path: response.poster_path, size: "w500")
        guard !Task.isCancelled, loadRecord(cacheKey: key)?.cachedAt == record.cachedAt else { return false }
        do {
            if let poster, !poster.isEmpty { try poster.write(to: image, options: .atomic) }
            try JSONEncoder().encode(copy).write(to: json, options: .atomic)
            invalidateGallerySnapshot()
            return true
        } catch { return false }
    }

    private struct EnglishResponse: Decodable {
        let name, title, overview, original_language, poster_path: String?
        struct Genre: Decodable { let name: String }
        let genres: [Genre]?
        let episodes: [EnglishEpisode]?
    }
    private struct EnglishEpisode: Codable {
        let episode_number: Int
        let name, overview: String?
    }

    public func resolvedCacheLanguage(_ selection: String) -> String {
        cacheLanguage(selection)
    }

    private func cacheLanguage(_ selection: String) -> String {
        switch selection {
        case "zh-CN": "zh-CN"
        case "en-CN", "en", "en-GB": "en-US"
        default: selection
        }
    }

    private struct LocalText: Codable {
        let title: String?
        let overview: String?
        let language: String?
        var genres: [String]?
        var episodes: [EnglishEpisode]?
        var noPoster: Bool?
    }

    private func variant(_ record: CachedTMDBRecord, _ dir: URL, _ choice: String, _ ext: String) -> URL {
        let keyChoice = choice == "original" ? "original-v2" : choice
        return dir.appendingPathComponent("localized-\(record.tmdbId)-\(keyChoice).\(ext)")
    }

    private func localText(_ record: CachedTMDBRecord, _ dir: URL, _ choice: String) -> LocalText? {
        guard choice != "auto", let bytes = try? Data(contentsOf: variant(record, dir, choice, "json")) else { return nil }
        return try? JSONDecoder().decode(LocalText.self, from: bytes)
    }

    private func localized(_ base: VideoEntryDetailMetadata, key: String, apiKey: String?) async -> VideoEntryDetailMetadata {
        let text = cacheLanguage(MediaLanguage.metadata.selection)
        let art = cacheLanguage(MediaLanguage.artwork.selection)
        guard text != "auto" || art != "auto",
              let record = loadRecord(cacheKey: key) else { return base }
        let dir = entryDirectory(for: key)
        var result = base
        if text == "original", let original = record.originalTitle { result.displayTitle = original }
        guard record.tmdbId > 0 else { return result }
        let path = (record.mediaType == "movie" ? "movie/" : "tv/") + String(record.tmdbId)
        func details(_ language: String) async -> [String: Any]? {
            guard let apiKey, !apiKey.isEmpty, !Task.isCancelled,
                  let req = buildRequest(path: path, queryItems: [.init(name: "language", value: language)], apiKey: apiKey),
                  let data = await searchData(req) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let poster = variant(record, dir, art, "jpg")
        let seasonPosterForCheck: URL? = base.matchedSeason.map {
            variant(record, dir.appendingPathComponent("seasons/s\($0)", isDirectory: true), art, "jpg")
        }
        var copy = localText(record, dir, text)
        var original = copy?.language ?? localText(record, dir, "original")?.language
        let needsShowArt = base.matchedSeason == nil && art != "auto" && !FileManager.default.fileExists(atPath: poster.path)
        let needsSeasonArt = seasonPosterForCheck.map { art != "auto" && !FileManager.default.fileExists(atPath: $0.path) } ?? false
        if original == nil && ((text == "original" && copy == nil) || (art == "original" && (needsShowArt || needsSeasonArt))) {
            original = await details("zh-CN")?["original_language"] as? String
        }
        let language = text == "original" ? original : text
        let cover = art == "original" ? original : art
        var posterPath: String?
        if text != "auto", copy == nil, let language, let json = await details(language),
           let rawTitle = (json["title"] ?? json["name"]) as? String, !rawTitle.isEmpty {
            let origLang = json["original_language"] as? String
            let origTitle = ((json["original_title"] ?? json["original_name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedOverview = json["overview"] as? String
            let genres = (json["genres"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
            if language == cover { posterPath = json["poster_path"] as? String }
            let targetPrefix = String(text.prefix(2)).lowercased()
            let titleMissingTranslation = (text != "original") && (origLang?.lowercased() != targetPrefix) && (trimmedTitle == origTitle)
            let overviewMissing = (text != "original") && (resolvedOverview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            if (titleMissingTranslation || overviewMissing), let apiKey, !apiKey.isEmpty,
               let req = buildRequest(path: path + "/translations", queryItems: [], apiKey: apiKey),
               let tData = await searchData(req),
               let root = try? JSONSerialization.jsonObject(with: tData) as? [String: Any],
               let translations = root["translations"] as? [[String: Any]] {
                let preferred: [String] = text == "zh-CN" ? ["CN", "SG", "HK", "TW"] : (text == "en-US" ? ["US", "GB", "CA", "AU"] : [])
                for region in preferred {
                    if let matched = translations.first(where: {
                        (($0["iso_639_1"] as? String)?.lowercased() == targetPrefix) &&
                        (($0["iso_3166_1"] as? String)?.uppercased() == region)
                    }),
                       let d = matched["data"] as? [String: Any] {
                        let rawCandTitle = ((d["title"] ?? d["name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawCandOverview = (d["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let needsConvert = (text == "zh-CN" && (region == "HK" || region == "TW"))
                        if titleMissingTranslation, let t = rawCandTitle, !t.isEmpty {
                            trimmedTitle = needsConvert ? Self.toSimplifiedChinese(t) : t
                        }
                        if (resolvedOverview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false),
                           let ov = rawCandOverview, !ov.isEmpty {
                            resolvedOverview = needsConvert ? Self.toSimplifiedChinese(ov) : ov
                        }
                        if (!titleMissingTranslation || trimmedTitle != origTitle),
                           !(resolvedOverview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                            break
                        }
                    }
                }
            }
            copy = LocalText(title: trimmedTitle, overview: resolvedOverview, language: origLang ?? original, genres: genres)
            // 已查过 TMDB details + translations 后统一落盘，防止数字片名（1917/2012/300/F1）或原生中文片名每次渲染死循环重查。
            if (try? JSONEncoder().encode(copy).write(to: variant(record, dir, text, "json"), options: .atomic)) != nil {
                invalidateGallerySnapshot()
            }
        }
        let seasonSpecificChineseOverview: Bool = {
            guard text == "zh-CN", let season = base.matchedSeason else { return false }
            // Cinemeta (mediaType == "series") 旧 season.json 可能来自英文 TVmaze，仅当分集来自 TMDB 中文缓存时才视作中文季简介。
            if let cached = seasonMemoryCache["\(key)#season\(season)"]?.record {
                return !(cached.overview?.isEmpty ?? true) && (record.mediaType == "tv" || !cached.episodes.isEmpty)
            }
            let seasonMetaURL = dir.appendingPathComponent("seasons/s\(season)/season.json")
            guard let data = try? Data(contentsOf: seasonMetaURL),
                  let seasonRec = try? JSONDecoder().decode(CachedSeasonRecord.self, from: data),
                  let ov = seasonRec.overview, !ov.isEmpty else {
                return false
            }
            return record.mediaType == "tv" || !seasonRec.episodes.isEmpty
        }()
        if let copy {
            if let genres = copy.genres, !genres.isEmpty { result.genres = genres }
            result.displayTitle = copy.title ?? result.displayTitle
            if !seasonSpecificChineseOverview, let overview = copy.overview, !overview.isEmpty {
                result.overview = overview
            }
        }
        if needsShowArt, art != "en-US", let cover {
            if posterPath == nil { posterPath = await details(cover)?["poster_path"] as? String }
            if let data = await downloadTMDBImage(path: posterPath, size: "w500") {
                if (try? data.write(to: poster, options: .atomic)) != nil {
                    invalidateGallerySnapshot()
                }
            }
        }
        if let season = base.matchedSeason {
            let folder = dir.appendingPathComponent("seasons/s\(season)", isDirectory: true)
            if text != "auto" {
                var seasonCopy = localText(record, folder, text)
                // Cinemeta 刮削的英文剧集（mediaType == "series"）在用户选择中文等目标语言时，按季补齐 TMDB 对应语言的分集标题与简介。
                if seasonCopy == nil,
                   text == "zh-CN",
                   record.mediaType == "series",
                   let apiKey, !apiKey.isEmpty, !Task.isCancelled,
                   let req = buildRequest(path: "tv/\(record.tmdbId)/season/\(season)", queryItems: [.init(name: "language", value: "zh-CN")], apiKey: apiKey),
                   let data = await searchData(req),
                   let response = try? JSONDecoder().decode(EnglishResponse.self, from: data) {
                    let built = LocalText(
                        title: response.title ?? response.name,
                        overview: response.overview,
                        language: response.original_language,
                        genres: response.genres?.map { $0.name },
                        episodes: response.episodes,
                        noPoster: response.poster_path == nil
                    )
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    if (try? JSONEncoder().encode(built).write(to: variant(record, folder, text, "json"), options: .atomic)) != nil {
                        invalidateGallerySnapshot()
                    }
                    seasonCopy = built
                    if art == "zh-CN" {
                        let zhSeasonPoster = variant(record, folder, "zh-CN", "jpg")
                        if !FileManager.default.fileExists(atPath: zhSeasonPoster.path),
                           let sp = response.poster_path,
                           let img = await downloadTMDBImage(path: sp, size: "w500"), !img.isEmpty {
                            if (try? img.write(to: zhSeasonPoster, options: .atomic)) != nil {
                                invalidateGallerySnapshot()
                            }
                        }
                    }
                }
                if let seasonCopy {
                    if let overview = seasonCopy.overview, !overview.isEmpty { result.overview = overview }
                    if let eps = seasonCopy.episodes, !eps.isEmpty {
                        var idxByEpisode: [Int: Int] = Dictionary(minimumCapacity: result.episodes.count)
                        for (i, item) in result.episodes.enumerated() where item.season == season {
                            idxByEpisode[item.episode] = i
                        }
                        for ep in eps {
                            if let i = idxByEpisode[ep.episode_number] {
                                if let name = ep.name, !name.isEmpty { result.episodes[i].title = name }
                                if let summary = ep.overview, !summary.isEmpty { result.episodes[i].overview = summary }
                            }
                        }
                    }
                }
            }
            if art != "auto" {
                // 剧集按季展示时绝不能用剧集总封面（通常是第 1 季海报）覆盖第 2/3/N 季单季海报。
                let seasonPoster = variant(record, folder, art, "jpg")
                let defaultSeasonPoster = folder.appendingPathComponent("poster.jpg")
                if !FileManager.default.fileExists(atPath: seasonPoster.path),
                   (art != "en-US" && (art != "zh-CN" || record.mediaType == "series")),
                   let cover, let apiKey, !apiKey.isEmpty, !Task.isCancelled,
                   let req = buildRequest(path: "tv/\(record.tmdbId)/season/\(season)", queryItems: [.init(name: "language", value: cover)], apiKey: apiKey),
                   let data = await searchData(req),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let seasonPosterPath = json["poster_path"] as? String,
                   let img = await downloadTMDBImage(path: seasonPosterPath, size: "w500"), !img.isEmpty {
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    if (try? img.write(to: seasonPoster, options: .atomic)) != nil {
                        invalidateGallerySnapshot()
                    }
                }
                if let data = try? Data(contentsOf: seasonPoster), !data.isEmpty {
                    result.posterData = data
                } else if let data = try? Data(contentsOf: defaultSeasonPoster), !data.isEmpty {
                    result.posterData = data
                } else if result.posterData == nil, season == 1, let data = try? Data(contentsOf: poster), !data.isEmpty {
                    result.posterData = data
                }
            }
        } else if art != "auto", let data = try? Data(contentsOf: poster), !data.isEmpty {
            result.posterData = data
        }
        return result
    }

    /// 从文件名提取季号（S02E01 / Season 2 / S02 / 第2季）。
    public static func extractSeasonNumber(from filename: String) -> Int? {
        explicitSeason(in: filename) ?? VideoFilenameMetadataParser.extractSeasonEpisode(from: filename)?.season
    }

    // A directory ending in ".S02" has no file extension. Never strip that marker.
    static func normalizedSeasonName(_ name: String) -> String {
        guard name.contains("季"), let range = name.range(of: #"第[一二三四五六七八九十两]{1,3}季"#, options: .regularExpression) else { return name }
        let number = name[range].dropFirst().dropLast()
        let digits = Array("零一二三四五六七八九")
        func digit(_ c: Character) -> Int? { c == "两" ? 2 : digits.firstIndex(of: c) }
        var value = 0
        if let ten = number.firstIndex(of: "十") {
            let left = number[..<ten], right = number[number.index(after: ten)...]
            guard left.count <= 1, right.count <= 1,
                  let tens = left.isEmpty ? 1 : digit(left.first!),
                  let units = right.isEmpty ? 0 : digit(right.first!) else { return name }
            value = tens * 10 + units
        } else if number.count == 1, let c = number.first, let n = digit(c) {
            value = n
        }
        guard value > 0 else { return name }
        return name.replacingCharacters(in: range, with: "第\(value)季")
    }

    private static let explicitSeasonRegex = try? NSRegularExpression(pattern: #"(?i)(?:\bSeason[ ._-]*(\d{1,2})(?!\d)|(?:^|(?<=\p{Han})|[\s._\[(-])S(\d{1,2})(?=EP?\d|$|[\s._\])\-])|第\s*(\d{1,2})\s*季)"#)

    public static func explicitSeason(in filename: String) -> Int? {
        let stem = normalizedSeasonName(URL(fileURLWithPath: filename).lastPathComponent)
        guard let regex = explicitSeasonRegex else { return nil }
        let ns = stem as NSString
        guard let m = regex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<m.numberOfRanges where m.range(at: i).location != NSNotFound {
            return Int(ns.substring(with: m.range(at: i)))
        }
        return nil
    }

    private struct CachedSeasonRecord: Codable {
        let season: Int
        let year: String?
        let overview: String?
        let episodes: [CachedTMDBRecord.CachedEpisodeRecord]
    }

    private var seasonMemoryCache: [String: (record: CachedSeasonRecord?, poster: Data?)] = [:]

    private func applySeasonOverlay(base: VideoEntryDetailMetadata, cacheKey: String, season: Int, apiKey: String?) async -> VideoEntryDetailMetadata {
        let memKey = "\(cacheKey)#season\(season)"
        let seasonDir = entryDirectory(for: cacheKey).appendingPathComponent("seasons/s\(season)", isDirectory: true)
        var record: CachedSeasonRecord?
        var poster: Data?
        if let mem = seasonMemoryCache[memKey] {
            (record, poster) = mem
        } else {
            if let d = try? Data(contentsOf: seasonDir.appendingPathComponent("season.json")) {
                record = try? JSONDecoder().decode(CachedSeasonRecord.self, from: d)
            }
            poster = try? Data(contentsOf: seasonDir.appendingPathComponent("poster.jpg"))
            if record?.season != season { record = nil; poster = nil }
            let loadedShow = loadRecord(cacheKey: cacheKey)
            let showIsTV = loadedShow.map { $0.mediaType == "tv" || $0.mediaType == "series" } ?? false
            let needsEpisodes = record?.episodes.isEmpty == true && !(apiKey ?? "").isEmpty && showIsTV && (loadedShow?.tmdbId ?? 0) > 0
            if record == nil || poster?.isEmpty != false || needsEpisodes {
                let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var fetched: (record: CachedSeasonRecord, poster: Data?)?
                var fetchedFromTMDB = false
                let showRecord = loadedShow
                if !trimmedKey.isEmpty, let show = showRecord, (show.mediaType == "tv" || show.mediaType == "series"), show.tmdbId > 0 {
                    fetched = await fetchTMDBSeason(tvId: show.tmdbId, seasonNumber: season, apiKey: trimmedKey)
                    fetchedFromTMDB = (fetched?.poster?.isEmpty == false)
                }
                if fetched?.poster == nil, poster?.isEmpty != false, !cacheKey.hasPrefix("手动填写-"),
                   Date().timeIntervalSince(posterAttempts[memKey] ?? .distantPast) > 120 {
                    posterAttempts[memKey] = Date()
                    let fallback = await fetchTVmazeSeason(imdbId: showRecord?.imdbId, title: showRecord?.displayTitle ?? base.displayTitle, seasonNumber: season)
                    if let fallback {
                        // Keep the original episode list when only artwork is missing.
                        fetched = (fetched?.record ?? record ?? fallback.record, fallback.poster)
                    }
                }
                if let fetched {
                    record = fetched.record
                    poster = fetched.poster ?? poster
                    try? FileManager.default.createDirectory(at: seasonDir, withIntermediateDirectories: true)
                    if let enc = try? JSONEncoder().encode(fetched.record) {
                        try? enc.write(to: seasonDir.appendingPathComponent("season.json"), options: .atomic)
                        seasonYearCache[seasonDir.path] = fetched.record.year
                    }
                    enqueueTranslation(cacheKey, season: season)
                    if let p = fetched.poster, !p.isEmpty {
                        try? p.write(to: seasonDir.appendingPathComponent("poster.jpg"), options: .atomic)
                        if fetchedFromTMDB, let show = showRecord, show.tmdbId > 0 {
                            try? p.write(to: variant(show, seasonDir, "zh-CN", "jpg"), options: .atomic)
                        }
                    }
                    invalidateGallerySnapshot()
                }
            }
            // Failed requests and partial disk entries must be retryable.
            if let record, let poster, !poster.isEmpty {
                seasonMemoryCache[memKey] = (record, poster)
            }
        }

        let seasonShowIdentity: String
        if let loaded = loadRecord(cacheKey: cacheKey) {
            if loaded.tmdbId > 0 {
                seasonShowIdentity = "tmdb-tv-\(loaded.tmdbId)"
            } else if let iid = loaded.imdbId {
                seasonShowIdentity = "cinemeta-series-\(iid)"
            } else {
                seasonShowIdentity = cacheKey
            }
        } else {
            seasonShowIdentity = cacheKey
        }
        let seasonEpisodes: [VideoEpisodeMetadata] = (record?.episodes ?? []).map { ep in
            VideoEpisodeMetadata(season: ep.season, episode: ep.episode, title: ep.title, overview: ep.overview,
                                 airDate: ep.airDate, runtimeText: ep.runtimeText, stillURLString: ep.stillURLString,
                                 showIdentity: seasonShowIdentity)
        }
        // 当前季分集优先取季缓存，其余季保留剧集级（Cinemeta 全季）数据
        let mergedEpisodes = seasonEpisodes.isEmpty
            ? base.episodes
            : seasonEpisodes + base.episodes.filter { $0.season != season }
        // 无 TMDB 季数据时，用该季第一集播出年份区分各季
        let seasonYear = record?.year ?? mergedEpisodes
            .filter { $0.season == season }
            .sorted { $0.episode < $1.episode }
            .first?.airDate.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }

        return VideoEntryDetailMetadata(
            displayTitle: base.displayTitle, originalTitle: base.originalTitle,
            year: seasonYear ?? base.year,
            runtimeText: base.runtimeText,
            contentRating: base.contentRating,
            rating: base.rating,
            genres: base.genres,
            overview: (record?.overview?.isEmpty == false ? record?.overview : nil) ?? base.overview,
            cast: base.cast,
            backdropData: base.backdropData,
            logoData: base.logoData,
            posterData: poster ?? (season == 1 ? base.posterData : nil),
            episodes: mergedEpisodes, matchedSeason: season,
            mediaType: base.mediaType ?? "tv"
        )
    }

    private func loadRecord(cacheKey: String) -> CachedTMDBRecord? {
        guard let d = try? Data(contentsOf: entryDirectory(for: cacheKey).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(CachedTMDBRecord.self, from: d)
    }

    private func loadSummary(cacheKey: String) -> GalleryRecordSummary? {
        if let cached = summaryCache[cacheKey] {
            return cached
        }
        guard let d = try? Data(contentsOf: entryDirectory(for: cacheKey).appendingPathComponent("meta.json")),
              let decoded = try? JSONDecoder().decode(GalleryRecordSummary.self, from: d) else {
            summaryCache[cacheKey] = Optional<GalleryRecordSummary>.none
            return nil
        }
        summaryCache[cacheKey] = decoded
        return decoded
    }

    private func loadSeasonYear(in seasonDir: URL) -> String? {
        let pathKey = seasonDir.path
        if let cached = seasonYearCache[pathKey] {
            return cached
        }
        let metaURL = seasonDir.appendingPathComponent("season.json")
        let year: String? = {
            guard let data = try? Data(contentsOf: metaURL),
                  let rec = try? JSONDecoder().decode(SeasonYearOnly.self, from: data),
                  let y = rec.year, !y.isEmpty else {
                return nil
            }
            return y
        }()
        seasonYearCache[pathKey] = year
        return year
    }

    private func galleryVariantURL(tmdbId: Int, _ dir: URL, _ choice: String, _ ext: String) -> URL {
        let keyChoice = choice == "original" ? "original-v2" : choice
        return dir.appendingPathComponent("localized-\(tmdbId)-\(keyChoice).\(ext)")
    }

    private func loadGalleryLocalText(tmdbId: Int, _ dir: URL, _ choice: String) -> GalleryLocalText? {
        guard choice != "auto",
              let bytes = try? Data(contentsOf: galleryVariantURL(tmdbId: tmdbId, dir, choice, "json")) else { return nil }
        return try? JSONDecoder().decode(GalleryLocalText.self, from: bytes)
    }

    private func fetchTVmazeSeason(imdbId: String?, title: String, seasonNumber: Int) async -> (record: CachedSeasonRecord, poster: Data?)? {
        struct Show: Decodable { let id: Int }
        struct Season: Decodable {
            struct Img: Decodable { let medium: String?; let original: String? }
            let number: Int?; let premiereDate: String?; let summary: String?; let image: Img?
        }
        func get<T: Decodable>(_ s: String, _ t: T.Type) async -> T? {
            guard let url = URL(string: s) else { return nil }
            var req = URLRequest(url: url); req.timeoutInterval = 10
            guard let (d, r) = try? await session.data(for: req),
                  let h = r as? HTTPURLResponse, (200...299).contains(h.statusCode) else { return nil }
            return try? JSONDecoder().decode(T.self, from: d)
        }
        var show: Show?
        if let imdbId, !imdbId.isEmpty {
            show = await get("https://api.tvmaze.com/lookup/shows?imdb=\(imdbId)", Show.self)
        }
        if show == nil, imdbId == nil, let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            show = await get("https://api.tvmaze.com/singlesearch/shows?q=\(q)", Show.self)
        }
        guard let show, let seasons = await get("https://api.tvmaze.com/shows/\(show.id)/seasons", [Season].self),
              let s = seasons.first(where: { $0.number == seasonNumber }) else { return nil }
        var poster = await downloadRawImage(urlString: s.image?.original)
        if poster == nil { poster = await downloadRawImage(urlString: s.image?.medium) }
        let summary = s.summary?.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let year = s.premiereDate.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }
        return (CachedSeasonRecord(season: seasonNumber, year: year, overview: summary?.isEmpty == true ? nil : summary, episodes: []), poster)
    }

    private func fetchTMDBSeason(tvId: Int, seasonNumber: Int, apiKey: String) async -> (record: CachedSeasonRecord, poster: Data?)? {
        let data: Data
        if let shared = seasonResponses.removeValue(forKey: "\(tvId)/\(seasonNumber)") {
            data = shared
        } else {
            guard let req = buildRequest(path: "tv/\(tvId)/season/\(seasonNumber)", queryItems: [URLQueryItem(name: "language", value: "zh-CN")], apiKey: apiKey),
                  let (bytes, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            data = bytes
        }
        struct Resp: Decodable {
            struct Ep: Decodable {
                let episode_number: Int?; let name: String?; let overview: String?
                let air_date: String?; let runtime: Int?; let still_path: String?
            }
            let air_date: String?; let overview: String?; let poster_path: String?; let episodes: [Ep]?
        }
        guard let r = try? JSONDecoder().decode(Resp.self, from: data) else { return nil }
        let eps: [CachedTMDBRecord.CachedEpisodeRecord] = (r.episodes ?? []).compactMap { ep in
            guard let n = ep.episode_number, n > 0 else { return nil }
            let rt = ep.runtime.flatMap { m -> String? in m > 0 ? (m >= 60 ? "\(m / 60)小时\(m % 60)分钟" : "\(m)分钟") : nil }
            return .init(season: seasonNumber, episode: n, title: ep.name?.isEmpty == false ? ep.name! : "第 \(n) 集",
                         overview: ep.overview?.isEmpty == true ? nil : ep.overview, airDate: ep.air_date,
                         runtimeText: rt, stillURLString: ep.still_path.map { "https://image.tmdb.org/t/p/w500\($0)" })
        }
        var poster = await downloadTMDBImage(path: r.poster_path, size: "w500")
        if poster == nil, !Task.isCancelled,
           let request = buildRequest(path: "tv/\(tvId)/season/\(seasonNumber)/images", queryItems: [], apiKey: apiKey),
           let (bytes, response) = try? await session.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200 {
            struct Images: Decodable {
                struct Image: Decodable {
                    let file_path: String
                    let iso_639_1: String?
                }
                let posters: [Image]
            }
            if let images = try? JSONDecoder().decode(Images.self, from: bytes) {
                let ordered = images.posters.filter { $0.iso_639_1 == "zh" } + images.posters
                if let alternative = ordered.first(where: { $0.file_path != r.poster_path }) {
                    poster = await downloadTMDBImage(path: alternative.file_path, size: "w500")
                }
            }
        }
        let year = r.air_date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }
        return (CachedSeasonRecord(season: seasonNumber, year: year, overview: r.overview, episodes: eps), poster)
    }

    /// 剧集级（不区分季）元数据：L1 内存 → L2 磁盘 → 在线刮削。
    // Missing artwork must not turn an otherwise valid metadata hit into a permanent miss.
    private var posterAttempts: [String: Date] = [:]
    private var repairs: [String: Task<Data?, Never>] = [:]

    public func repairIndexedPoster(for file: VFSEntry, apiKey: String?, sourceKey: String? = nil) async -> Bool {
        let filename = VideoFilenameMetadataParser.metadataFilename(for: file)
        let key = storageKey(Self.extractSearchQuery(from: filename),
                             VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.season,
                             filename: filename, sourceKey: sourceKey, relativePath: file.relativePath)
        guard let hit = loadFromDisk(cacheKey: key), hit.posterData == nil else { return false }
        return await repairingPoster(hit, key: key, apiKey: apiKey).posterData != nil
    }

    private func repairingPoster(_ hit: VideoEntryDetailMetadata, key: String, apiKey: String?) async -> VideoEntryDetailMetadata {
        guard hit.posterData?.isEmpty != false, !key.hasPrefix("手动填写-") else { return hit }
        if let pending = repairs[key] {
            _ = await pending.value
            return loadFromDisk(cacheKey: key) ?? hit
        }
        guard Date().timeIntervalSince(posterAttempts[key] ?? .distantPast) > 120,
              let record = loadRecord(cacheKey: key) else { return hit }
        posterAttempts[key] = Date()
        let task = Task { await self.recoverArtwork(record, apiKey: apiKey) }
        repairs[key] = task
        defer { repairs[key] = nil }
        guard let data = await task.value, !task.isCancelled,
              loadRecord(cacheKey: key)?.cachedAt == record.cachedAt else { return hit }
        do {
            try data.write(to: entryDirectory(for: key).appendingPathComponent("poster.jpg"), options: .atomic)
            invalidateGallerySnapshot()
            let updated = loadFromDisk(cacheKey: key) ?? hit
            memoryCache[key] = updated
            return updated
        } catch { return hit }
    }

    private func recoverArtwork(_ record: CachedTMDBRecord, apiKey: String?) async -> Data? {
        let movie = record.mediaType == "movie"
        if let apiKey, !apiKey.isEmpty, record.tmdbId > 0,
           let request = buildRequest(path: "\(movie ? "movie" : "tv")/\(record.tmdbId)/images",
                                      queryItems: [], apiKey: apiKey),
           let data = await searchData(request),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let posters = json["posters"] as? [[String: Any]] {
            let ordered = posters.filter { $0["iso_639_1"] as? String == "zh" } + posters
            var tried = Set<String>()
            for row in ordered {
                guard let path = row["file_path"] as? String, tried.insert(path).inserted else { continue }
                if let bytes = await downloadTMDBImage(path: path, size: "w342"), validArtwork(bytes) { return bytes }
                if tried.count >= 3 || Task.isCancelled { break }
            }
        }
        var external = record.imdbId
        if external == nil, record.tmdbId > 0, let apiKey, !apiKey.isEmpty,
           let request = buildRequest(path: "\(movie ? "movie" : "tv")/\(record.tmdbId)/external_ids", queryItems: [], apiKey: apiKey),
           let data = await searchData(request),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            external = json["imdb_id"] as? String
        }
        if let id = external, id.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil,
           let link = await imdbItem(id, type: movie ? "movie" : "series").first?.posterURLString,
           let data = await downloadRawImage(urlString: link), validArtwork(data) { return data }
        return nil
    }

    private func validArtwork(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil
    }

    private func resolveShowMetadata(for filename: String, apiKey: String?, local: Int?,
                                     sourceKey: String? = nil, relativePath: String? = nil) async -> VideoEntryDetailMetadata? {
        let query = Self.extractSearchQuery(from: filename)
        guard !query.title.isEmpty else { return nil }
        let key = storageKey(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
        let binding = match(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
        let cachedRecordIsTV = loadRecord(cacheKey: key).map { $0.mediaType == "tv" || $0.mediaType == "series" } ?? false
        let isTV = binding?.isTV ?? (cachedRecordIsTV || query.isTV)
        let seasonNumber = binding?.season ?? local ?? 1

        // 1. L1 内存缓存（< 0.1ms）
        if let hit = memoryCache[key], (!isTV || !hit.episodes.isEmpty || binding != nil) {
            return await repairingPoster(hit, key: key, apiKey: apiKey)
        }

        // 2. L2 用户数据目录磁盘缓存（~1-3ms，离线可用；若剧集旧缓存无分集列表则在线升级补全）
        let diskHit = loadFromDisk(cacheKey: key)
        let wrongType = isTV && loadRecord(cacheKey: key)?.mediaType == "movie"
        if let diskHit, !wrongType, (!isTV || !diskHit.episodes.isEmpty || binding != nil) {
            memoryCache[key] = diskHit
            return await repairingPoster(diskHit, key: key, apiKey: apiKey)
        }

        // 3. 在线刮削（合并并发请求）：已填 TMDB Key 优先走 TMDB（全中文），未填或未命中自动回退免 Key 公开影视元数据
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let existing = inFlightTasks[key] {
            return await existing.value ?? diskHit
        }

        let task = Task<VideoEntryDetailMetadata?, Never> {
            if let binding {
                return await self.loadBinding(binding, query: query, season: seasonNumber, apiKey: trimmedKey)
            }
            if !trimmedKey.isEmpty,
               let tmdbHit = await self.fetchAndCacheFromTMDB(query: query, seasonNumber: seasonNumber, cacheKey: key, apiKey: trimmedKey) {
                return tmdbHit
            }
            return await self.fetchAndCacheFromPublicCatalog(query: query, cacheKey: key)
        }
        inFlightTasks[key] = task
        let result = await task.value ?? diskHit
        inFlightTasks.removeValue(forKey: key)
        if let result {
            memoryCache[key] = result
            return await repairingPoster(result, key: key, apiKey: apiKey)
        }
        return result
    }

    /// 快速读取某部影片的海报图（用于详情页底部同目录横向海报墙，绝不阻塞主线程）。
    public func resolvePosterData(for filename: String, apiKey: String?, folderSeason: Int? = nil,
                                  sourceKey: String? = nil, relativePath: String? = nil) async -> Data? {
        let info = await resolveCardInfo(for: filename, apiKey: apiKey, folderSeason: folderSeason,
                                         sourceKey: sourceKey, relativePath: relativePath)
        return info.posterData
    }

    /// 快速读取网格卡片展示所需的海报图、刮削年份与标题（L1/L2 缓存零网络毫秒级返回；命中缓存时跳过 backdrop/logo/episodes 读取）。
    public func resolveCardInfo(for filename: String, apiKey: String?, folderSeason: Int? = nil,
                                sourceKey: String? = nil, relativePath: String? = nil) async -> FolderPosterCardInfo {
        let query = Self.extractSearchQuery(from: filename)
        let local = folderSeason ?? Self.extractSeasonNumber(from: filename)
        let binding = match(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
        let pinned = binding != nil
        let key = storageKey(query, local, filename: filename, sourceKey: sourceKey, relativePath: relativePath)

        // 轻量缓存快路径：仅读取 GalleryRecordSummary + 单张海报 + 目标语言标题，彻底避免为网格卡片读取数 MB 背景图和数百集 JSON。
        if !query.title.isEmpty, let summary = loadSummary(cacheKey: key) {
            let recordIsTV = (summary.mediaType == "tv" || summary.mediaType == "series")
            let isTV = binding?.isTV ?? (recordIsTV || query.isTV)
            let wrongCachedMovie = isTV && summary.mediaType == "movie"
            if !wrongCachedMovie {
                let textLang = cacheLanguage(MediaLanguage.metadata.selection)
                let artLang = cacheLanguage(MediaLanguage.artwork.selection)
                let dir = entryDirectory(for: key)
                let matchedSeason: Int? = isTV ? (binding?.season ?? local ?? (recordIsTV ? 1 : nil)) : nil
                let localTextHit: GalleryLocalText? = (textLang != "auto" && summary.tmdbId > 0)
                    ? loadGalleryLocalText(tmdbId: summary.tmdbId, dir, textLang)
                    : nil
                let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let needsOnlineText = (textLang != "auto" && summary.tmdbId > 0 && localTextHit == nil && !trimmedKey.isEmpty)

                if !needsOnlineText {
                    let posterData: Data? = {
                        if let season = matchedSeason {
                            let seasonDir = dir.appendingPathComponent("seasons/s\(season)", isDirectory: true)
                            if artLang != "auto", summary.tmdbId > 0,
                               let d = try? Data(contentsOf: galleryVariantURL(tmdbId: summary.tmdbId, seasonDir, artLang, "jpg")), !d.isEmpty {
                                return d
                            }
                            if let d = try? Data(contentsOf: seasonDir.appendingPathComponent("poster.jpg")), !d.isEmpty {
                                return d
                            }
                            if season == 1 {
                                if artLang != "auto", summary.tmdbId > 0,
                                   let d = try? Data(contentsOf: galleryVariantURL(tmdbId: summary.tmdbId, dir, artLang, "jpg")), !d.isEmpty {
                                    return d
                                }
                                if let d = try? Data(contentsOf: dir.appendingPathComponent("poster.jpg")), !d.isEmpty {
                                    return d
                                }
                            }
                            return nil
                        } else {
                            if artLang != "auto", summary.tmdbId > 0,
                               let d = try? Data(contentsOf: galleryVariantURL(tmdbId: summary.tmdbId, dir, artLang, "jpg")), !d.isEmpty {
                                return d
                            }
                            if let d = try? Data(contentsOf: dir.appendingPathComponent("poster.jpg")), !d.isEmpty {
                                return d
                            }
                            return nil
                        }
                    }()

                    // 若需要额外按语言下载海报或缺失海报需触发自动修复，则回退完整 resolveMetadata 路径。
                    let needsOnlineLocalizedArt: Bool = {
                        guard artLang != "auto", summary.tmdbId > 0, !trimmedKey.isEmpty else { return false }
                        let allowFetch = (artLang != "en-US" && artLang != "zh-CN")
                            || (artLang == "zh-CN" && summary.mediaType == "series")
                        guard allowFetch else { return false }
                        let targetDir = matchedSeason.map { dir.appendingPathComponent("seasons/s\($0)", isDirectory: true) } ?? dir
                        return !FileManager.default.fileExists(atPath: galleryVariantURL(tmdbId: summary.tmdbId, targetDir, artLang, "jpg").path)
                    }()

                    if let posterData, !posterData.isEmpty, !needsOnlineLocalizedArt {
                        let resolvedTitle = localTextHit?.title
                            ?? (textLang == "original" ? summary.originalTitle : nil)
                            ?? summary.displayTitle
                        let resolvedYear: String? = {
                            if let season = matchedSeason {
                                let seasonDir = dir.appendingPathComponent("seasons/s\(season)", isDirectory: true)
                                if let sy = loadSeasonYear(in: seasonDir) { return sy }
                            }
                            return summary.year
                        }()
                        let names = [summary.displayTitle, summary.originalTitle].compactMap { $0 }
                        let exact = Self.titleVariants(query.title).contains { title in
                            names.contains { Self.matchScore(queryTitle: title, queryYear: nil, candidateTitle: $0, candidateYear: nil) >= 140 }
                        }
                        let yearMismatch = !query.isTV && query.year != nil && query.year != summary.year
                        let wrongType = query.isTV != recordIsTV
                        let review = !pinned && (!exact || yearMismatch || wrongType)
                        let movieIdentity: String? = {
                            guard summary.mediaType == "movie" else { return nil }
                            if summary.tmdbId > 0 { return "movie:tmdb:\(summary.tmdbId)" }
                            if let imdb = summary.imdbId, !imdb.isEmpty { return "movie:imdb:\(imdb)" }
                            let t = resolvedTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if !t.isEmpty { return "movie:title:\(t)|\(resolvedYear ?? "")" }
                            return nil
                        }()
                        return FolderPosterCardInfo(
                            posterData: posterData,
                            year: resolvedYear,
                            displayTitle: resolvedTitle,
                            originalTitle: summary.originalTitle,
                            needsReview: review,
                            mediaIdentity: movieIdentity
                        )
                    }
                }
            }
        }

        let meta = await resolveMetadata(for: filename, apiKey: apiKey, folderSeason: folderSeason,
                                         sourceKey: sourceKey, relativePath: relativePath)
        let record = loadRecord(cacheKey: key)
        let names = [record?.displayTitle, record?.originalTitle].compactMap { $0 }
        let exact = Self.titleVariants(query.title).contains { title in
            names.contains { Self.matchScore(queryTitle: title, queryYear: nil, candidateTitle: $0, candidateYear: nil) >= 140 }
        }
        let yearMismatch = !query.isTV && query.year != nil && query.year != record?.year
        let wrongType = query.isTV != (record?.mediaType == "tv" || record?.mediaType == "series")
        let review = meta == nil || (!pinned && (!exact || yearMismatch || wrongType))
        let movieIdentity: String? = {
            guard let record, record.mediaType == "movie" else { return nil }
            if record.tmdbId > 0 { return "movie:tmdb:\(record.tmdbId)" }
            if let imdb = record.imdbId, !imdb.isEmpty { return "movie:imdb:\(imdb)" }
            let t = (meta?.displayTitle ?? record.displayTitle).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !t.isEmpty { return "movie:title:\(t)|\(meta?.year ?? record.year ?? "")" }
            return nil
        }()
        return FolderPosterCardInfo(
            posterData: meta?.posterData ?? meta?.backdropData,
            year: meta?.year,
            displayTitle: meta?.displayTitle, originalTitle: meta?.originalTitle,
            needsReview: review,
            mediaIdentity: movieIdentity
        )
    }

    /// 读取并持久化缓存电视剧某一集的 16:9 剧照（L1 内存 + L2 磁盘 `episodes/sXeY.jpg`）。
    public func resolveEpisodeStillData(
        forShowFilename filename: String,
        season: Int,
        episode: Int,
        stillURLString: String?,
        sourceKey: String? = nil,
        relativePath: String? = nil,
        showIdentity explicitIdentity: String? = nil
    ) async -> Data? {
        // Never fall back to cached stills when the episode has no verified still URL.
        guard let stillURLString, !stillURLString.isEmpty else { return nil }
        let showIdentity: String
        let episodesDir: URL
        if let explicitIdentity, !explicitIdentity.isEmpty {
            // Explicit namespaced show identity completely bypasses filename inference.
            showIdentity = explicitIdentity
            let showHash = Self.showIdentityHash(showIdentity)
            episodesDir = cacheDirectory.appendingPathComponent("episodes-v2/\(showHash)", isDirectory: true)
        } else {
            let query = Self.extractSearchQuery(from: filename)
            guard !query.title.isEmpty else { return nil }
            let key = storageKey(query, Self.extractSeasonNumber(from: filename), filename: filename,
                                 sourceKey: sourceKey, relativePath: relativePath)
            let record = loadRecord(cacheKey: key)
            showIdentity = record.map {
                $0.tmdbId > 0 ? "tmdb-tv-\($0.tmdbId)" : ($0.imdbId.map { "cinemeta-series-\($0)" } ?? key)
            } ?? key
            let showHash = Self.showIdentityHash(showIdentity)
            episodesDir = cacheDirectory.appendingPathComponent("episodes-v2/\(showHash)", isDirectory: true)
        }
        let showHash = SHA256.hash(data: Data(showIdentity.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let urlHash = SHA256.hash(data: Data(stillURLString.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let memKey = "v2:\(showIdentity):s\(season)e\(episode):\(urlHash)"

        if let mem = episodeStillCache[memKey] {
            return mem
        }

        let fileURL = episodesDir.appendingPathComponent("\(showHash)-s\(season)e\(episode)-\(urlHash).jpg")
        if let disk = try? Data(contentsOf: fileURL), !disk.isEmpty {
            episodeStillCache[memKey] = disk
            return disk
        }

        let gen = episodeStillGeneration
        let showGen = stillGenerations[showIdentity]
        guard !Task.isCancelled,
              let downloaded = await downloadRawImage(urlString: stillURLString),
              !downloaded.isEmpty,
              !Task.isCancelled,
              episodeStillGeneration == gen, stillGenerations[showIdentity] == showGen else {
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: episodesDir, withIntermediateDirectories: true)
            try downloaded.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("[Orbiray.Metadata] episode_still write_failed")
        }
        episodeStillCache[memKey] = downloaded
        return downloaded
    }

    private var episodeStillGeneration: UInt64 = 0
    private var sharedRateLimitUntil: Date?
    private var lastBackfillIssue: String?
    private var stillGenerations: [String: UInt64] = [:]

    private static func showIdentityHash(_ showIdentity: String) -> String {
        SHA256.hash(data: Data(showIdentity.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private func invalidateEpisodeStills(for showIdentity: String?) {
        guard let showIdentity, !showIdentity.isEmpty else {
            episodeStillGeneration &+= 1
            stillGenerations.removeAll()
            episodeStillCache.removeAll()
            try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("episodes-v2", isDirectory: true))
            return
        }
        stillGenerations[showIdentity, default: 0] &+= 1
        let memPrefix = "v2:\(showIdentity):"
        episodeStillCache = episodeStillCache.filter { !$0.key.hasPrefix(memPrefix) }
        let showHash = Self.showIdentityHash(showIdentity)
        try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("episodes-v2/\(showHash)", isDirectory: true))
    }

    public nonisolated func cacheStats() async -> (itemCount: Int, totalBytes: UInt64) {
        let root = cacheDirectory
        return await Task.detached(priority: .utility) {
            Self.computeCacheStatsSync(at: root)
        }.value
    }

    private nonisolated static func computeCacheStatsSync(at root: URL) -> (itemCount: Int, totalBytes: UInt64) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return (0, 0)
        }
        var count = 0
        var bytes: UInt64 = 0
        for dir in children {
            let metaFile = dir.appendingPathComponent("meta.json")
            if fm.fileExists(atPath: metaFile.path) {
                count += 1
            }
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let fileURL as URL in enumerator {
                    let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    bytes += UInt64(max(0, size))
                }
            }
        }
        return (count, bytes)
    }

    public func clearCache() {
        translationWorker?.cancel()
        translationWorker = nil
        pendingTranslations.removeAll()
        repairs.values.forEach { $0.cancel() }
        posterAttempts.removeAll()
        invalidateEpisodeStills(for: nil)
        parsedSources.removeAll()
        cachedIndex = nil
        summaryCache.removeAll()
        seasonYearCache.removeAll()
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
        seasonResponses.removeAll()
        memoryCache.removeAll()
        episodeStillCache.removeAll()
        seasonMemoryCache.removeAll()
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    /// 清除单个影片/文件夹的元数据缓存，便于重新刮削；可选同时移除手动绑定以恢复自动识别。
    public func invalidateCache(
        for filename: String,
        sourceKey: String? = nil,
        relativePath: String? = nil,
        clearManualBinding: Bool = false
    ) {
        let query = Self.extractSearchQuery(from: filename)
        let localSeason = Self.extractSeasonNumber(from: filename)
        let hasValidTitle = !query.title.isEmpty
        let ownKey = hasValidTitle ? Self.cacheKey(for: query) : ""
        let key = hasValidTitle
            ? storageKey(query, localSeason, filename: filename, sourceKey: sourceKey, relativePath: relativePath)
            : ""
        let existingRecord = hasValidTitle ? loadRecord(cacheKey: key) : nil
        let identity = existingRecord.map {
            $0.tmdbId > 0 ? "tmdb-tv-\($0.tmdbId)" : ($0.imdbId.map { "cinemeta-series-\($0)" } ?? key)
        } ?? key
        var removedManualBinding = false
        if clearManualBinding {
            var updated = bindings
            if let sourceKey, let relativePath {
                if updated.removeValue(forKey: Self.itemBindingKey(sourceKey: sourceKey, relativePath: relativePath)) != nil {
                    removedManualBinding = true
                }
                // 同步移除直接父目录及可穿透祖先目录的显式文件夹覆盖
                var dir = Self.normalizedRelativeDirectory(of: relativePath)
                var depth = 0
                while !dir.isEmpty && depth <= 3 {
                    if updated.removeValue(forKey: Self.folderKey(sourceKey: sourceKey, path: dir)) != nil {
                        removedManualBinding = true
                    }
                    if updated.removeValue(forKey: Self.folderKey(sourceKey: sourceKey, path: "/" + dir)) != nil {
                        removedManualBinding = true
                    }
                    let leaf = (dir as NSString).lastPathComponent
                    let parent = (dir as NSString).deletingLastPathComponent
                    guard !parent.isEmpty, parent != ".", parent != "/",
                          Self.isTechnicalSubfolderName(leaf) || Self.explicitSeason(in: leaf) != nil else { break }
                    dir = parent
                    depth += 1
                }
            }
            if updated.removeValue(forKey: Self.fileBindingKey(for: filename)) != nil {
                removedManualBinding = true
            }
            if hasValidTitle {
                if updated.removeValue(forKey: ownKey + "#s" + String(localSeason ?? 1)) != nil {
                    removedManualBinding = true
                }
                if updated.removeValue(forKey: ownKey) != nil {
                    removedManualBinding = true
                }
            }
            if removedManualBinding {
                bindings = updated
                if let encoded = try? JSONEncoder().encode(updated) {
                    try? encoded.write(to: bindingURL, options: .atomic)
                }
                if let sourceKey { parsedSources[sourceKey] = nil } else { parsedSources.removeAll() }
            }
        }
        guard hasValidTitle else {
            if removedManualBinding {
                seasonResponses.removeAll()
                invalidateDirectoryConsistency()
                invalidateGallerySnapshot()
            }
            return
        }
        // 清除手动绑定且原存储键为共享 TMDB/Cinemeta 目录（key != ownKey，含 directoryConsistency 推导出的共享键）时，
        // 绝不删除共享缓存目录，避免误删另一部在库影片的元数据；仅彻底失效本条目的 ownKey 缓存。
        let lowerKey = key.lowercased()
        let isSharedIdentityKey = (key != ownKey) && (lowerKey.hasPrefix("tmdb-") || lowerKey.hasPrefix("cinemeta-"))
        let keysToPurge: [String] = ((clearManualBinding && isSharedIdentityKey) || (removedManualBinding && key != ownKey))
            ? [ownKey]
            : Array(Set([key, ownKey]))
        for purgeKey in keysToPurge {
            repairs[purgeKey]?.cancel()
            posterAttempts[purgeKey] = nil
            memoryCache.removeValue(forKey: purgeKey)
            summaryCache.removeValue(forKey: purgeKey)
            let dirPrefix = entryDirectory(for: purgeKey).path
            seasonYearCache = seasonYearCache.filter { !$0.key.hasPrefix(dirPrefix) }
            seasonMemoryCache = seasonMemoryCache.filter { !$0.key.hasPrefix("\(purgeKey)#") }
            if !purgeKey.hasPrefix("手动填写-") {
                try? FileManager.default.removeItem(at: entryDirectory(for: purgeKey))
            }
        }
        seasonResponses.removeAll()
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
        invalidateEpisodeStills(for: identity)
    }

    private actor Issues {
        var messages = Set<String>()
        func add(_ text: String) { messages.insert(text) }
    }
    @TaskLocal private static var issues: Issues?

    private func searchData(_ request: URLRequest) async -> Data? {
        let source = request.url?.host == "api.themoviedb.org" ? "TMDB" : "Cinemeta"
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200...299: return data
            case 404: break
            case 401, 403:
                NSLog("[Orbiray.Metadata] %@ auth_error HTTP %ld", source, code)
                await Self.issues?.add(source + uiText(" 授权失败，请检查密钥或访问权限", " authorization failed. Check the key and permissions."))
            case 429:
                NSLog("[Orbiray.Metadata] %@ rate_limited HTTP %ld", source, code)
                await Self.issues?.add(source + uiText(" 请求过多，请稍后重试", " rate limit reached. Try again later."))
            default:
                NSLog("[Orbiray.Metadata] %@ http_error HTTP %ld", source, code)
                await Self.issues?.add(source + uiText(" 服务异常（HTTP ", " service error (HTTP ") + String(code) + "）")
            }
        } catch {
            NSLog("[Orbiray.Metadata] %@ network_error", source)
            await Self.issues?.add(source + uiText(" 网络连接失败，请检查网络后重试", " connection failed. Check your network."))
        }
        return nil
    }

    public func manualSearch(keyword: String, mediaTypeFilter: String, apiKey: String?) async -> MetadataSearchReport {
        let issues = Issues()
        let items = await Self.$issues.withValue(issues) {
            await searchCandidates(keyword: keyword, mediaTypeFilter: mediaTypeFilter, apiKey: apiKey)
        }
        return MetadataSearchReport(items: items, message: await issues.messages.sorted().joined(separator: " · "),
                                    seasons: { await self.seasonOptions($0, apiKey: apiKey) })
    }

    private func seasonOptions(_ show: MetadataSearchCandidate, apiKey: String?) async -> [MetadataSearchCandidate] {
        var options: [MetadataSearchCandidate] = []
        func add(_ n: Int, _ date: String?, _ count: Int?, _ poster: String?) {
            guard n >= 0, !options.contains(where: { $0.season == n }) else { return }
            var row = MetadataSearchCandidate(provider: show.provider, remoteId: show.remoteId,
                mediaType: show.mediaType, title: show.title, year: date.map { String($0.prefix(4)) },
                overview: count.map { uiText("\($0) 集", "\($0) episodes") }, posterURLString: poster)
            row.season = n
            options.append(row)
        }
        if show.provider == .tmdb, let apiKey, let id = Int(show.remoteId),
           let request = buildRequest(path: "tv/\(id)", queryItems: [.init(name: "language", value: "zh-CN")], apiKey: apiKey),
           let data = await searchData(request),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let seasons = object["seasons"] as? [[String: Any]] {
            for item in seasons {
                guard let n = item["season_number"] as? Int else { continue }
                add(n, item["air_date"] as? String, item["episode_count"] as? Int,
                    (item["poster_path"] as? String).map { "https://image.tmdb.org/t/p/w185" + $0 })
            }
        } else if show.provider == .cinemeta,
                  show.remoteId.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil,
                  let url = URL(string: "https://v3-cinemeta.strem.io/meta/series/\(show.remoteId).json"),
                  let data = await searchData(URLRequest(url: url, timeoutInterval: 10)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let meta = object["meta"] as? [String: Any], let videos = meta["videos"] as? [[String: Any]] {
            for (n, episodes) in Dictionary(grouping: videos, by: { $0["season"] as? Int ?? -1 }) {
                add(n, episodes.compactMap { $0["released"] as? String }.min(), episodes.count, nil)
            }
        }
        return options.sorted { ($0.season ?? 0) < ($1.season ?? 0) }
    }

    static func manualKeywords(_ text: String) -> [String] {
        let stem = text.replacingOccurrences(of: #"(?i)\.(mkv|mp4|avi|mov|ts|m4v|webm)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:全\s*\d+\s*集|第[一二三四五六七八九十百\d]+[季集话話]|已完结|高码率|[48]K高码率).*$"#, with: "", options: .regularExpression)
        let clean = extractSearchQuery(from: stem + ".mkv").title
        let base = clean.isEmpty ? text : clean
        var names = titleVariants(base)
        let aliases = text.components(separatedBy: CharacterSet(charactersIn: "/／|｜（(【[")).compactMap { part -> String? in
            let alias = part.components(separatedBy: CharacterSet(charactersIn: "）)】]")).first ?? ""
            let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.count >= 2, name.range(of: #"\p{L}"#, options: .regularExpression) != nil,
                  name.range(of: #"(?i)^(?:4k|8k|1080p|2160p|hdr|s\d+|字幕组)"#, options: .regularExpression) == nil else { return nil }
            return extractSearchQuery(from: name + ".mkv").title
        }
        if aliases.count > 1 && !text.contains("/") { names += aliases.prefix(3) }
        for transform in ["Hant-Hans", "Hans-Hant"] {
            if let variant = base.applyingTransform(StringTransform(transform), reverse: false) {
                names += titleVariants(variant)
            }
        }
        var seen = Set<String>()
        return names.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private func imdbItem(_ id: String, type: String) async -> [MetadataSearchCandidate] {
        guard let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(type)/\(id).json"),
              let data = await searchData(URLRequest(url: url, timeoutInterval: 10)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = object["meta"] as? [String: Any], let title = meta["name"] as? String,
              (meta["type"] as? String ?? type) == type else { return [] }
        return [.init(provider: .cinemeta, remoteId: id, mediaType: type, title: title,
                      year: (meta["releaseInfo"] as? String).map { String($0.prefix(4)) },
                      overview: meta["description"] as? String, posterURLString: meta["poster"] as? String)]
    }

    public func searchCandidates(
        keyword: String,
        mediaTypeFilter: String = "all", // "all" | "movie" | "tv"
        apiKey: String?
    ) async -> [MetadataSearchCandidate] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var results: [MetadataSearchCandidate] = []
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmed.lowercased().hasPrefix("tmdb:") {
            guard !trimmedKey.isEmpty else { await Self.issues?.add(uiText("请在设置中配置 TMDB 密钥", "Add a TMDB key in Settings.")); return [] }
            guard let id = Int(trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)), id > 0 else { await Self.issues?.add(uiText("TMDB 编号格式示例 tmdb:1399", "TMDB ID example: tmdb:1399")); return [] }
            for type in ["tv", "movie"] where mediaTypeFilter == "all" || mediaTypeFilter == type {
                guard let detail = await fetchTMDBDetail(id: id, mediaType: type, apiKey: trimmedKey) else { continue }
                results.append(MetadataSearchCandidate(provider: .tmdb, remoteId: String(id), mediaType: type,
                    title: detail.displayTitle, year: detail.year, overview: detail.overview,
                    posterURLString: detail.posterPath.map { "https://image.tmdb.org/t/p/w342" + $0 }))
            }
            return results
        }
        let lower = trimmed.lowercased()
        let imdb = lower.hasPrefix("imdb:") ? String(lower.dropFirst(5)).trimmingCharacters(in: .whitespaces) : lower
        let exact = imdb.range(of: #"^tt[0-9]{7,10}$"#, options: .regularExpression) != nil
        if lower.hasPrefix("imdb:") && !exact {
            await Self.issues?.add(uiText("IMDb 编号格式示例 tt0944947", "IMDb ID example: tt0944947"))
            return []
        }
        let types = ["movie", "tv"].filter { mediaTypeFilter == "all" || mediaTypeFilter == $0 }
        var seen = Set<String>()
        for name in exact ? [imdb] : Self.manualKeywords(trimmed) {
            if Task.isCancelled { return [] }
            let batch = await withTaskGroup(of: [MetadataSearchCandidate].self) { group in
                for type in types {
                    let catalog = type == "tv" ? "series" : "movie"
                    if exact {
                        group.addTask { await self.imdbItem(imdb, type: catalog) }
                    } else {
                        if !trimmedKey.isEmpty {
                            group.addTask { await self.searchTMDBCandidates(keyword: name, type: type, apiKey: trimmedKey) }
                        }
                        group.addTask { await self.searchPublicCatalogCandidates(keyword: name, type: catalog) }
                    }
                }
                var rows = [MetadataSearchCandidate]()
                for await items in group { rows += items }
                return rows.sorted { $0.provider == .tmdb && $1.provider != .tmdb }
            }
            results += batch.filter { seen.insert($0.id).inserted }
            if results.contains(where: { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) { break }
            if let issues = Self.issues, await issues.messages.count >= (trimmedKey.isEmpty ? 1 : 2) { break }
        }
        return results
    }

    private func folderKey(_ source: NetworkMediaSourceConfig, _ path: String) -> String {
        Self.folderKey(sourceKey: GalleryTitle.key(source), path: path)
    }

    public func hasFolderOverride(source: NetworkMediaSourceConfig, path: String) -> Bool {
        bindings[folderKey(source, path)] != nil
    }

    public func clearFolderOverride(source: NetworkMediaSourceConfig, path: String) throws {
        var updated = bindings
        updated.removeValue(forKey: folderKey(source, path))
        try JSONEncoder().encode(updated).write(to: bindingURL, options: .atomic)
        bindings = updated
        parsedSources[GalleryTitle.key(source)] = nil
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
    }

    public func folderOverride(source: NetworkMediaSourceConfig, path: String, apiKey: String?) async -> FolderPosterCardInfo? {
        guard let binding = bindings[folderKey(source, path)] else { return nil }
        let query = Self.extractSearchQuery(from: (path as NSString).lastPathComponent + ".mkv")
        var base = memoryCache[binding.key] ?? loadFromDisk(cacheKey: binding.key)
        if base == nil {
            base = await loadBinding(binding, query: query, season: binding.season ?? 1, apiKey: apiKey ?? "")
        }
        guard var info = base else { return nil }
        if let season = binding.season {
            info = await applySeasonOverlay(base: info, cacheKey: binding.key, season: season, apiKey: apiKey)
        }
        info = await localized(info, key: binding.key, apiKey: apiKey)
        let record = loadRecord(cacheKey: binding.key)
        let movieIdentity: String? = {
            guard !binding.isTV else { return nil }
            if let record, record.tmdbId > 0 { return "movie:tmdb:\(record.tmdbId)" }
            if let imdb = record?.imdbId, !imdb.isEmpty { return "movie:imdb:\(imdb)" }
            let t = info.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !t.isEmpty { return "movie:title:\(t)|\(info.year ?? "")" }
            return nil
        }()
        return FolderPosterCardInfo(posterData: info.posterData ?? info.backdropData, year: info.year,
                                    displayTitle: info.displayTitle, originalTitle: info.originalTitle,
                                    mediaIdentity: movieIdentity)
    }

    public func applyCandidate(
        _ candidate: MetadataSearchCandidate,
        forFilename filename: String,
        apiKey: String?,
        folderSeason: Int? = nil, folder: (source: NetworkMediaSourceConfig, path: String)? = nil,
        sourceKey: String? = nil, relativePath: String? = nil
    ) async -> VideoEntryDetailMetadata? {
        let query = Self.extractSearchQuery(from: filename)
        guard folder != nil || !query.title.isEmpty else { return nil }
        let binding = Binding(provider: candidate.provider, remoteId: candidate.remoteId, isTV: candidate.isTV, season: candidate.season)
        let local = folderSeason ?? Self.extractSeasonNumber(from: filename) ?? 1
        let season = candidate.season ?? local
        if candidate.provider == .manual {
            guard UUID(uuidString: candidate.remoteId) != nil, !candidate.title.isEmpty else { return nil }
            var poster: Data?
            if let link = candidate.posterURLString {
                guard let url = URL(string: link), url.scheme == "https", url.user == nil, url.password == nil,
                      let data = await downloadRawImage(urlString: link),
                      let image = CGImageSourceCreateWithData(data as CFData, nil),
                      CGImageSourceCreateThumbnailAtIndex(image, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil else { return nil }
                poster = data
            }
            let record = CachedTMDBRecord(tmdbId: 0, mediaType: candidate.mediaType, displayTitle: candidate.title,
                year: candidate.year, runtimeText: nil, contentRating: nil, rating: nil, genres: [],
                overview: candidate.overview, cast: [], episodes: [], cachedAt: Date())
            saveToDisk(cacheKey: binding.key, record: record, backdrop: nil, poster: poster)
            if poster != nil && loadFromDisk(cacheKey: binding.key)?.posterData == nil { return nil }
        }
        guard let resolved = await loadBinding(binding, query: query, season: season, apiKey: apiKey ?? "") else { return nil }
        // Clear stale v2 episode stills for this binding key & resolved show identity so re-matched shows never display old thumbnails.
        let staleEpisodesDir = entryDirectory(for: binding.key).appendingPathComponent("episodes", isDirectory: true)
        try? FileManager.default.removeItem(at: staleEpisodesDir)
        let identities = Set(resolved.episodes.compactMap(\.showIdentity))
        if identities.isEmpty {
            let record = loadRecord(cacheKey: binding.key)
            invalidateEpisodeStills(for: record.map { $0.tmdbId > 0 ? "tmdb-tv-\($0.tmdbId)" : ($0.imdbId.map { "cinemeta-series-\($0)" } ?? binding.key) } ?? binding.key)
        } else {
            for identity in identities { invalidateEpisodeStills(for: identity) }
        }
        var updated = bindings
        if let folder {
            let folderSourceKey = GalleryTitle.key(folder.source)
            let normalizedFolder = folder.path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            updated[folderKey(folder.source, folder.path)] = binding
            // 文件夹作为剧集绑定时，清理该目录内旧的冲突单集 TV item 绑定，确保文件夹内全部集数统一跟随文件夹海报。
            if binding.isTV, let links = (try? galleryIndex())?[folderSourceKey] {
                for entry in links.values where Self.normalizedRelativeDirectory(of: entry.relativePath) == normalizedFolder {
                    let ik = Self.itemBindingKey(sourceKey: folderSourceKey, relativePath: entry.relativePath)
                    if updated[ik]?.isTV == true {
                        updated.removeValue(forKey: ik)
                    }
                }
            }
        } else if let sourceKey, let relativePath {
            // 新手动绑定严格按「源 + 相对路径」隔离，禁止写入全局 query / filename 键。
            updated[Self.itemBindingKey(sourceKey: sourceKey, relativePath: relativePath)] = binding
        } else {
            updated[Self.cacheKey(for: query) + (candidate.season == nil ? "" : "#s\(local)")] = binding
            updated[Self.fileBindingKey(for: filename)] = binding
        }
        do {
            try FileManager.default.createDirectory(at: bindingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: bindingURL, options: .atomic)
        } catch { return nil }
        bindings = updated
        if let folder { parsedSources[GalleryTitle.key(folder.source)] = nil }
        else if let sourceKey { parsedSources[sourceKey] = nil }
        else { parsedSources.removeAll() }
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
        memoryCache[binding.key] = resolved
        let finalMeta: VideoEntryDetailMetadata
        if binding.isTV && (folder == nil || binding.season != nil) {
            finalMeta = await applySeasonOverlay(base: resolved, cacheKey: binding.key, season: season, apiKey: apiKey)
        } else {
            finalMeta = resolved
        }
        return await localized(finalMeta, key: binding.key, apiKey: apiKey)
    }

    private func loadBinding(_ binding: Binding, query: SearchQuery, season: Int, apiKey: String) async -> VideoEntryDetailMetadata? {
        switch binding.provider {
        case .manual:
            return loadFromDisk(cacheKey: binding.key)
        case .tmdb:
            guard let id = Int(binding.remoteId), id > 0, !apiKey.isEmpty else { return nil }
            return await fetchAndSaveTMDBDetail(id: id, mediaType: binding.isTV ? "tv" : "movie",
                                                seasonNumber: season, cacheKey: binding.key, apiKey: apiKey)
        case .cinemeta:
            guard binding.remoteId.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil else { return nil }
            return await fetchAndSavePublicCatalogDetail(id: binding.remoteId, type: binding.isTV ? "series" : "movie",
                                                         fallbackTitle: query.title, fallbackYear: query.year, cacheKey: binding.key)
        }
    }

    // MARK: - Filename Query Extraction

    public struct SearchQuery: Equatable, Sendable {
        public let title: String
        public let year: String?
        public let isTV: Bool
    }

    static func titleVariants(_ title: String) -> [String] {
        guard title.range(of: #"\p{Han}"#, options: .regularExpression) != nil,
              title.range(of: #"[a-zA-Z]{2}"#, options: .regularExpression) != nil else { return [title] }
        let pieces = title.replacingOccurrences(of: #"(?<=\p{Han})[\s·-]*(?=[A-Za-z])|(?<=[A-Za-z])[\s·-]*(?=\p{Han})"#,
            with: "|", options: .regularExpression).split(separator: "|").map(String.init)
        guard pieces.count == 2, pieces.allSatisfy({ $0.count >= 2 }) else { return [title] }
        return [title] + pieces
    }

    private static let queryBracketRegex = try? NSRegularExpression(pattern: #"\[[^\]]*\]|\([^\)]*\)|【[^】]*】|\{[^\}]*\}"#)
    private static let queryCutoffRegex = try? NSRegularExpression(pattern: #"(?i)(?:(?:^|[\s._-])(?:S\d{1,2}E\d{1,4}|S\d{1,2}|Season[ ._-]*\d{1,2}|第\s*\d+\s*[集话話季]|EP?\d{1,4}|4320p|2160p|1080[pi]|720p|480p|4k|uhd|web[ .-]?dl|webrip|blu[ .-]?ray|bdrip|remux|(?:8|10|12)bit|av1|dts[ .-]?hd|ddp\d*|hdr10\+?|hdr|dovi|dv|hevc|x265|h\.?265|x264|h\.?264|imax|atmos|truehd|dts|aac|flac|multi|director'?s[ ._-]*cut|extended[ ._-]*(?:cut|edition)|theatrical[ ._-]*(?:cut|edition)|final[ ._-]*cut|ultimate[ ._-]*(?:edition|cut)|special[ ._-]*edition|unrated|uncut|remastered|open[ ._-]*matte|cd\d{1,2}|disc[ ._-]?\d{1,2}|disk[ ._-]?\d{1,2})\b.*|(?:导演剪辑版|导剪版|加长版|院线版|公映版|终极剪辑版|终极版|未删减版|未分级版|黑白版|重制版).*)"#)
    private static let queryReleaseYearRegex = try? NSRegularExpression(pattern: #"(?:^|[\s._-])((?:19|20)\d{2})(?=$|[\s._-])"#)

    private static func toSimplifiedChinese(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    private static let knownMediaExtensions: Set<String> = VFSMimeType.videoExtensions.union([
        "srt", "ass", "ssa", "vtt", "sub", "idx", "sup", "smi", "sami", "nfo", "iso", "bdmv", "mpls"
    ])

    /// 仅当末尾扩展名属于已知媒体/字幕扩展名时才剥离，防止无扩展名的 Emby/Jellyfin/Plex 片名（如 `Dr. Strangelove (1964)`、`Mr. Nobody (2009)`）被 `deletingPathExtension` 误截断。
    public static func strippingKnownMediaExtension(_ filename: String) -> String {
        let lastComponent = (filename as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension.lowercased()
        if !ext.isEmpty && knownMediaExtensions.contains(ext) {
            return (lastComponent as NSString).deletingPathExtension
        }
        return lastComponent
    }

    public static func extractSearchQuery(from filename: String) -> SearchQuery {
        if let arc = VideoFilenameMetadataParser.storyEpisode(filename) {
            return extractSearchQuery(from: arc.title + ".S01E01.mkv")
        }
        let stem = strippingKnownMediaExtension(filename)
        let parsed = VideoFilenameMetadataParser.parse(filename: filename)
        let hasBracketEpisode = VideoFilenameMetadataParser.extractSeasonEpisode(from: stem) != nil
        let isTV = hasBracketEpisode || normalizedSeasonName(stem).range(
            of: #"(?i)(?:S\d{1,2}E\d{1,4}|第\s*\d+\s*[集话話季]|(?:^|[\s._-])EP?\d{1,4}\b|\bSeason\s*\d{1,2}\b|(?:^|[\s._-])S\d{1,2}(?:$|[\s._-]))"#,
            options: .regularExpression
        ) != nil

        var working = normalizedSeasonName(stem)
            .replacingOccurrences(of: #"(?i)(?<=\p{Han})(?=第\d+季|S\d{1,2}(?:E|$))"#, with: " ", options: .regularExpression)
        // 去掉中括号字幕组标签如 [Sailor字幕组] [97FEC6C9]
        if let bracketRegex = queryBracketRegex {
            let range = NSRange(working.startIndex..., in: working)
            working = bracketRegex.stringByReplacingMatches(in: working, range: range, withTemplate: " ")
        }
        // 在季集编号或常见压制规格词处截断
        if let cutoffRegex = queryCutoffRegex {
            let range = NSRange(working.startIndex..., in: working)
            working = cutoffRegex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
        }
        // 仅在最后一个合理发行年份且前面存在非空片名时截断，保护《Blade Runner 2049》《1917》《2001: A Space Odyssey》《Wonder Woman 1984》等含年份片名。
        if let yearRegex = queryReleaseYearRegex {
            let ns = working as NSString
            let matches = yearRegex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            let maxReleaseYear = Calendar.current.component(.year, from: Date()) + 2
            if let cutMatch = matches.last(where: { m in
                guard m.numberOfRanges >= 2, m.range.location > 0 else { return false }
                let yr = Int(ns.substring(with: m.range(at: 1))) ?? 0
                guard yr >= 1900 && yr <= maxReleaseYear else { return false }
                let prefix = ns.substring(to: m.range.location)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._-")))
                return !prefix.isEmpty
            }) {
                working = ns.substring(to: cutMatch.range.location)
            }
        }

        let cleaned = working
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—")))

        // A bracketed title can be the only usable text after release tags.
        let allBracketParts = stem.components(separatedBy: CharacterSet(charactersIn: "[]【】"))
            .map { $0.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 若存在方括号集号（如 [01]、[082]、[592(372)]、[277-278(57-58)]），其后的方括号通常是单集副标题或版本标签，绝不能当片名。
        let episodeBracketIndex = allBracketParts.firstIndex { token in
            guard token.range(of: #"^\d{1,4}(?:-\d{1,4})?(?:\(\d{1,4}(?:-\d{1,4})?\))?$"#, options: .regularExpression) != nil else {
                return false
            }
            if let num = Int(token), (1900...2099).contains(num) { return false }
            return true
        }
        let bracketParts: [String] = {
            if let idx = episodeBracketIndex, idx > 0 {
                return Array(allBracketParts.prefix(idx))
            }
            return allBracketParts
        }()
        let englishCandidates = bracketParts.filter { text in
            text.range(of: #"[A-Za-z]"#, options: .regularExpression) != nil &&
            text.range(of: #"(?i)^(?:[0-9A-F]{8}|chs|cht|jpn|eng|gb|big5|x264|x265|hevc|avc|aac|ac3|flac|dvdrip|bdrip|webrip|web-dl|1080p|720p|2160p|vfr|v\d+|final\d*|fixed|\d+x\d+)(?:[\s_-].*)?$"#, options: .regularExpression) == nil &&
            text.range(of: #"(?i)sub|rip|x264|x265|hevc|aac|flac|ac3|chs|cht|jpn|fansub|raws|team|group"#, options: .regularExpression) == nil
        }
        let preferredEnglish: String? = {
            guard englishCandidates.count > 1 else { return englishCandidates.first }
            return englishCandidates.first(where: { $0.contains(" ") }) ?? englishCandidates.last
        }()
        let bracketTitle = bracketParts.first { text in
            text.range(of: #"\p{Han}"#, options: .regularExpression) != nil &&
            text.range(of: #"字幕|压制|双语|中字|简繁|国配|高清"#, options: .regularExpression) == nil
        } ?? preferredEnglish
        let finalTitle = cleaned.isEmpty ? bracketTitle ?? parsed.cleanTitle : cleaned
        return SearchQuery(title: finalTitle, year: parsed.year, isTV: isTV)
    }

    public static func cacheKey(for query: SearchQuery) -> String {
        let raw = "\(query.title.lowercased())|\(query.year ?? "")|\(query.isTV ? "tv" : "movie")"
        return fastSHA256Hex(raw, prefixBytes: 16)
    }

    // MARK: - Disk Persistence

    private func entryDirectory(for key: String) -> URL {
        let base = key.hasPrefix("手动填写-") ? cacheDirectory.appendingPathExtension("custom") : cacheDirectory
        return base.appendingPathComponent(key, isDirectory: true)
    }

    private func loadFromDisk(cacheKey: String) -> VideoEntryDetailMetadata? {
        let dir = entryDirectory(for: cacheKey)
        let metaURL = dir.appendingPathComponent("meta.json")
        guard let metaData = try? Data(contentsOf: metaURL),
              let record = try? JSONDecoder().decode(CachedTMDBRecord.self, from: metaData) else {
            return nil
        }
        let backdropData = try? Data(contentsOf: dir.appendingPathComponent("backdrop.jpg"))
        let posterData = try? Data(contentsOf: dir.appendingPathComponent("poster.jpg"))
        let logoData = try? Data(contentsOf: dir.appendingPathComponent("logo.png"))

        let cast = record.cast.map {
            VideoCastMember(
                name: $0.name,
                role: $0.role,
                kind: VideoCastMember.Kind(rawValue: $0.kind) ?? .actor, profilePath: $0.profilePath
            )
        }

        let recordShowIdentity = record.tmdbId > 0
            ? "tmdb-tv-\(record.tmdbId)"
            : (record.imdbId.map { "cinemeta-series-\($0)" } ?? cacheKey)
        let episodes = (record.episodes ?? []).map {
            VideoEpisodeMetadata(
                season: $0.season,
                episode: $0.episode,
                title: $0.title,
                overview: $0.overview,
                airDate: $0.airDate,
                runtimeText: $0.runtimeText,
                stillURLString: $0.stillURLString,
                showIdentity: recordShowIdentity
            )
        }

        return VideoEntryDetailMetadata(
            displayTitle: record.displayTitle, originalTitle: record.originalTitle,
            year: record.year,
            runtimeText: record.runtimeText,
            contentRating: record.contentRating,
            rating: record.rating,
            genres: record.genres,
            overview: record.overview,
            cast: cast,
            backdropData: backdropData,
            logoData: logoData,
            posterData: posterData,
            episodes: episodes,
            mediaType: record.mediaType
        )
    }

    private func saveToDisk(cacheKey: String, record: CachedTMDBRecord, backdrop: Data?, poster: Data?, logo: Data? = nil, seedChinese: Bool = false) {
        let dir = entryDirectory(for: cacheKey)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(record) {
            try? encoded.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
        summaryCache[cacheKey] = GalleryRecordSummary(
            tmdbId: record.tmdbId,
            mediaType: record.mediaType,
            displayTitle: record.displayTitle,
            year: record.year,
            rating: record.rating,
            contentRating: record.contentRating,
            genres: record.genres,
            cast: record.cast.map { .init(name: $0.name) },
            cachedAt: record.cachedAt,
            imdbId: record.imdbId,
            originalTitle: record.originalTitle,
            collectionId: record.collectionId,
            collectionName: record.collectionName
        )
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
        if let backdrop, !backdrop.isEmpty {
            try? backdrop.write(to: dir.appendingPathComponent("backdrop.jpg"), options: .atomic)
        }
        if let poster, !poster.isEmpty {
            try? poster.write(to: dir.appendingPathComponent("poster.jpg"), options: .atomic)
        }
        if let logo, !logo.isEmpty {
            try? logo.write(to: dir.appendingPathComponent("logo.png"), options: .atomic)
        }
        // Only seed the zh-CN localized variant when explicitly flagged by a real TMDB zh-CN fetch.
        if seedChinese && record.tmdbId > 0 {
            let zhJSON = variant(record, dir, "zh-CN", "json")
            if !FileManager.default.fileExists(atPath: zhJSON.path), !record.displayTitle.isEmpty {
                let hasChinese = record.displayTitle.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                let isUntranslatedFallback = !hasChinese && record.originalTitle != nil && record.displayTitle == record.originalTitle
                if !isUntranslatedFallback {
                    let copy = LocalText(title: record.displayTitle, overview: record.overview, language: nil, genres: record.genres)
                    do {
                        try JSONEncoder().encode(copy).write(to: zhJSON, options: .atomic)
                    } catch {
                        NSLog("[Orbiray.Metadata] seed_write_failed kind=text id=%ld", record.tmdbId)
                    }
                }
            }
            if let poster, !poster.isEmpty {
                let zhPoster = variant(record, dir, "zh-CN", "jpg")
                if !FileManager.default.fileExists(atPath: zhPoster.path) {
                    do {
                        try poster.write(to: zhPoster, options: .atomic)
                    } catch {
                        NSLog("[Orbiray.Metadata] seed_write_failed kind=art id=%ld", record.tmdbId)
                    }
                }
            }
        }
    }

    // MARK: - Zero-Config Public Catalog Fallback (Cinemeta / Metahub)

    private func fetchAndCacheFromPublicCatalog(
        query: SearchQuery,
        cacheKey: String
    ) async -> VideoEntryDetailMetadata? {
        let primaryType = query.isTV ? "series" : "movie"

        var match: (id: String, type: String)?
        for title in Self.titleVariants(query.title) {
            match = await searchPublicCatalog(title: title, year: query.year, type: primaryType)
            if match != nil { break }
        }
        if match == nil, query.isTV, query.year != nil {
            match = await searchPublicCatalog(title: query.title, year: nil, type: "series")
        }
        guard let found = match else { return nil }
        return await fetchAndSavePublicCatalogDetail(
            id: found.id,
            type: found.type,
            fallbackTitle: query.title,
            fallbackYear: query.year,
            cacheKey: cacheKey
        )
    }

    private func fetchAndSavePublicCatalogDetail(
        id: String,
        type: String,
        fallbackTitle: String,
        fallbackYear: String?,
        cacheKey: String
    ) async -> VideoEntryDetailMetadata? {
        guard let detailURL = URL(string: "https://v3-cinemeta.strem.io/meta/\(type)/\(id).json") else {
            return nil
        }
        var req = URLRequest(url: detailURL)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }

        struct MetaEnvelope: Decodable {
            struct VideoItem: Decodable {
                let season: Int?
                let episode: Int?
                let number: Int?
                let name: String?
                let title: String?
                let overview: String?
                let thumbnail: String?
                let released: String?
            }
            struct Meta: Decodable {
                let name: String?
                let year: String?
                let releaseInfo: String?
                let runtime: String?
                let imdbRating: String?
                let description: String?
                let genre: [String]?
                let cast: [String]?
                let director: [String]?
                let writer: [String]?
                let poster: String?
                let background: String?
                let logo: String?
                let moviedb_id: Int?
                let videos: [VideoItem]?
            }
            let meta: Meta?
        }

        guard let meta = (try? JSONDecoder().decode(MetaEnvelope.self, from: data))?.meta else {
            return nil
        }

        let posterURLString = meta.poster?.replacingOccurrences(of: "/poster/small/", with: "/poster/medium/")
        async let bdData = downloadRawImage(urlString: meta.background)
        async let psData = downloadRawImage(urlString: posterURLString)
        async let lgData = downloadRawImage(urlString: meta.logo)
        let (bd, ps, lg) = await (bdData, psData, lgData)

        let displayTitle = meta.name?.isEmpty == false ? meta.name! : fallbackTitle
        let rawYear = meta.year ?? meta.releaseInfo
        let year = rawYear.flatMap { str -> String? in
            let digits = str.prefix(4)
            return digits.count == 4 ? String(digits) : nil
        } ?? fallbackYear

        let runtimeText: String? = meta.runtime.flatMap { raw in
            let digits = raw.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            guard let mins = Int(digits), mins > 0 else { return raw }
            let h = mins / 60
            let rem = mins % 60
            return h > 0 ? "\(h)小时\(rem)分钟" : "\(rem)分钟"
        }

        var castList: [VideoCastMember] = []
        for actor in (meta.cast ?? []).prefix(15) {
            castList.append(VideoCastMember(name: actor, role: "演员", kind: .actor))
        }
        for dir in (meta.director ?? []).prefix(3) {
            castList.append(VideoCastMember(name: dir, role: "导演", kind: .director))
        }
        for wr in (meta.writer ?? []).prefix(3) {
            castList.append(VideoCastMember(name: wr, role: "编剧", kind: .writer))
        }

        let cinemetaIdentity = meta.moviedb_id.map { "tmdb-tv-\($0)" } ?? "cinemeta-series-\(id)"
        let episodeList: [VideoEpisodeMetadata] = (meta.videos ?? []).compactMap { v -> VideoEpisodeMetadata? in
            let s = v.season ?? 1
            let e = v.episode ?? v.number ?? 0
            guard s >= 0, e > 0 else { return nil }
            let rawTitle = (v.name?.isEmpty == false ? v.name : nil) ?? (v.title?.isEmpty == false ? v.title : nil) ?? "第 \(e) 集"
            return VideoEpisodeMetadata(
                season: s,
                episode: e,
                title: rawTitle,
                overview: v.overview?.isEmpty == true ? nil : v.overview,
                airDate: v.released,
                runtimeText: nil,
                stillURLString: v.thumbnail,
                showIdentity: cinemetaIdentity
            )
        }

        var record = CachedTMDBRecord(
            tmdbId: meta.moviedb_id ?? 0,
            mediaType: type,
            displayTitle: displayTitle,
            year: year,
            runtimeText: runtimeText,
            contentRating: nil,
            rating: meta.imdbRating,
            genres: Array((meta.genre ?? []).prefix(4)),
            overview: meta.description,
            cast: castList.map { .init(profilePath: $0.profilePath, name: $0.name, role: $0.role, kind: $0.kind.rawValue) },
            episodes: episodeList.map {
                .init(
                    season: $0.season,
                    episode: $0.episode,
                    title: $0.title,
                    overview: $0.overview,
                    airDate: $0.airDate,
                    runtimeText: $0.runtimeText,
                    stillURLString: $0.stillURLString
                )
            },
            cachedAt: Date()
        )
        if id.hasPrefix("tt") { record.imdbId = id }
        saveToDisk(cacheKey: cacheKey, record: record, backdrop: bd, poster: ps, logo: lg)
        if record.tmdbId > 0 { enqueueTranslation(cacheKey) }

        return VideoEntryDetailMetadata(
            displayTitle: displayTitle,
            year: year,
            runtimeText: runtimeText,
            contentRating: nil,
            rating: meta.imdbRating,
            genres: Array((meta.genre ?? []).prefix(4)),
            overview: meta.description,
            cast: castList,
            backdropData: bd,
            logoData: lg,
            posterData: ps,
            episodes: episodeList,
            mediaType: record.mediaType
        )
    }

    private func searchPublicCatalogCandidates(keyword: String, type: String) async -> [MetadataSearchCandidate] {
        guard let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://v3-cinemeta.strem.io/catalog/\(type)/top/search=\(encoded).json") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let data = await searchData(req) else {
            return []
        }

        struct CatalogResp: Decodable {
            struct Item: Decodable {
                let id: String
                let name: String
                let releaseInfo: String?
                let poster: String?
                let description: String?
            }
            let metas: [Item]?
        }
        guard let items = (try? JSONDecoder().decode(CatalogResp.self, from: data))?.metas else {
            return []
        }
        return items.prefix(10).map { item in
            MetadataSearchCandidate(
                provider: .cinemeta,
                remoteId: item.id,
                mediaType: type,
                title: item.name,
                year: item.releaseInfo.map { String($0.prefix(4)) },
                overview: item.description,
                posterURLString: item.poster
            )
        }
    }

    private func searchTMDBCandidates(keyword: String, type: String, apiKey: String) async -> [MetadataSearchCandidate] {
        let items = [
            URLQueryItem(name: "query", value: keyword),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "include_adult", value: "false")
        ]
        guard let req = buildRequest(path: "search/\(type)", queryItems: items, apiKey: apiKey),
              let data = await searchData(req) else {
            return []
        }
        struct SearchResp: Decodable {
            struct Item: Decodable {
                let id: Int
                let title: String?
                let name: String?
                let release_date: String?
                let first_air_date: String?
                let overview: String?
                let poster_path: String?
            }
            let results: [Item]
        }
        guard let decoded = try? JSONDecoder().decode(SearchResp.self, from: data) else { return [] }
        return decoded.results.prefix(10).map { item in
            let date = item.release_date ?? item.first_air_date
            let year = date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }
            let posterURL = item.poster_path.map { "https://image.tmdb.org/t/p/w185\($0)" }
            return MetadataSearchCandidate(
                provider: .tmdb,
                remoteId: String(item.id),
                mediaType: type,
                title: item.title ?? item.name ?? keyword,
                year: year,
                overview: item.overview,
                posterURLString: posterURL
            )
        }
    }

    /// 规范化标题并按「精确匹配 + 年份一致 + 续集编号一致」打分，避免第一部误命中最新续集（如《银河护卫队》命中 Vol. 3）。
    public static func matchScore(
        queryTitle: String,
        queryYear: String?,
        candidateTitle: String,
        candidateYear: String?
    ) -> Int {
        func normalize(_ s: String) -> String {
            s.lowercased()
                .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func extractSequelNumber(_ normalized: String) -> Int? {
            let patterns = [
                #"\bvol(?:ume)?\s*(\d+)\b"#,
                #"\bpart\s*(\d+)\b"#,
                #"\s(\d+)$"#
            ]
            for p in patterns {
                if let regex = try? NSRegularExpression(pattern: p),
                   let m = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
                   m.numberOfRanges >= 2,
                   let r = Range(m.range(at: 1), in: normalized),
                   let num = Int(normalized[r]),
                   num >= 2, num <= 20 {
                    return num
                }
            }
            return nil
        }

        let qNorm = normalize(queryTitle)
        let cNorm = normalize(candidateTitle)
        var score = 0

        if !qNorm.isEmpty && qNorm == cNorm {
            score += 120
        } else if !qNorm.isEmpty && (cNorm.hasPrefix(qNorm) || qNorm.hasPrefix(cNorm)) {
            let lenDiff = abs(cNorm.count - qNorm.count)
            score += max(10, 50 - lenDiff)
        }

        let qSeq = extractSequelNumber(qNorm)
        let cSeq = extractSequelNumber(cNorm)
        if qSeq == cSeq {
            score += (qSeq != nil ? 60 : 25)
        } else {
            // 查询不含续集号却命中 Vol. 2 / Vol. 3，或续集号不一致，强惩罚
            score -= 80
        }

        if let qy = queryYear.flatMap({ Int($0.prefix(4)) }),
           let cy = candidateYear.flatMap({ Int($0.prefix(4)) }) {
            let diff = abs(qy - cy)
            if diff == 0 {
                score += 100
            } else if diff == 1 {
                score += 20
            } else {
                score -= 70
            }
        }
        return score
    }

    private func searchPublicCatalog(title: String, year: String?, type: String) async -> (id: String, type: String)? {
        guard let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://v3-cinemeta.strem.io/catalog/\(type)/top/search=\(encoded).json") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }

        struct CatalogResp: Decodable {
            struct Item: Decodable {
                let id: String
                let name: String?
                let releaseInfo: String?
            }
            let metas: [Item]?
        }
        guard let items = (try? JSONDecoder().decode(CatalogResp.self, from: data))?.metas,
              !items.isEmpty else {
            return nil
        }

        let ranked = items.prefix(15).enumerated().max { lhs, rhs in
            let lScore = Self.matchScore(
                queryTitle: title,
                queryYear: year,
                candidateTitle: lhs.element.name ?? "",
                candidateYear: lhs.element.releaseInfo
            )
            let rScore = Self.matchScore(
                queryTitle: title,
                queryYear: year,
                candidateTitle: rhs.element.name ?? "",
                candidateYear: rhs.element.releaseInfo
            )
            if lScore != rScore { return lScore < rScore }
            return lhs.offset > rhs.offset
        }
        guard let best = ranked?.element, let name = best.name,
              Self.matchScore(queryTitle: title, queryYear: nil, candidateTitle: name, candidateYear: nil) >= 60,
              Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: name, candidateYear: best.releaseInfo) >= 60
        else { return nil }
        return (best.id, type)
    }

    private func downloadRawImage(urlString: String?) async -> Data? {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= 8 * 1024 * 1024 else {
            return nil
        }
        return data
    }

    // MARK: - TMDB HTTP API

    private func fetchAndCacheFromTMDB(
        query: SearchQuery,
        seasonNumber: Int,
        cacheKey: String,
        apiKey: String
    ) async -> VideoEntryDetailMetadata? {
        let primaryType = query.isTV ? "tv" : "movie"
        var found: (id: Int, mediaType: String, score: Int)?
        let titles = Self.titleVariants(query.title)
        for title in titles {
            let hit = await searchTMDB(title: title, year: query.year, type: primaryType, apiKey: apiKey)
            if let hit, hit.score > (found?.score ?? Int.min) { found = hit }
            if let found, found.score >= (query.year == nil ? 140 : 220) { break }
        }
        if query.year != nil, (found?.score ?? 0) < 140 {
            for title in titles {
                if let hit = await searchTMDB(title: title, year: nil, type: primaryType, apiKey: apiKey),
                   hit.score > (found?.score ?? Int.min) { found = hit }
                if (found?.score ?? 0) >= 140 { break }
            }
        }
        guard let match = found else {
            return nil
        }
        return await fetchAndSaveTMDBDetail(
            id: match.id,
            mediaType: match.mediaType,
            seasonNumber: seasonNumber,
            cacheKey: cacheKey,
            apiKey: apiKey
        )
    }

    private func fetchAndSaveTMDBDetail(
        id: Int,
        mediaType: String,
        seasonNumber: Int = 1,
        cacheKey: String,
        apiKey: String
    ) async -> VideoEntryDetailMetadata? {
        guard let detail = await fetchTMDBDetail(id: id, mediaType: mediaType, apiKey: apiKey) else {
            return nil
        }

        async let backdropData = downloadTMDBImage(path: detail.backdropPath, size: "w1280")
        async let posterData = downloadTMDBImage(path: detail.posterPath, size: "w500")
        async let tvEpisodes: [VideoEpisodeMetadata] = (mediaType == "tv")
            ? fetchTMDBSeasonEpisodes(tvId: id, seasonNumber: max(0, seasonNumber), apiKey: apiKey)
            : []
        let (bd, ps, episodes) = await (backdropData, posterData, tvEpisodes)

        var record = CachedTMDBRecord(
            tmdbId: id,
            mediaType: mediaType,
            displayTitle: detail.displayTitle,
            year: detail.year,
            runtimeText: detail.runtimeText,
            contentRating: detail.contentRating,
            rating: detail.rating,
            genres: detail.genres,
            overview: detail.overview,
            cast: detail.cast.map { .init(profilePath: $0.profilePath, name: $0.name, role: $0.role, kind: $0.kind.rawValue) },
            episodes: episodes.map {
                .init(
                    season: $0.season,
                    episode: $0.episode,
                    title: $0.title,
                    overview: $0.overview,
                    airDate: $0.airDate,
                    runtimeText: $0.runtimeText,
                    stillURLString: $0.stillURLString
                )
            },
            cachedAt: Date()
        )
        record.originalTitle = detail.originalTitle
        record.collectionId = detail.collectionId
        record.collectionName = detail.collectionName
        saveToDisk(cacheKey: cacheKey, record: record, backdrop: bd, poster: ps, seedChinese: true)
        enqueueTranslation(cacheKey)

        return VideoEntryDetailMetadata(
            displayTitle: detail.displayTitle, originalTitle: detail.originalTitle,
            year: detail.year,
            runtimeText: detail.runtimeText,
            contentRating: detail.contentRating,
            rating: detail.rating,
            genres: detail.genres,
            overview: detail.overview,
            cast: detail.cast,
            backdropData: bd,
            logoData: nil,
            posterData: ps,
            episodes: episodes,
            mediaType: record.mediaType
        )
    }

    private func fetchTMDBSeasonEpisodes(tvId: Int, seasonNumber: Int, apiKey: String) async -> [VideoEpisodeMetadata] {
        let items = [URLQueryItem(name: "language", value: "zh-CN")]
        guard let req = buildRequest(path: "tv/\(tvId)/season/\(seasonNumber)", queryItems: items, apiKey: apiKey),
              let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return []
        }

        struct SeasonResp: Decodable {
            struct Ep: Decodable {
                let season_number: Int?
                let episode_number: Int?
                let name: String?
                let overview: String?
                let air_date: String?
                let runtime: Int?
                let still_path: String?
            }
            let episodes: [Ep]?
        }
        guard let eps = (try? JSONDecoder().decode(SeasonResp.self, from: data))?.episodes else {
            return []
        }
        if seasonResponses.count >= 12 { seasonResponses.removeAll() }
        seasonResponses["\(tvId)/\(seasonNumber)"] = data
        return eps.compactMap { ep in
            guard let epNum = ep.episode_number, epNum > 0 else { return nil }
            let rt: String? = ep.runtime.flatMap { m in
                guard m > 0 else { return nil }
                let h = m / 60
                let rem = m % 60
                return h > 0 ? "\(h)小时\(rem)分钟" : "\(rem)分钟"
            }
            let stillURL = ep.still_path.map { "https://image.tmdb.org/t/p/w500\($0)" }
            return VideoEpisodeMetadata(
                season: ep.season_number ?? seasonNumber,
                episode: epNum,
                title: (ep.name?.isEmpty == false ? ep.name! : "第 \(epNum) 集"),
                overview: ep.overview?.isEmpty == true ? nil : ep.overview,
                airDate: ep.air_date,
                runtimeText: rt,
                stillURLString: stillURL,
                showIdentity: "tmdb-tv-\(tvId)"
            )
        }
    }

    private func buildRequest(path: String, queryItems: [URLQueryItem], apiKey: String) -> URLRequest? {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/\(path)")
        var items = queryItems
        let isBearerToken = apiKey.contains(".") || apiKey.count > 40
        if !isBearerToken {
            items.append(URLQueryItem(name: "api_key", value: apiKey))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if isBearerToken {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func searchTMDB(title: String, year: String?, type: String, apiKey: String) async -> (id: Int, mediaType: String, score: Int)? {
        var items = [
            URLQueryItem(name: "query", value: title),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "include_adult", value: "false")
        ]
        if let year, !year.isEmpty {
            items.append(URLQueryItem(name: type == "tv" ? "first_air_date_year" : "year", value: year))
        }
        guard let req = buildRequest(path: "search/\(type)", queryItems: items, apiKey: apiKey),
              let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }

        struct SearchResp: Decodable {
            struct Item: Decodable {
                let id: Int
                let title: String?
                let name: String?
                let original_title: String?
                let original_name: String?
                let release_date: String?
                let first_air_date: String?
            }
            let results: [Item]
        }
        guard let results = (try? JSONDecoder().decode(SearchResp.self, from: data))?.results,
              !results.isEmpty else {
            return nil
        }
        let ranked = results.prefix(10).enumerated().max { lhs, rhs in
            let lDate = lhs.element.release_date ?? lhs.element.first_air_date
            let rDate = rhs.element.release_date ?? rhs.element.first_air_date
            let lScore = max(
                Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: lhs.element.title ?? lhs.element.name ?? "", candidateYear: lDate),
                Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: lhs.element.original_title ?? lhs.element.original_name ?? "", candidateYear: lDate)
            )
            let rScore = max(
                Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: rhs.element.title ?? rhs.element.name ?? "", candidateYear: rDate),
                Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: rhs.element.original_title ?? rhs.element.original_name ?? "", candidateYear: rDate)
            )
            if lScore != rScore { return lScore < rScore }
            return lhs.offset > rhs.offset
        }
        guard let best = ranked?.element else { return nil }
        let score = [best.title ?? best.name, best.original_title ?? best.original_name].compactMap { $0 }
            .map { Self.matchScore(queryTitle: title, queryYear: year, candidateTitle: $0,
                                  candidateYear: best.release_date ?? best.first_air_date) }.max() ?? 0
        guard score >= 0 else { return nil }
        return (best.id, type, score)
    }

    private struct FetchedDetail {
        let originalTitle: String?
        let displayTitle: String
        let year: String?
        let runtimeText: String?
        let contentRating: String?
        let rating: String?
        let genres: [String]
        let overview: String?
        let cast: [VideoCastMember]
        let backdropPath: String?
        let posterPath: String?
        let collectionId: Int?
        let collectionName: String?
    }

    private func fetchTMDBDetail(id: Int, mediaType: String, apiKey: String) async -> FetchedDetail? {
        let append = mediaType == "tv" ? "credits,content_ratings" : "credits,release_dates"
        let items = [
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "append_to_response", value: append)
        ]
        guard let req = buildRequest(path: "\(mediaType)/\(id)", queryItems: items, apiKey: apiKey),
              let data = await searchData(req) else {
            return nil
        }

        struct DetailResp: Decodable {
            struct Genre: Decodable { let name: String }
            struct CastItem: Decodable { let profile_path: String?; let name: String; let character: String? }
            struct CrewItem: Decodable { let profile_path: String?; let name: String; let job: String? }
            struct Credits: Decodable { let cast: [CastItem]?; let crew: [CrewItem]? }
            struct ReleaseDateEntry: Decodable { let certification: String? }
            struct ReleaseDatesCountry: Decodable {
                let iso_3166_1: String?
                let release_dates: [ReleaseDateEntry]?
            }
            struct ReleaseDatesWrap: Decodable { let results: [ReleaseDatesCountry]? }
            struct ContentRatingItem: Decodable { let iso_3166_1: String?; let rating: String? }
            struct ContentRatingsWrap: Decodable { let results: [ContentRatingItem]? }
            struct BelongsToCollection: Decodable { let id: Int; let name: String? }

            let original_title: String?
            let original_name: String?
            let title: String?
            let name: String?
            let overview: String?
            let release_date: String?
            let first_air_date: String?
            let runtime: Int?
            let episode_run_time: [Int]?
            let vote_average: Double?
            let genres: [Genre]?
            let backdrop_path: String?
            let poster_path: String?
            let credits: Credits?
            let release_dates: ReleaseDatesWrap?
            let content_ratings: ContentRatingsWrap?
            let belongs_to_collection: BelongsToCollection?
        }

        guard let decoded = try? JSONDecoder().decode(DetailResp.self, from: data) else {
            return nil
        }

        let displayTitle = decoded.title ?? decoded.name ?? "未知影片"
        let dateStr = decoded.release_date ?? decoded.first_air_date
        let year = dateStr.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }
        let mins = decoded.runtime ?? decoded.episode_run_time?.first
        let runtimeText: String? = mins.flatMap { m in
            guard m > 0 else { return nil }
            let h = m / 60
            let rem = m % 60
            return h > 0 ? "\(h)小时\(rem)分钟" : "\(rem)分钟"
        }
        let rating = decoded.vote_average.flatMap { $0 > 0 ? String(format: "%.1f", $0) : nil }
        let genres = (decoded.genres ?? []).map(\.name)

        var cert: String?
        if let countries = decoded.release_dates?.results {
            let us = countries.first { $0.iso_3166_1 == "US" } ?? countries.first
            cert = us?.release_dates?.compactMap(\.certification).first { !$0.isEmpty }
        } else if let ratings = decoded.content_ratings?.results {
            let us = ratings.first { $0.iso_3166_1 == "US" } ?? ratings.first
            cert = us?.rating.flatMap { $0.isEmpty ? nil : $0 }
        }

        var castList: [VideoCastMember] = []
        var seenCastIndex: [String: Int] = [:]
        func appendUniqueCast(_ member: VideoCastMember) {
            if let idx = seenCastIndex[member.id] {
                if castList[idx].profilePath == nil, member.profilePath != nil {
                    castList[idx] = member
                }
                return
            }
            seenCastIndex[member.id] = castList.count
            castList.append(member)
        }
        for actor in (decoded.credits?.cast ?? []).prefix(15) {
            appendUniqueCast(VideoCastMember(name: actor.name, role: actor.character ?? "演员", kind: .actor, profilePath: actor.profile_path))
        }
        for crew in (decoded.credits?.crew ?? []) {
            let job = crew.job?.lowercased() ?? ""
            if job == "director" {
                appendUniqueCast(VideoCastMember(name: crew.name, role: "导演", kind: .director, profilePath: crew.profile_path))
            } else if job == "writer" || job == "screenplay" {
                appendUniqueCast(VideoCastMember(name: crew.name, role: "编剧", kind: .writer, profilePath: crew.profile_path))
            }
        }

        return FetchedDetail(
            originalTitle: decoded.original_title ?? decoded.original_name,
            displayTitle: displayTitle,
            year: year,
            runtimeText: runtimeText,
            contentRating: cert,
            rating: rating,
            genres: Array(genres.prefix(4)),
            overview: decoded.overview?.isEmpty == true ? nil : decoded.overview,
            cast: castList,
            backdropPath: decoded.backdrop_path,
            posterPath: decoded.poster_path,
            collectionId: decoded.belongs_to_collection?.id,
            collectionName: decoded.belongs_to_collection?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func downloadTMDBImage(path: String?, size: String) async -> Data? {
        guard let path, !path.isEmpty,
              let url = URL(string: "https://image.tmdb.org/t/p/\(size)\(path)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= 8 * 1024 * 1024 else {
            return nil
        }
        return data
    }
}

extension TMDBMetadataCacheService {
    private var galleryURL: URL { cacheDirectory.appendingPathComponent("gallery.json") }
    private var gallerySnapshotURL: URL { cacheDirectory.appendingPathComponent("gallery-snapshot.json") }

    private struct FileStamp: Codable, Equatable, Sendable {
        let size: UInt64
        let modifiedSeconds: TimeInterval
    }

    private struct GallerySnapshotSignature: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let sourceKeys: [String]
        let metadataLang: String
        let artworkLang: String
        let galleryStamp: FileStamp
        let matchesStamp: FileStamp?
    }

    private struct SnapshotSeasonInfo: Codable, Sendable {
        let season: Int
        let posterRelPath: String?
        let year: String?
    }

    private struct SnapshotTitle: Codable, Sendable {
        let id: String
        let sourceKey: String
        let title: String
        let originalTitle: String?
        let year: String?
        let genres: [String]
        let posterRelPath: String?
        let backdropRelPath: String?
        let added: Date
        let seasons: [Int: [VFSEntry]]
        let seasonInfos: [Int: SnapshotSeasonInfo]
        let seasonLogicalCounts: [Int: Int]
        let rating: Double?
        let castNames: [String]?
        let collectionId: Int?
        let collectionName: String?
    }

    private struct GallerySnapshot: Codable, Sendable {
        let signature: GallerySnapshotSignature
        let titles: [SnapshotTitle]
    }

    private func fileStamp(for url: URL) -> FileStamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let mod = values.contentModificationDate else {
            return nil
        }
        return FileStamp(size: UInt64(max(0, size)), modifiedSeconds: mod.timeIntervalSince1970)
    }

    private func invalidateGallerySnapshot() {
        cachedGalleryMemory = nil
        try? FileManager.default.removeItem(at: gallerySnapshotURL)
    }

    private func relativeCachePath(for url: URL?) -> String? {
        guard let url else { return nil }
        let base = cacheDirectory.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let full = url.standardizedFileURL.path
        if full.hasPrefix(prefix) {
            return String(full.dropFirst(prefix.count))
        }
        return nil
    }

    private func resolveCacheURL(for relPath: String?) -> URL? {
        guard let relPath, !relPath.isEmpty else { return nil }
        return cacheDirectory.appendingPathComponent(relPath)
    }

    private func loadPersistedGallerySnapshot(matching signature: GallerySnapshotSignature) -> [GalleryTitle]? {
        guard let data = try? Data(contentsOf: gallerySnapshotURL),
              let snapshot = try? JSONDecoder().decode(GallerySnapshot.self, from: data),
              snapshot.signature == signature else {
            return nil
        }
        let fm = FileManager.default
        var checkedPosters = 0
        var rebuilt: [GalleryTitle] = []
        rebuilt.reserveCapacity(snapshot.titles.count)
        for item in snapshot.titles {
            let poster = resolveCacheURL(for: item.posterRelPath)
            if let poster, checkedPosters < 3 {
                guard fm.fileExists(atPath: poster.path) else {
                    invalidateGallerySnapshot()
                    return nil
                }
                checkedPosters += 1
            }
            let backdrop = resolveCacheURL(for: item.backdropRelPath)
            var seasonInfos: [Int: GallerySeasonInfo] = Dictionary(minimumCapacity: item.seasonInfos.count)
            for (seasonNum, sInfo) in item.seasonInfos {
                seasonInfos[seasonNum] = GallerySeasonInfo(
                    season: sInfo.season,
                    poster: resolveCacheURL(for: sInfo.posterRelPath),
                    year: sInfo.year
                )
            }
            rebuilt.append(GalleryTitle(
                id: item.id,
                sourceKey: item.sourceKey,
                title: item.title,
                originalTitle: item.originalTitle,
                year: item.year,
                genres: item.genres,
                poster: poster,
                backdrop: backdrop,
                added: item.added,
                seasons: item.seasons,
                seasonInfos: seasonInfos,
                seasonLogicalCounts: item.seasonLogicalCounts,
                rating: item.rating,
                castNames: item.castNames ?? [],
                collectionId: item.collectionId,
                collectionName: item.collectionName
            ))
        }
        return rebuilt
    }

    private func savePersistedGallerySnapshot(_ titles: [GalleryTitle], signature: GallerySnapshotSignature) {
        let snapshotTitles: [SnapshotTitle] = titles.map { item in
            var seasonInfos: [Int: SnapshotSeasonInfo] = Dictionary(minimumCapacity: item.seasonInfos.count)
            for (seasonNum, sInfo) in item.seasonInfos {
                seasonInfos[seasonNum] = SnapshotSeasonInfo(
                    season: sInfo.season,
                    posterRelPath: relativeCachePath(for: sInfo.poster),
                    year: sInfo.year
                )
            }
            return SnapshotTitle(
                id: item.id,
                sourceKey: item.sourceKey,
                title: item.title,
                originalTitle: item.originalTitle,
                year: item.year,
                genres: item.genres,
                posterRelPath: relativeCachePath(for: item.poster),
                backdropRelPath: relativeCachePath(for: item.backdrop),
                added: item.added,
                seasons: item.seasons,
                seasonInfos: seasonInfos,
                seasonLogicalCounts: item.seasonLogicalCounts,
                rating: item.rating,
                castNames: item.castNames,
                collectionId: item.collectionId,
                collectionName: item.collectionName
            )
        }
        let snapshot = GallerySnapshot(signature: signature, titles: snapshotTitles)
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? encoded.write(to: gallerySnapshotURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: gallerySnapshotURL.path)
    }

    /// Merge only enumerated directories. This never connects to a share or initiates a scrape.
    public func rememberGallery(source: NetworkMediaSourceConfig, files: [VFSEntry], replacingDirectory: String? = nil, replacingSubtree: String? = nil, replaceAll: Bool = false, preservingFolders: [String] = []) throws {
        try Task.checkCancellation()
        guard !source.id.hasPrefix("ephemeral-") else { return }
        let key = GalleryTitle.key(source)
        let videos = files.filter { !$0.isDirectory && $0.isPlayableVideo && !$0.name.hasPrefix(".") }
        guard replaceAll || !videos.isEmpty || replacingDirectory != nil || replacingSubtree != nil else { return }
        var index = try galleryIndex()
        var links = index[key] ?? [:]
        let normalizedPreserved = preservingFolders.map {
            $0.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }.filter { !$0.isEmpty }
        if replaceAll {
            links = normalizedPreserved.isEmpty ? [:] : links.filter { path, _ in
                let norm = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return normalizedPreserved.contains { norm == $0 || norm.hasPrefix($0 + "/") }
            }
        }
        if let replacingSubtree {
            let root = replacingSubtree
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            links = links.filter { path, _ in
                let norm = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let inSubtree = root.isEmpty || norm == root || norm.hasPrefix(root + "/")
                guard inSubtree else { return true }
                // 保留读取失败的子目录，仅清理已成功重扫子树内已被删除的旧条目。
                return normalizedPreserved.contains { norm == $0 || norm.hasPrefix($0 + "/") }
            }
        }
        if let replacingDirectory {
            let parent = replacingDirectory
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            links = links.filter { Self.normalizedRelativeDirectory(of: $0.key) != parent }
        }
        for video in videos { links[video.relativePath] = video }
        if links == index[key] { return }
        index[key] = links
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: galleryURL, options: .atomic)
        cachedIndex = index
        parsedSources[key] = nil
        invalidateDirectoryConsistency()
        invalidateGallerySnapshot()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: galleryURL.path)
    }

    /// 清理不再属于当前有效源列表的旧路径索引（如修改了媒体源路径或删除了源），避免首页和搜索残留旧数据。
    /// 仅在原子写盘成功后才更新内存索引；若写盘失败则保留原状态并向上抛出，便于上层提示与重试。
    public func removeGallerySources(keeping validKeys: Set<String>) throws {
        var index = try galleryIndex()
        let staleKeys = index.keys.filter { !validKeys.contains($0) }
        guard !staleKeys.isEmpty else { return }
        for key in staleKeys {
            index.removeValue(forKey: key)
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(index)
        try encoded.write(to: galleryURL, options: .atomic)
        cachedIndex = index
        for key in staleKeys {
            parsedSources.removeValue(forKey: key)
            directoryConsistencyCache.removeValue(forKey: key)
        }
        invalidateGallerySnapshot()
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: galleryURL.path)
    }

    private func galleryIndex() throws -> [String: [String: VFSEntry]] {
        if let cachedIndex { return cachedIndex }
        guard FileManager.default.fileExists(atPath: galleryURL.path) else { return [:] }
        let index = try JSONDecoder().decode([String: [String: VFSEntry]].self, from: Data(contentsOf: galleryURL))
        cachedIndex = index
        return index
    }

    public func gallery(sources: [NetworkMediaSourceConfig]) -> [GalleryTitle] {
        guard !sources.isEmpty else { return [] }
        let choice = cacheLanguage(MediaLanguage.metadata.selection)
        let artwork = cacheLanguage(MediaLanguage.artwork.selection)
        let sourceKeys = sources.map(GalleryTitle.key)
        let signature: GallerySnapshotSignature? = fileStamp(for: galleryURL).map { galleryStamp in
            GallerySnapshotSignature(
                schemaVersion: 2,
                sourceKeys: sourceKeys,
                metadataLang: choice,
                artworkLang: artwork,
                galleryStamp: galleryStamp,
                matchesStamp: fileStamp(for: bindingURL)
            )
        }
        if let signature {
            if let mem = cachedGalleryMemory, mem.signature == signature {
                return mem.titles
            }
            if let diskSnapshot = loadPersistedGallerySnapshot(matching: signature) {
                cachedGalleryMemory = (signature, diskSnapshot)
                return diskSnapshot
            }
        }
        guard let index = try? galleryIndex() else { return [] }
        let fm = FileManager.default
        var localTextMemo: [String: GalleryLocalText?] = [:]
        func cachedLocalText(tmdbId: Int, dir: URL) -> GalleryLocalText? {
            guard choice != "auto" else { return nil }
            let memoKey = "\(tmdbId)\0\(dir.path)"
            if let hit = localTextMemo[memoKey] { return hit }
            let loaded = loadGalleryLocalText(tmdbId: tmdbId, dir, choice)
            localTextMemo[memoKey] = loaded
            return loaded
        }

        var result: [GalleryTitle] = []
        for source in sources {
            let key = GalleryTitle.key(source)
            guard let links = index[key] else { continue }
            var fallback: [String: SearchQuery] = [:]
            var allRecords: [String: [(GalleryRecordSummary, URL)]] = [:]
            var seasonDirs: [String: [Int: [URL]]] = [:]
            var shows: [String: [Int: [VFSEntry]]] = [:]
            var showPathSets: [String: [Int: Set<String>]] = [:]
            var paths: [String: String] = [:]
            var parsedSEByPath: [String: (season: Int, episode: Int)] = [:]
            if parsedSources[key] == nil {
                parsedSources[key] = links.values.sorted { $0.relativePath < $1.relativePath }.map { file in
                    let metaFilename = VideoFilenameMetadataParser.metadataFilename(for: file)
                    let query = Self.extractSearchQuery(from: metaFilename)
                    let parsedSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: file)
                    let season = parsedSE?.season ?? 1
                    return ParsedVideo(
                        file: file,
                        metaFilename: metaFilename,
                        query: query,
                        parsedSE: parsedSE,
                        season: season,
                        key: Self.cacheKey(for: query)
                    )
                }
            }
            let parsedVideos = parsedSources[key] ?? []
            parsedSEByPath.reserveCapacity(parsedVideos.count)
            for video in parsedVideos {
                if let se = video.parsedSE {
                    parsedSEByPath[video.file.relativePath] = se
                }
            }
            func appendDir(_ dir: URL, for id: String, season: Int) {
                var list = seasonDirs[id, default: [:]][season, default: []]
                if !list.contains(dir) {
                    list.append(dir)
                    seasonDirs[id, default: [:]][season] = list
                }
            }
            func appendUniqueFile(_ file: VFSEntry, for id: String, season: Int) {
                if showPathSets[id, default: [:]][season, default: []].insert(file.relativePath).inserted {
                    shows[id, default: [:]][season, default: []].append(file)
                }
            }
            // Resolve manual matches, folder consistency, and read fresh artwork on every refresh.
            for video in parsedVideos {
                let file = video.file
                let query = video.query
                let binding = match(
                    query,
                    video.season,
                    filename: video.metaFilename,
                    sourceKey: key,
                    relativePath: file.relativePath,
                    precomputedCacheKey: video.key
                )
                let selected = binding?.season ?? video.season
                let cacheKey = resolvedStorageKey(
                    query,
                    bound: binding,
                    ownCacheKey: video.key,
                    sourceKey: key,
                    relativePath: file.relativePath
                )
                let dir = entryDirectory(for: cacheKey)
                if let id = paths[cacheKey] {
                    // 同一影片多版本（如 4K + 1080p、导演剪辑版 + 院线版）全部保留在同一片目下，仅按 relativePath 去重。
                    let season = shows[id]?[-1] != nil ? -1 : selected
                    appendUniqueFile(file, for: id, season: season)
                    if season != -1 {
                        appendDir(dir, for: id, season: season)
                    }
                    continue
                }
                guard let record = loadSummary(cacheKey: cacheKey) else {
                    let id = key + ":pending:" + cacheKey
                    fallback[id] = query
                    paths[cacheKey] = id
                    let season = query.isTV ? selected : -1
                    appendUniqueFile(file, for: id, season: season)
                    continue
                }
                let tv = record.mediaType == "tv" || record.mediaType == "series"
                let identity = record.tmdbId > 0 ? String(record.tmdbId) : record.imdbId ?? cacheKey
                let id = key + (tv ? ":tv:" : ":movie:") + identity
                let season = tv ? selected : -1
                if !(allRecords[id]?.contains(where: { $0.1 == dir }) ?? false) {
                    allRecords[id, default: []].append((record, dir))
                }
                paths[cacheKey] = id
                appendUniqueFile(file, for: id, season: season)
                if tv { appendDir(dir, for: id, season: season) }
            }
            for (id, var seasons) in shows {
                var logicalCounts: [Int: Int] = Dictionary(minimumCapacity: seasons.count)
                func sortSeasonFiles(_ files: [VFSEntry], season: Int) -> ([VFSEntry], Int) {
                    if season == -1 {
                        let sorted = VideoFilenameMetadataParser.sortVersions(files)
                        return (sorted, sorted.isEmpty ? 0 : 1)
                    }
                    // 电视剧分集按集号升序排列；同一集存在多个版本时，该集内部按画质/体积降序排列（高画质作为默认主版本）。
                    var grouped: [Int: [VFSEntry]] = [:]
                    var extras: [VFSEntry] = []
                    for file in files {
                        if let ep = parsedSEByPath[file.relativePath]?.episode {
                            grouped[ep, default: []].append(file)
                        } else {
                            extras.append(file)
                        }
                    }
                    var ordered: [VFSEntry] = []
                    ordered.reserveCapacity(files.count)
                    for ep in grouped.keys.sorted() {
                        ordered.append(contentsOf: VideoFilenameMetadataParser.sortVersions(grouped[ep] ?? []))
                    }
                    ordered.append(contentsOf: extras.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
                    return (ordered, grouped.count + extras.count)
                }
                if let query = fallback[id] {
                    var sorted: [Int: [VFSEntry]] = [:]
                    for (seasonNum, files) in seasons {
                        let (ordered, logicalCount) = sortSeasonFiles(files, season: seasonNum)
                        sorted[seasonNum] = ordered
                        logicalCounts[seasonNum] = logicalCount
                    }
                    let minSaneDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
                    let maxSaneDate = Date().addingTimeInterval(86_400)
                    let pendingAdded = sorted.values.joined()
                        .compactMap(\.modifiedAt)
                        .filter { $0 >= minSaneDate && $0 <= maxSaneDate }
                        .max() ?? source.createdAt
                    result.append(GalleryTitle(id: id, sourceKey: key, title: query.title, year: query.year, genres: [],
                        poster: nil, backdrop: nil, added: pendingAdded, seasons: sorted, seasonLogicalCounts: logicalCounts))
                    continue
                }
                guard let entries = allRecords[id], !entries.isEmpty else { continue }
                for n in Array(seasons.keys) {
                    if let files = seasons[n] {
                        let (ordered, logicalCount) = sortSeasonFiles(files, season: n)
                        seasons[n] = ordered
                        logicalCounts[n] = logicalCount
                    }
                }
                // 多目录同剧合并时优先挑选存在目标语言文本与完整信息的记录（避免英文 Cinemeta 覆盖中文 TMDB 记录）。
                let bestPair: (GalleryRecordSummary, URL) = entries.max { lhs, rhs in
                    func score(_ pair: (GalleryRecordSummary, URL)) -> Int {
                        var s = 0
                        if let t = cachedLocalText(tmdbId: pair.0.tmdbId, dir: pair.1), t.title?.isEmpty == false { s += 8 }
                        if fm.fileExists(atPath: pair.1.appendingPathComponent("poster.jpg").path) { s += 4 }
                        if !pair.0.genres.isEmpty { s += 2 }
                        if pair.0.originalTitle?.isEmpty == false { s += 1 }
                        return s
                    }
                    return score(lhs) < score(rhs)
                } ?? entries[0]
                let record = bestPair.0
                let allDirs = [bestPair.1] + entries.map(\.1).filter { $0 != bestPair.1 }
                func firstImage(_ name: String, in dirs: [URL] = allDirs) -> URL? {
                    for d in dirs {
                        let url = d.appendingPathComponent(name)
                        if fm.fileExists(atPath: url.path) { return url }
                    }
                    return nil
                }
                let translated: GalleryLocalText? = {
                    for (rec, dir) in [bestPair] + entries where dir != bestPair.1 || rec.tmdbId == bestPair.0.tmdbId {
                        if let t = cachedLocalText(tmdbId: rec.tmdbId, dir: dir), t.title?.isEmpty == false { return t }
                    }
                    return cachedLocalText(tmdbId: record.tmdbId, dir: bestPair.1)
                }()
                let originalTitle = entries.compactMap { $0.0.originalTitle }.first { !$0.isEmpty }
                let title = translated?.title ?? (choice == "original" ? originalTitle : nil) ?? record.displayTitle
                let genres = (translated?.genres?.isEmpty == false ? translated?.genres : nil)
                    ?? entries.first(where: { !$0.0.genres.isEmpty })?.0.genres
                    ?? record.genres
                let custom: URL? = artwork == "auto" ? nil : {
                    for (rec, dir) in [bestPair] + entries {
                        let url = galleryVariantURL(tmdbId: rec.tmdbId, dir, artwork, "jpg")
                        if fm.fileExists(atPath: url.path) { return url }
                    }
                    return nil
                }()
                let showFallbackPoster = custom
                    ?? firstImage("poster.jpg")
                    ?? seasons.keys.sorted().compactMap { firstImage("seasons/s\($0)/poster.jpg") }.first
                var seasonInfos: [Int: GallerySeasonInfo] = [:]
                if !seasons.keys.contains(-1) {
                    for seasonNum in seasons.keys.sorted() {
                        let seasonRel = "seasons/s\(seasonNum)"
                        let preferredDirs = (seasonDirs[id]?[seasonNum] ?? []) + allDirs.filter { !(seasonDirs[id]?[seasonNum]?.contains($0) ?? false) }
                        let localizedSeason: URL? = artwork == "auto" ? nil : {
                            for d in preferredDirs {
                                let seasonDir = d.appendingPathComponent(seasonRel, isDirectory: true)
                                let url = galleryVariantURL(tmdbId: record.tmdbId, seasonDir, artwork, "jpg")
                                if fm.fileExists(atPath: url.path) { return url }
                            }
                            return nil
                        }()
                        let seasonPoster = localizedSeason
                            ?? firstImage("\(seasonRel)/poster.jpg", in: preferredDirs)
                            ?? showFallbackPoster
                            ?? firstImage("backdrop.jpg")
                        let seasonYear: String? = {
                            for d in preferredDirs {
                                let seasonDir = d.appendingPathComponent(seasonRel, isDirectory: true)
                                if let y = loadSeasonYear(in: seasonDir) {
                                    return y
                                }
                            }
                            return seasonNum == 1 ? (entries.compactMap { $0.0.year }.first { !$0.isEmpty } ?? record.year) : nil
                        }()
                        seasonInfos[seasonNum] = GallerySeasonInfo(season: seasonNum, poster: seasonPoster, year: seasonYear)
                    }
                }
                let singleNonFirstSeasonPoster: URL? = {
                    guard seasons.count == 1, let onlySeason = seasons.keys.first, onlySeason > 1 else { return nil }
                    return seasonInfos[onlySeason]?.poster
                }()
                let poster = singleNonFirstSeasonPoster ?? showFallbackPoster
                let backdrop = firstImage("backdrop.jpg")
                let minSaneDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
                let maxSaneDate = Date().addingTimeInterval(86_400)
                let latestFileModified = seasons.values.joined()
                    .compactMap(\.modifiedAt)
                    .filter { $0 >= minSaneDate && $0 <= maxSaneDate }
                    .max()
                let latestAdded = latestFileModified ?? entries.map(\.0.cachedAt).max() ?? record.cachedAt
                let showYear = entries.compactMap { $0.0.year }.first { !$0.isEmpty } ?? record.year
                let parsedRating = entries.compactMap { $0.0.rating.flatMap(Double.init) }.first { $0 > 0 }
                let castNames: [String] = {
                    var seen = Set<String>()
                    var names: [String] = []
                    for (rec, _) in [bestPair] + entries {
                        for member in (rec.cast ?? []) {
                            let trimmed = member.name.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty && seen.insert(trimmed.lowercased()).inserted {
                                names.append(trimmed)
                                if names.count >= 16 { return names }
                            }
                        }
                    }
                    return names
                }()
                let colId = entries.compactMap { $0.0.collectionId }.first
                let colName = entries.compactMap { $0.0.collectionName }.first { !$0.isEmpty }
                let cert = entries.compactMap { $0.0.contentRating }.first { !$0.isEmpty }
                result.append(GalleryTitle(id: id, sourceKey: key, title: title, originalTitle: originalTitle, year: showYear,
                    genres: genres, poster: poster ?? backdrop, backdrop: backdrop, added: latestAdded, seasons: seasons,
                    seasonInfos: seasonInfos, seasonLogicalCounts: logicalCounts,
                    rating: parsedRating, contentRating: cert, castNames: castNames, collectionId: colId, collectionName: colName))
            }
        }
        let sorted = result.sorted { $0.added == $1.added ? $0.id < $1.id : $0.added > $1.added }
        if let signature {
            cachedGalleryMemory = (signature, sorted)
            savePersistedGallerySnapshot(sorted, signature: signature)
        }
        return sorted
    }

    public func lastBackfillIssueMessage() -> String? {
        lastBackfillIssue
    }

    private func remainingSharedRateLimitSeconds() -> TimeInterval {
        guard let until = sharedRateLimitUntil else { return 0 }
        let remaining = until.timeIntervalSinceNow
        if remaining <= 0 {
            sharedRateLimitUntil = nil
            return 0
        }
        return remaining
    }

    public static func parseRetryAfterSeconds(_ header: String?, now: Date = Date()) -> TimeInterval {
        guard let trimmed = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return 2.0
        }
        if let value = TimeInterval(trimmed), value.isFinite {
            return min(max(value, 1.0), 86_400.0)
        }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                let delta = date.timeIntervalSince(now)
                if delta.isFinite {
                    return min(max(delta, 1.0), 86_400.0)
                }
            }
        }
        return 2.0
    }

    private static func safeDisplaySeconds(_ seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 1 }
        return Int(min(ceil(seconds), 86_400.0))
    }

    private func recordSharedRateLimit(retryAfterSeconds: TimeInterval) {
        let seconds = retryAfterSeconds.isFinite ? min(max(retryAfterSeconds, 1.0), 86_400.0) : 2.0
        let candidate = Date().addingTimeInterval(seconds)
        if let existing = sharedRateLimitUntil {
            sharedRateLimitUntil = max(existing, candidate)
        } else {
            sharedRateLimitUntil = candidate
        }
    }

    private func setLastBackfillIssue(_ message: String?) {
        lastBackfillIssue = message
    }

    /// Backfills independent localized text (`localized-<id>-<lang>.json`) and artwork (`localized-<id>-<art>.jpg`)
    /// directly by matched `mediaType + tmdbId` without re-searching or relying on Han character heuristics.
    /// Limits concurrency to 4 and calls `onBatchUpdate` periodically so UI updates incrementally.
    @discardableResult
    public func ensureLocalizedMetadata(
        for sources: [NetworkMediaSourceConfig],
        apiKey: String,
        targetLanguage: String,
        artworkLanguage: String,
        onBatchUpdate: (@Sendable () async -> Void)? = nil
    ) async -> Int {
        let textLang = cacheLanguage(targetLanguage)
        let artLang = cacheLanguage(artworkLanguage)
        guard !apiKey.isEmpty, textLang != "auto" || artLang != "auto" else { return 0 }
        let cooldown = remainingSharedRateLimitSeconds()
        if cooldown > 0 {
            let secs = Self.safeDisplaySeconds(cooldown)
            setLastBackfillIssue(uiText("TMDB 请求受限，冷却中（约 \(secs) 秒后再试）。", "TMDB rate limited. Cooling down (\(secs)s remaining)."))
            NSLog("[Orbiray.Metadata] backfill skipped rate_limited_cooldown remaining=%lds", secs)
            return 0
        }
        setLastBackfillIssue(nil)
        guard let index = try? galleryIndex() else { return 0 }

        struct WorkTarget: Sendable {
            let cacheKey: String
            let dir: URL
            let needsText: Bool
            let needsArt: Bool
        }

        struct WorkGroup: Sendable {
            let tmdbId: Int
            let mediaType: String
            var targets: [WorkTarget]
        }

        var groupsByKey: [String: WorkGroup] = [:]
        var seenDirs = Set<String>()

        for source in sources {
            let key = GalleryTitle.key(source)
            guard let links = index[key] else { continue }
            for file in links.values {
                let filename = VideoFilenameMetadataParser.metadataFilename(for: file)
                let query = Self.extractSearchQuery(from: filename)
                let season = VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.season ?? 1
                let baseKey = Self.cacheKey(for: query)
                let binding = match(query, season, filename: filename, sourceKey: key, relativePath: file.relativePath)
                if binding?.provider == .manual { continue }
                let cacheKey = resolvedStorageKey(query, bound: binding, ownCacheKey: baseKey, sourceKey: key, relativePath: file.relativePath)
                guard let record = loadRecord(cacheKey: cacheKey), record.tmdbId > 0 else { continue }
                let dir = entryDirectory(for: cacheKey)
                guard seenDirs.insert(dir.path).inserted else { continue }
                let cachedText = localText(record, dir, textLang)
                let needsText: Bool
                if textLang == "auto" {
                    needsText = false
                } else if textLang == "original" {
                    let lang = cachedText?.language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    needsText = (cachedText?.title == nil) || (lang == nil || lang?.isEmpty == true || lang == "original")
                } else {
                    needsText = cachedText?.title == nil
                }
                let artFile = variant(record, dir, artLang, "jpg")
                let needsArt = artLang != "auto" && !FileManager.default.fileExists(atPath: artFile.path)
                guard needsText || needsArt else { continue }

                let dedupeKey = "\(record.mediaType):\(record.tmdbId)"
                let target = WorkTarget(cacheKey: cacheKey, dir: dir, needsText: needsText, needsArt: needsArt)
                if var existing = groupsByKey[dedupeKey] {
                    existing.targets.append(target)
                    groupsByKey[dedupeKey] = existing
                } else {
                    groupsByKey[dedupeKey] = WorkGroup(tmdbId: record.tmdbId, mediaType: record.mediaType, targets: [target])
                }
            }
        }

        let workGroups = Array(groupsByKey.values)
        guard !workGroups.isEmpty else {
            NSLog("[Orbiray.Metadata] backfill empty_queue target=%@ art=%@", textLang, artLang)
            return 0
        }

        let abortState = BackfillAbortState()
        var updatedTotal = 0
        let batchSize = 4
        var cursor = 0
        while cursor < workGroups.count && !Task.isCancelled {
            if await abortState.isAuthAborted {
                setLastBackfillIssue(uiText("TMDB 授权失败（HTTP 401/403），已停止本轮补齐，请检查密钥。", "TMDB authorization failed (HTTP 401/403). Backfill stopped; check your key."))
                NSLog("[Orbiray.Metadata] backfill stopped due to auth_error")
                break
            }
            let remaining = remainingSharedRateLimitSeconds()
            if remaining > 0 {
                let secs = Self.safeDisplaySeconds(remaining)
                setLastBackfillIssue(uiText("TMDB 请求受限（HTTP 429），冷却中（约 \(secs) 秒后再试）。", "TMDB rate limited (HTTP 429). Cooling down (\(secs)s remaining)."))
                NSLog("[Orbiray.Metadata] backfill stopped due to rate_limited remaining=%lds", secs)
                break
            }
            let end = min(cursor + batchSize, workGroups.count)
            let slice = Array(workGroups[cursor..<end])
            cursor = end

            let batchUpdated = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for item in slice {
                    group.addTask {
                        guard !Task.isCancelled else { return false }
                        if await abortState.isAuthAborted { return false }
                        let anyText = item.targets.contains(where: \.needsText)
                        let anyArt = item.targets.contains(where: \.needsArt)
                        return await self.fetchLocalizedVariantForGroup(
                            targets: item.targets.map { ($0.cacheKey, $0.dir, $0.needsText, $0.needsArt) },
                            tmdbId: item.tmdbId,
                            mediaType: item.mediaType,
                            textLang: anyText ? textLang : "auto",
                            artLang: anyArt ? artLang : "auto",
                            apiKey: apiKey,
                            abortState: abortState
                        )
                    }
                }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }

            if batchUpdated > 0 {
                updatedTotal += batchUpdated
                if let onBatchUpdate, !Task.isCancelled {
                    await onBatchUpdate()
                }
            }
            if await abortState.isAuthAborted {
                NSLog("[Orbiray.Metadata] backfill stopped due to auth_error")
                break
            }
        }
        return updatedTotal
    }

    private actor BackfillAbortState {
        private(set) var isAuthAborted = false
        private var rateLimitUntil: Date?

        func abortForAuth() {
            isAuthAborted = true
        }

        func recordRateLimit(retryAfterSeconds: TimeInterval) {
            let clamped = min(max(retryAfterSeconds, 1), 60)
            let candidate = Date().addingTimeInterval(clamped)
            if let existing = rateLimitUntil {
                rateLimitUntil = max(existing, candidate)
            } else {
                rateLimitUntil = candidate
            }
        }

        func isRateLimited() -> Bool {
            guard let until = rateLimitUntil else { return false }
            if Date() >= until {
                rateLimitUntil = nil
                return false
            }
            return true
        }

        func remainingRateLimitSeconds() -> TimeInterval {
            guard let until = rateLimitUntil else { return 0 }
            let remaining = until.timeIntervalSinceNow
            return remaining > 0 ? remaining : 0
        }
    }

    private func fetchBackfillData(_ request: URLRequest, abortState: BackfillAbortState) async -> (data: Data?, abortedOrRateLimited: Bool) {
        if await abortState.isAuthAborted { return (nil, true) }
        if remainingSharedRateLimitSeconds() > 0 { return (nil, true) }
        let source = request.url?.host == "api.themoviedb.org" ? "TMDB" : "Cinemeta"
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            switch code {
            case 200...299:
                return (data, false)
            case 404:
                return (nil, false)
            case 401, 403:
                NSLog("[Orbiray.Metadata] %@ auth_error HTTP %ld", source, code)
                await abortState.abortForAuth()
                setLastBackfillIssue(uiText("TMDB 授权失败（HTTP 401/403），已停止本轮补齐，请检查密钥。", "TMDB authorization failed (HTTP 401/403). Backfill stopped; check your key."))
                await Self.issues?.add(source + uiText(" 授权失败，请检查密钥或访问权限", " authorization failed. Check the key and permissions."))
                return (nil, true)
            case 429:
                let retryHeader = http?.value(forHTTPHeaderField: "Retry-After")
                let retrySeconds = Self.parseRetryAfterSeconds(retryHeader)
                let secs = Self.safeDisplaySeconds(retrySeconds)
                NSLog("[Orbiray.Metadata] %@ rate_limited HTTP %ld retry_after=%lds", source, code, secs)
                recordSharedRateLimit(retryAfterSeconds: retrySeconds)
                setLastBackfillIssue(uiText("TMDB 请求受限（HTTP 429），冷却中（约 \(secs) 秒后再试）。", "TMDB rate limited (HTTP 429). Cooling down (\(secs)s remaining)."))
                await Self.issues?.add(source + uiText(" 请求过多，请稍后重试", " rate limit reached. Try again later."))
                return (nil, true)
            default:
                NSLog("[Orbiray.Metadata] %@ http_error HTTP %ld", source, code)
                return (nil, false)
            }
        } catch {
            NSLog("[Orbiray.Metadata] %@ network_error", source)
            return (nil, false)
        }
    }

    private func fetchLocalizedVariantForGroup(
        targets: [(cacheKey: String, dir: URL, needsText: Bool, needsArt: Bool)],
        tmdbId: Int,
        mediaType: String,
        textLang: String,
        artLang: String,
        apiKey: String,
        abortState: BackfillAbortState
    ) async -> Bool {
        let path = (mediaType == "movie" ? "movie/" : "tv/") + String(tmdbId)
        var changed = false
        var fetchedPosterPath: String?
        var resolvedOriginalLang: String?

        func fetchDetails(_ lang: String) async -> (json: [String: Any]?, aborted: Bool) {
            guard !Task.isCancelled,
                  let req = buildRequest(path: path, queryItems: [.init(name: "language", value: lang)], apiKey: apiKey) else {
                return (nil, false)
            }
            let result = await fetchBackfillData(req, abortState: abortState)
            guard let data = result.data else { return (nil, result.abortedOrRateLimited) }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any], false)
        }

        func resolveOriginalLanguage() async -> (lang: String?, aborted: Bool) {
            if let existing = resolvedOriginalLang, !existing.isEmpty { return (existing, false) }
            let probe = await fetchDetails("en-US")
            if probe.aborted { return (nil, true) }
            let orig = (probe.json?["original_language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let orig, !orig.isEmpty, orig.lowercased() != "original" {
                resolvedOriginalLang = orig
                return (orig, false)
            }
            return (nil, false)
        }

        func fetchRegionalFallbackTitle(targetLang: String) async -> (title: String, overview: String?)? {
            guard !Task.isCancelled,
                  let req = buildRequest(path: path + "/translations", queryItems: [], apiKey: apiKey) else { return nil }
            let result = await fetchBackfillData(req, abortState: abortState)
            guard !result.abortedOrRateLimited,
                  let data = result.data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let translations = root["translations"] as? [[String: Any]] else { return nil }
            let preferred: [String] = targetLang == "zh-CN"
                ? ["CN", "SG", "HK", "TW"]
                : (targetLang == "en-US" ? ["US", "GB", "CA", "AU"] : [])
            let langPrefix = String(targetLang.prefix(2)).lowercased()
            for region in preferred {
                if let match = translations.first(where: {
                    (($0["iso_639_1"] as? String)?.lowercased() == langPrefix) &&
                    (($0["iso_3166_1"] as? String)?.uppercased() == region)
                }),
                   let d = match["data"] as? [String: Any],
                   let t = ((d["title"] ?? d["name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !t.isEmpty {
                    let needsConvert = (targetLang == "zh-CN" && (region == "HK" || region == "TW"))
                    let finalT = needsConvert ? Self.toSimplifiedChinese(t) : t
                    let rawOv = (d["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalOv = rawOv.map { needsConvert ? Self.toSimplifiedChinese($0) : $0 }
                    return (finalT, finalOv)
                }
            }
            return nil
        }

        let effectiveTextLang: String
        if textLang == "original" {
            let resolved = await resolveOriginalLanguage()
            if resolved.aborted { return changed }
            effectiveTextLang = resolved.lang ?? "en-US"
        } else {
            effectiveTextLang = textLang
        }

        let effectiveArtLang: String
        if artLang == "original" {
            let resolved = await resolveOriginalLanguage()
            if resolved.aborted { return changed }
            effectiveArtLang = resolved.lang ?? "en-US"
        } else {
            effectiveArtLang = artLang
        }

        if textLang != "auto" {
            let textResult = await fetchDetails(effectiveTextLang)
            if textResult.aborted { return changed }
            if let json = textResult.json {
                var title = ((json["title"] ?? json["name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var overview = json["overview"] as? String
                let origLang = json["original_language"] as? String
                if let origLang, !origLang.isEmpty { resolvedOriginalLang = origLang }
                let origTitle = ((json["original_title"] ?? json["original_name"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let genres = (json["genres"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
                if effectiveTextLang == effectiveArtLang {
                    fetchedPosterPath = json["poster_path"] as? String
                }

                let targetPrefix = String(effectiveTextLang.prefix(2)).lowercased()
                let fellBackToOriginal = (textLang != "original") &&
                    (origLang?.lowercased() != targetPrefix) &&
                    (title == nil || title?.isEmpty == true || title == origTitle)
                let missingOverview = (textLang != "original") && (overview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)

                if (fellBackToOriginal || missingOverview), let regional = await fetchRegionalFallbackTitle(targetLang: effectiveTextLang) {
                    if fellBackToOriginal {
                        title = regional.title
                    }
                    if overview == nil || overview?.isEmpty == true {
                        overview = regional.overview
                    }
                }

                // 已查询完 TMDB details + translations 后统一持久化，避免数字片名/无译名影片每次启动重复拉取耗尽配额。
                if let title, !title.isEmpty {
                    let copy = LocalText(title: title, overview: overview, language: origLang, genres: genres)
                    let encoded = try? JSONEncoder().encode(copy)
                    if let encoded {
                        for target in targets where target.needsText {
                            guard !Task.isCancelled,
                                  let record = loadRecord(cacheKey: target.cacheKey),
                                  record.tmdbId == tmdbId,
                                  record.mediaType == mediaType else { continue }
                            do {
                                try FileManager.default.createDirectory(at: target.dir, withIntermediateDirectories: true)
                                try encoded.write(to: variant(record, target.dir, textLang, "json"), options: .atomic)
                                changed = true
                            } catch {
                                // Do not increment updated count when disk write fails.
                                NSLog("[Orbiray.Metadata] backfill write_failed kind=text id=%ld lang=%@", tmdbId, textLang)
                            }
                        }
                    }
                }
            }
        }

        if artLang != "auto" {
            if fetchedPosterPath == nil {
                let artResult = await fetchDetails(effectiveArtLang)
                if artResult.aborted { return changed }
                fetchedPosterPath = artResult.json?["poster_path"] as? String
            }
            if let data = await downloadTMDBImage(path: fetchedPosterPath, size: "w500") {
                for target in targets where target.needsArt {
                    guard !Task.isCancelled,
                          let record = loadRecord(cacheKey: target.cacheKey),
                          record.tmdbId == tmdbId,
                          record.mediaType == mediaType else { continue }
                    let posterURL = variant(record, target.dir, artLang, "jpg")
                    if !FileManager.default.fileExists(atPath: posterURL.path) {
                        do {
                            try FileManager.default.createDirectory(at: target.dir, withIntermediateDirectories: true)
                            try data.write(to: posterURL, options: .atomic)
                            changed = true
                        } catch {
                            // Do not increment updated count when disk write fails.
                            NSLog("[Orbiray.Metadata] backfill write_failed kind=art id=%ld lang=%@", tmdbId, artLang)
                        }
                    }
                }
            }
        }

        if changed {
            invalidateGallerySnapshot()
        }
        return changed
    }
}
