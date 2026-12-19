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
    let displayTitle: String
    let year: String?
    let runtimeText: String?
    let contentRating: String?
    let rating: String?
    let genres: [String]
    let overview: String?
    let cast: [CachedCastMember]
    let episodes: [CachedEpisodeRecord]?
    let cachedAt: Date
    var imdbId: String? = nil
    var originalTitle: String? = nil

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

/// 海报墙网格卡片快速展示信息（海报图 + 刮削年份 + 规范标题 + 是否为纯收纳合集文件夹）。
public struct FolderPosterCardInfo: Equatable, Sendable {
    public let posterData: Data?
    public let year: String?
    public let originalTitle: String?
    public let displayTitle: String?
    public let isCollectionFolder: Bool
    public let needsReview: Bool
    public let subtitleOverride: String?

    public init(
        posterData: Data?,
        year: String? = nil,
        displayTitle: String? = nil,
        originalTitle: String? = nil,
        isCollectionFolder: Bool = false,
        needsReview: Bool = false,
        subtitleOverride: String? = nil
    ) {
        self.posterData = posterData
        self.year = year
        self.originalTitle = originalTitle
        self.displayTitle = displayTitle
        self.isCollectionFolder = isCollectionFolder
        self.needsReview = needsReview
        self.subtitleOverride = subtitleOverride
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

    // Store only opaque identifiers, separately from disposable artwork and metadata.
    private var bindings: [String: Binding] = [:]
    private var bindingURL: URL { cacheDirectory.appendingPathExtension("matches.json") }
    private func match(_ query: SearchQuery, _ local: Int?) -> Binding? {
        let key = Self.cacheKey(for: query)
        return bindings[key + "#s" + String(local ?? 1)] ?? bindings[key]
    }

    private func storageKey(_ query: SearchQuery, _ local: Int? = nil) -> String {
        match(query, local)?.key ?? Self.cacheKey(for: query)
    }

    private struct ParsedVideo {
        let file: VFSEntry
        let query: SearchQuery
        let season: Int
        let key: String
    }
    private var parsedSources: [String: [ParsedVideo]] = [:]
    private var cachedIndex: [String: [String: VFSEntry]]?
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
    public func resolveMetadata(for filename: String, apiKey: String?, folderSeason: Int? = nil) async -> VideoEntryDetailMetadata? {
        let local = folderSeason ?? Self.extractSeasonNumber(from: filename)
        let query = Self.extractSearchQuery(from: filename)
        let binding = match(query, local)
        guard var base = await resolveShowMetadata(for: filename, apiKey: apiKey, local: local) else { return nil }
        let key = storageKey(query, local)
        if binding?.isTV ?? query.isTV, let season = binding?.season ?? local {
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

    private func cacheLanguage(_ selection: String) -> String {
        switch selection {
        case "zh-CN": "auto"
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
        dir.appendingPathComponent("localized-\(record.tmdbId)-\(choice).\(ext)")
    }

    private func localText(_ record: CachedTMDBRecord, _ dir: URL, _ choice: String) -> LocalText? {
        guard choice != "auto", let bytes = try? Data(contentsOf: variant(record, dir, choice, "json")) else { return nil }
        return try? JSONDecoder().decode(LocalText.self, from: bytes)
    }

    private func localized(_ base: VideoEntryDetailMetadata, key: String, apiKey: String?) async -> VideoEntryDetailMetadata {
        let text = cacheLanguage(MediaLanguage.metadata.selection)
        let art = cacheLanguage(MediaLanguage.artwork.selection)
        guard text != "auto" || art != "auto", let record = loadRecord(cacheKey: key) else { return base }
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
        var copy = localText(record, dir, text)
        var original = copy?.language ?? localText(record, dir, "original")?.language
        let needsArt = art != "auto" && !FileManager.default.fileExists(atPath: poster.path)
        if original == nil && ((text == "original" && copy == nil) || (art == "original" && needsArt)) {
            original = await details("zh-CN")?["original_language"] as? String
        }
        let language = text == "original" ? original : text
        let cover = art == "original" ? original : art
        var posterPath: String?
        if text != "auto", text != "en-US", copy == nil, let language, let json = await details(language),
           let title = (json["title"] ?? json["name"]) as? String, !title.isEmpty {
            copy = LocalText(title: title, overview: json["overview"] as? String, language: json["original_language"] as? String ?? original)
            if language == cover { posterPath = json["poster_path"] as? String }
            try? JSONEncoder().encode(copy).write(to: variant(record, dir, text, "json"), options: .atomic)
        }
        if let copy {
            if let genres = copy.genres, !genres.isEmpty { result.genres = genres }
            result.displayTitle = copy.title ?? result.displayTitle
            if let overview = copy.overview, !overview.isEmpty { result.overview = overview }
        }
        if needsArt, art != "en-US", let cover {
            if posterPath == nil { posterPath = await details(cover)?["poster_path"] as? String }
            if let data = await downloadTMDBImage(path: posterPath, size: "w500") {
                try? data.write(to: poster, options: .atomic)
            }
        }
        if art != "auto", let data = try? Data(contentsOf: poster) { result.posterData = data }
        if let season = base.matchedSeason {
            let folder = dir.appendingPathComponent("seasons/s\(season)")
            if text == "en-US", let seasonCopy = localText(record, folder, text) {
                if let overview = seasonCopy.overview, !overview.isEmpty { result.overview = overview }
                for ep in seasonCopy.episodes ?? [] {
                    if let i = result.episodes.firstIndex(where: { $0.season == season && $0.episode == ep.episode_number }) {
                        if let name = ep.name, !name.isEmpty { result.episodes[i].title = name }
                        if let summary = ep.overview, !summary.isEmpty { result.episodes[i].overview = summary }
                    }
                }
            }
            if art == "en-US", let data = try? Data(contentsOf: variant(record, folder, art, "jpg")) { result.posterData = data }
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

    public static func explicitSeason(in filename: String) -> Int? {
        let stem = normalizedSeasonName(URL(fileURLWithPath: filename).lastPathComponent)
        guard let regex = try? NSRegularExpression(pattern: #"(?i)(?:\bSeason[ ._-]*(\d{1,2})(?!\d)|(?:^|(?<=\p{Han})|[\s._\[(-])S(\d{1,2})(?=EP?\d|$|[\s._\])\-])|第\s*(\d{1,2})\s*季)"#) else { return nil }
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
            let needsEpisodes = record?.episodes.isEmpty == true && !(apiKey ?? "").isEmpty && loadRecord(cacheKey: cacheKey)?.mediaType == "tv"
            if record == nil || poster?.isEmpty != false || needsEpisodes {
                let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var fetched: (record: CachedSeasonRecord, poster: Data?)?
                if !trimmedKey.isEmpty, let show = loadRecord(cacheKey: cacheKey), show.mediaType == "tv", show.tmdbId > 0 {
                    fetched = await fetchTMDBSeason(tvId: show.tmdbId, seasonNumber: season, apiKey: trimmedKey)
                }
                if fetched?.poster == nil, poster?.isEmpty != false, !cacheKey.hasPrefix("手动填写-"),
                   Date().timeIntervalSince(posterAttempts[memKey] ?? .distantPast) > 120 {
                    posterAttempts[memKey] = Date()
                    let show = loadRecord(cacheKey: cacheKey)
                    let fallback = await fetchTVmazeSeason(imdbId: show?.imdbId, title: show?.displayTitle ?? base.displayTitle, seasonNumber: season)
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
                    }
                    enqueueTranslation(cacheKey, season: season)
                    if let p = fetched.poster, !p.isEmpty {
                        try? p.write(to: seasonDir.appendingPathComponent("poster.jpg"), options: .atomic)
                    }
                }
            }
            // Failed requests and partial disk entries must be retryable.
            if let record, let poster, !poster.isEmpty {
                seasonMemoryCache[memKey] = (record, poster)
            }
        }

        let seasonEpisodes = (record?.episodes ?? []).map {
            VideoEpisodeMetadata(season: $0.season, episode: $0.episode, title: $0.title, overview: $0.overview,
                                 airDate: $0.airDate, runtimeText: $0.runtimeText, stillURLString: $0.stillURLString)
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
            episodes: mergedEpisodes, matchedSeason: season
        )
    }

    private func loadRecord(cacheKey: String) -> CachedTMDBRecord? {
        guard let d = try? Data(contentsOf: entryDirectory(for: cacheKey).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(CachedTMDBRecord.self, from: d)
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
                struct Image: Decodable { let file_path: String }
                let posters: [Image]
            }
            let images = try? JSONDecoder().decode(Images.self, from: bytes)
            if let alternative = images?.posters.first(where: { $0.file_path != r.poster_path }) {
                poster = await downloadTMDBImage(path: alternative.file_path, size: "w500")
            }
        }
        let year = r.air_date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil }
        return (CachedSeasonRecord(season: seasonNumber, year: year, overview: r.overview, episodes: eps), poster)
    }

    /// 剧集级（不区分季）元数据：L1 内存 → L2 磁盘 → 在线刮削。
    // Missing artwork must not turn an otherwise valid metadata hit into a permanent miss.
    private var posterAttempts: [String: Date] = [:]
    private var repairs: [String: Task<Data?, Never>] = [:]

    public func repairIndexedPoster(for file: VFSEntry, apiKey: String?) async -> Bool {
        let filename = VideoFilenameMetadataParser.metadataFilename(for: file)
        let key = storageKey(Self.extractSearchQuery(from: filename), VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.season)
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

    private func resolveShowMetadata(for filename: String, apiKey: String?, local: Int?) async -> VideoEntryDetailMetadata? {
        let query = Self.extractSearchQuery(from: filename)
        guard !query.title.isEmpty else { return nil }
        let key = storageKey(query, local)
        let binding = match(query, local)
        let isTV = binding?.isTV ?? query.isTV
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
    public func resolvePosterData(for filename: String, apiKey: String?, folderSeason: Int? = nil) async -> Data? {
        let info = await resolveCardInfo(for: filename, apiKey: apiKey, folderSeason: folderSeason)
        return info.posterData
    }

    /// 快速读取网格卡片展示所需的海报图、刮削年份与标题（L1/L2 缓存零网络毫秒级返回）。
    public func resolveCardInfo(for filename: String, apiKey: String?, folderSeason: Int? = nil) async -> FolderPosterCardInfo {
        let meta = await resolveMetadata(for: filename, apiKey: apiKey, folderSeason: folderSeason)
        let query = Self.extractSearchQuery(from: filename)
        let local = folderSeason ?? Self.extractSeasonNumber(from: filename)
        let pinned = match(query, local) != nil
        let record = loadRecord(cacheKey: storageKey(query, local))
        let names = [record?.displayTitle, record?.originalTitle].compactMap { $0 }
        let exact = Self.titleVariants(query.title).contains { title in
            names.contains { Self.matchScore(queryTitle: title, queryYear: nil, candidateTitle: $0, candidateYear: nil) >= 140 }
        }
        let yearMismatch = !query.isTV && query.year != nil && query.year != record?.year
        let wrongType = query.isTV != (record?.mediaType == "tv" || record?.mediaType == "series")
        let review = meta == nil || (!pinned && (!exact || yearMismatch || wrongType))
        return FolderPosterCardInfo(
            posterData: meta?.posterData ?? meta?.backdropData,
            year: meta?.year,
            displayTitle: meta?.displayTitle, originalTitle: meta?.originalTitle,
            needsReview: review
        )
    }

    /// 读取并持久化缓存电视剧某一集的 16:9 剧照（L1 内存 + L2 磁盘 `episodes/sXeY.jpg`）。
    public func resolveEpisodeStillData(
        forShowFilename filename: String,
        season: Int,
        episode: Int,
        stillURLString: String?
    ) async -> Data? {
        let query = Self.extractSearchQuery(from: filename)
        guard !query.title.isEmpty else { return nil }
        let key = storageKey(query, Self.extractSeasonNumber(from: filename))
        let memKey = "\(key)#s\(season)e\(episode)"

        if let mem = episodeStillCache[memKey] {
            return mem
        }

        let episodesDir = entryDirectory(for: key).appendingPathComponent("episodes", isDirectory: true)
        let fileURL = episodesDir.appendingPathComponent("s\(season)e\(episode).jpg")
        if let disk = try? Data(contentsOf: fileURL), !disk.isEmpty {
            episodeStillCache[memKey] = disk
            return disk
        }

        guard let stillURLString, !stillURLString.isEmpty,
              let downloaded = await downloadRawImage(urlString: stillURLString),
              !downloaded.isEmpty else {
            return nil
        }

        try? FileManager.default.createDirectory(at: episodesDir, withIntermediateDirectories: true)
        try? downloaded.write(to: fileURL, options: .atomic)
        episodeStillCache[memKey] = downloaded
        return downloaded
    }

    public func cacheStats() -> (itemCount: Int, totalBytes: UInt64) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) else {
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
        parsedSources.removeAll()
        cachedIndex = nil
        seasonResponses.removeAll()
        memoryCache.removeAll()
        episodeStillCache.removeAll()
        seasonMemoryCache.removeAll()
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    /// 清除单个影片/文件夹的元数据缓存，便于重新刮削。
    public func invalidateCache(for filename: String) {
        let query = Self.extractSearchQuery(from: filename)
        guard !query.title.isEmpty else { return }
        let key = storageKey(query, Self.extractSeasonNumber(from: filename))
        repairs[key]?.cancel()
        posterAttempts[key] = nil
        seasonResponses.removeAll()
        memoryCache.removeValue(forKey: key)
        episodeStillCache = episodeStillCache.filter { !$0.key.hasPrefix("\(key)#") }
        seasonMemoryCache = seasonMemoryCache.filter { !$0.key.hasPrefix("\(key)#") }
        if !key.hasPrefix("手动填写-") { try? FileManager.default.removeItem(at: entryDirectory(for: key)) }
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
            case 401, 403: await Self.issues?.add(source + uiText(" 授权失败，请检查密钥或访问权限", " authorization failed. Check the key and permissions."))
            case 429: await Self.issues?.add(source + uiText(" 请求过多，请稍后重试", " rate limit reached. Try again later."))
            default: await Self.issues?.add(source + uiText(" 服务异常（HTTP ", " service error (HTTP ") + String(code) + "）")
            }
        } catch {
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
            .replacingOccurrences(of: #"(?:全\s*\d+\s*集|第[一二三四五六七八九十百\d]+[季集]|已完结|高码率|[48]K高码率).*$"#, with: "", options: .regularExpression)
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
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return "folder:" + GalleryTitle.key(source) + ":" + digest
    }

    public func hasFolderOverride(source: NetworkMediaSourceConfig, path: String) -> Bool {
        bindings[folderKey(source, path)] != nil
    }

    public func clearFolderOverride(source: NetworkMediaSourceConfig, path: String) throws {
        var updated = bindings
        updated.removeValue(forKey: folderKey(source, path))
        try JSONEncoder().encode(updated).write(to: bindingURL, options: .atomic)
        bindings = updated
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
        return FolderPosterCardInfo(posterData: info.posterData ?? info.backdropData, year: info.year,
                                    displayTitle: info.displayTitle, originalTitle: info.originalTitle)
    }

    public func applyCandidate(
        _ candidate: MetadataSearchCandidate,
        forFilename filename: String,
        apiKey: String?,
        folderSeason: Int? = nil, folder: (source: NetworkMediaSourceConfig, path: String)? = nil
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
        var updated = bindings
        if let folder {
            updated[folderKey(folder.source, folder.path)] = binding
        } else {
            updated[Self.cacheKey(for: query) + (candidate.season == nil ? "" : "#s\(local)")] = binding
        }
        do {
            try FileManager.default.createDirectory(at: bindingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: bindingURL, options: .atomic)
        } catch { return nil }
        bindings = updated
        memoryCache[binding.key] = resolved
        if binding.isTV && (folder == nil || binding.season != nil) {
            return await applySeasonOverlay(base: resolved, cacheKey: binding.key, season: season, apiKey: apiKey)
        }
        return resolved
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

    public static func extractSearchQuery(from filename: String) -> SearchQuery {
        if let arc = VideoFilenameMetadataParser.storyEpisode(filename) {
            return extractSearchQuery(from: arc.title + ".S01E01.mkv")
        }
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let parsed = VideoFilenameMetadataParser.parse(filename: filename)
        let isTV = normalizedSeasonName(stem).range(
            of: #"(?i)(?:S\d{1,2}E\d{1,3}|第\s*\d+\s*[集话季]|(?:^|[\s._-])EP?\d{1,3}\b|\bSeason\s*\d{1,2}\b|(?:^|[\s._-])S\d{1,2}(?:$|[\s._-]))"#,
            options: .regularExpression
        ) != nil

        var working = normalizedSeasonName(stem)
            .replacingOccurrences(of: #"(?i)(?<=\p{Han})(?=第\d+季|S\d{1,2}(?:E|$))"#, with: " ", options: .regularExpression)
        // 去掉中括号字幕组标签如 [Sailor字幕组] [97FEC6C9]
        if let bracketRegex = try? NSRegularExpression(pattern: #"\[[^\]]*\]|\([^\)]*\)|【[^】]*】"#) {
            let range = NSRange(working.startIndex..., in: working)
            working = bracketRegex.stringByReplacingMatches(in: working, range: range, withTemplate: " ")
        }
        // 在年份、季集编号或常见压制规格词处截断，仅保留干净片名
        let cutoffPattern = #"(?i)(?:^|[\s._-])(?:S\d{1,2}E\d{1,3}|S\d{1,2}|Season[ ._-]*\d{1,2}|第\s*\d+\s*[集话季]|EP?\d{1,3}|(?:19|20)\d{2}|4320p|2160p|1080[pi]|720p|480p|4k|uhd|web[ .-]?dl|webrip|blu[ .-]?ray|bdrip|remux|(?:8|10|12)bit|av1|dts[ .-]?hd|ddp\d*|hdr10\+?|hdr|dovi|dv|hevc|x265|h\.?265|x264|h\.?264|imax|atmos|truehd|dts|aac|flac|multi)\b.*"#
        if let cutoffRegex = try? NSRegularExpression(pattern: cutoffPattern) {
            let range = NSRange(working.startIndex..., in: working)
            working = cutoffRegex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
        }

        let cleaned = working
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—")))

        // A bracketed title can be the only usable text after release tags.
        let bracketTitle = stem.components(separatedBy: CharacterSet(charactersIn: "[]【】")).first { text in
            text.range(of: #"\p{Han}"#, options: .regularExpression) != nil &&
            text.range(of: #"字幕|压制|双语|中字|简繁|国配|高清"#, options: .regularExpression) == nil
        }
        let finalTitle = cleaned.isEmpty ? bracketTitle ?? parsed.cleanTitle : cleaned
        return SearchQuery(title: finalTitle, year: parsed.year, isTV: isTV)
    }

    public static func cacheKey(for query: SearchQuery) -> String {
        let raw = "\(query.title.lowercased())|\(query.year ?? "")|\(query.isTV ? "tv" : "movie")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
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

        let episodes = (record.episodes ?? []).map {
            VideoEpisodeMetadata(
                season: $0.season,
                episode: $0.episode,
                title: $0.title,
                overview: $0.overview,
                airDate: $0.airDate,
                runtimeText: $0.runtimeText,
                stillURLString: $0.stillURLString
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
            episodes: episodes
        )
    }

    private func saveToDisk(cacheKey: String, record: CachedTMDBRecord, backdrop: Data?, poster: Data?, logo: Data? = nil) {
        let dir = entryDirectory(for: cacheKey)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(record) {
            try? encoded.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
        if let backdrop, !backdrop.isEmpty {
            try? backdrop.write(to: dir.appendingPathComponent("backdrop.jpg"), options: .atomic)
        }
        if let poster, !poster.isEmpty {
            try? poster.write(to: dir.appendingPathComponent("poster.jpg"), options: .atomic)
        }
        if let logo, !logo.isEmpty {
            try? logo.write(to: dir.appendingPathComponent("logo.png"), options: .atomic)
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

        let episodeList: [VideoEpisodeMetadata] = (meta.videos ?? []).compactMap { v in
            let s = v.season ?? 1
            let e = v.episode ?? v.number ?? 0
            guard s > 0, e > 0 else { return nil }
            let rawTitle = (v.name?.isEmpty == false ? v.name : nil) ?? (v.title?.isEmpty == false ? v.title : nil) ?? "第 \(e) 集"
            return VideoEpisodeMetadata(
                season: s,
                episode: e,
                title: rawTitle,
                overview: v.overview?.isEmpty == true ? nil : v.overview,
                airDate: v.released,
                runtimeText: nil,
                stillURLString: v.thumbnail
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
            episodes: episodeList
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
        saveToDisk(cacheKey: cacheKey, record: record, backdrop: bd, poster: ps)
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
            episodes: episodes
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
                stillURLString: stillURL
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
        for actor in (decoded.credits?.cast ?? []).prefix(15) {
            castList.append(VideoCastMember(name: actor.name, role: actor.character ?? "演员", kind: .actor, profilePath: actor.profile_path))
        }
        for crew in (decoded.credits?.crew ?? []) {
            let job = crew.job?.lowercased() ?? ""
            if job == "director" {
                castList.append(VideoCastMember(name: crew.name, role: "导演", kind: .director, profilePath: crew.profile_path))
            } else if job == "writer" || job == "screenplay" {
                castList.append(VideoCastMember(name: crew.name, role: "编剧", kind: .writer, profilePath: crew.profile_path))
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
            posterPath: decoded.poster_path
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

    /// Merge only enumerated directories. This never connects to a share or initiates a scrape.
    public func rememberGallery(source: NetworkMediaSourceConfig, files: [VFSEntry], replacingDirectory: String? = nil, replaceAll: Bool = false, preservingFolders: [String] = []) throws {
        try Task.checkCancellation()
        guard !source.id.hasPrefix("ephemeral-") else { return }
        let key = GalleryTitle.key(source)
        let videos = files.filter { !$0.isDirectory && $0.isPlayableVideo && !$0.name.hasPrefix(".") }
        guard replaceAll || !videos.isEmpty || replacingDirectory != nil else { return }
        var index = try galleryIndex()
        var links = index[key] ?? [:]
        if replaceAll {
            links = preservingFolders.isEmpty ? [:] : links.filter { path, _ in
                preservingFolders.contains { path.hasPrefix($0 + "/") }
            }
        }
        if let replacingDirectory {
            let parent = replacingDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            links = links.filter { ($0.key as NSString).deletingLastPathComponent != parent }
        }
        for video in videos { links[video.relativePath] = video }
        if links == index[key] { return }
        index[key] = links
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: galleryURL, options: .atomic)
        cachedIndex = index
        parsedSources[key] = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: galleryURL.path)
    }

    private func galleryIndex() throws -> [String: [String: VFSEntry]] {
        if let cachedIndex { return cachedIndex }
        guard FileManager.default.fileExists(atPath: galleryURL.path) else { return [:] }
        let index = try JSONDecoder().decode([String: [String: VFSEntry]].self, from: Data(contentsOf: galleryURL))
        cachedIndex = index
        return index
    }

    public func gallery(sources: [NetworkMediaSourceConfig]) -> [GalleryTitle] {
        guard let index = try? galleryIndex() else { return [] }
        var result: [GalleryTitle] = []
        for source in sources {
            let key = GalleryTitle.key(source)
            guard let links = index[key] else { continue }
            var fallback: [String: SearchQuery] = [:]
            var records: [String: (CachedTMDBRecord, URL)] = [:]
            var shows: [String: [Int: [VFSEntry]]] = [:]
            var paths: [String: String] = [:]
            if parsedSources[key] == nil {
                parsedSources[key] = links.values.sorted { $0.relativePath < $1.relativePath }.map { file in
                    let query = Self.extractSearchQuery(from: VideoFilenameMetadataParser.metadataFilename(for: file))
                    let season = VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.season ?? 1
                    return ParsedVideo(file: file, query: query, season: season, key: Self.cacheKey(for: query))
                }
            }
            // Resolve manual matches and read fresh artwork on every refresh.
            for video in parsedSources[key] ?? [] {
                let file = video.file
                let query = video.query
                let binding = bindings[video.key + "#s" + String(video.season)] ?? bindings[video.key]
                let selected = binding?.season ?? video.season
                let cacheKey = binding?.key ?? video.key
                if let id = paths[cacheKey] {
                    let season = selected
                    if shows[id]?[-1] == nil { shows[id, default: [:]][season, default: []].append(file) }
                    continue
                }
                guard let record = loadRecord(cacheKey: cacheKey) else {
                    let id = key + ":pending:" + cacheKey
                    fallback[id] = query
                    paths[cacheKey] = id
                    let season = query.isTV ? selected : -1
                    shows[id, default: [:]][season, default: []].append(file)
                    continue
                }
                let tv = record.mediaType == "tv" || record.mediaType == "series"
                let identity = record.tmdbId > 0 ? String(record.tmdbId) : record.imdbId ?? cacheKey
                let id = key + (tv ? ":tv:" : ":movie:") + identity
                let season = tv ? selected : -1
                records[id] = (record, entryDirectory(for: cacheKey))
                paths[cacheKey] = id
                shows[id, default: [:]][season, default: []].append(file)
            }
            for (id, var seasons) in shows {
                if let query = fallback[id] {
                    let sorted = seasons.mapValues { $0.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
                    result.append(GalleryTitle(id: id, sourceKey: key, title: query.title, year: query.year, genres: [],
                        poster: nil, backdrop: nil, added: source.createdAt, seasons: sorted))
                    continue
                }
                guard let (record, dir) = records[id] else { continue }
                func image(_ name: String) -> URL? {
                    let url = dir.appendingPathComponent(name)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                for n in Array(seasons.keys) {
                    seasons[n]?.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
                let choice = cacheLanguage(MediaLanguage.metadata.selection)
                let translated = localText(record, dir, choice)
                let title = translated?.title ?? (choice == "original" ? record.originalTitle : nil) ?? record.displayTitle
                let artwork = cacheLanguage(MediaLanguage.artwork.selection)
                let custom = artwork == "auto" ? nil : image(variant(record, dir, artwork, "jpg").lastPathComponent)
                let poster = custom ?? image("poster.jpg") ?? seasons.keys.sorted().compactMap { image("seasons/s\($0)/poster.jpg") }.first
                result.append(GalleryTitle(id: id, sourceKey: key, title: title, originalTitle: record.originalTitle, year: record.year,
                    genres: translated?.genres ?? record.genres, poster: poster ?? image("backdrop.jpg"), backdrop: image("backdrop.jpg"), added: record.cachedAt, seasons: seasons))
            }
        }
        return result.sorted { $0.added == $1.added ? $0.id < $1.id : $0.added > $1.added }
    }
}
