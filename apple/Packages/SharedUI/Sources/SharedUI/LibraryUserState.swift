import Foundation
import VFSKit

/// 按片维度的持久化标志：待看清单（Watchlist）与收藏（Favorites）。
public struct TitleUserFlags: Codable, Equatable, Sendable {
    public var bookmarked: Bool
    public var favorited: Bool
    public var updated: Date

    public init(bookmarked: Bool = false, favorited: Bool = false, updated: Date = Date()) {
        self.bookmarked = bookmarked
        self.favorited = favorited
        self.updated = updated
    }

    public var isEmpty: Bool { !bookmarked && !favorited }
}

/// 统一的单集/电影播放进度快照（兼容 local-progress.json 结构，并支持取消已看/清除进度的删除墓碑时间戳）。
public struct EpisodeProgressSnapshot: Codable, Equatable, Sendable {
    public var seconds: Double
    public var duration: Double
    public var updated: Date
    /// 为 `true` 表示用户显式清除了进度或标记为未看；保留时间戳以防多设备合并时被旧的已看记录复活。
    public var isDeleted: Bool

    public init(seconds: Double, duration: Double, updated: Date = Date(), isDeleted: Bool = false) {
        self.seconds = seconds
        self.duration = duration
        self.updated = updated
        self.isDeleted = isDeleted
    }

    public static func cleared(at date: Date = Date()) -> EpisodeProgressSnapshot {
        EpisodeProgressSnapshot(seconds: 0, duration: 0, updated: date, isDeleted: true)
    }

    private enum CodingKeys: String, CodingKey {
        case seconds, duration, updated, isDeleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.seconds = try c.decode(Double.self, forKey: .seconds)
        self.duration = try c.decode(Double.self, forKey: .duration)
        self.updated = try c.decode(Date.self, forKey: .updated)
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }

    public func isCompleted(threshold: Double = 0.90) -> Bool {
        guard !isDeleted else { return false }
        return duration > 0 && seconds / duration >= threshold
    }

    public var hasActiveProgress: Bool {
        !isDeleted && seconds > 0
    }
}

/// 详情页与列表通用的离线下载状态摘要（不耦合具体下载器实现，tvOS 返回 nil 隐藏入口）。
public enum OfflineBadgeState: Equatable, Sendable {
    case notDownloaded
    case queued
    case downloading(progress: Double)
    case paused(progress: Double)
    case completed
    case failed(String)
}

/// 三端统一的“接着看 / 下一集（含跨季）”推导器：
/// 首页继续观看、首页点播与详情页默认选季/选集全部共用同一规则。
public enum NextEpisodeResolver {
    public struct Recommendation: Equatable, Sendable {
        public let season: Int
        public let entry: VFSEntry
        /// 是否应出现在首页「继续观看」中（未播完当前集，或播完非末集后的下一集）。
        public let isContinueWatching: Bool
        /// 用于首页进度条展示（0...1）；播完非末集待看下一集时若下一集未开播则给一个极小正值保留卡片。
        public let progressFraction: Double?
        /// 最近一次有效观看时间，用于继续观看排序。
        public let lastUpdated: Date?

        public init(
            season: Int,
            entry: VFSEntry,
            isContinueWatching: Bool,
            progressFraction: Double?,
            lastUpdated: Date?
        ) {
            self.season = season
            self.entry = entry
            self.isContinueWatching = isContinueWatching
            self.progressFraction = progressFraction
            self.lastUpdated = lastUpdated
        }
    }

    public static func orderedEpisodes(for title: GalleryTitle) -> [(season: Int, entry: VFSEntry)] {
        title.seasonNumbers.flatMap { season in
            (title.seasons[season] ?? []).map { (season, $0) }
        }
    }

    public static func resolve(
        for title: GalleryTitle,
        threshold: Double = 0.90,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> Recommendation? {
        let ordered = orderedEpisodes(for: title)
        guard let first = ordered.first else { return nil }

        let latest = ordered.enumerated().compactMap { idx, item -> (idx: Int, season: Int, entry: VFSEntry, rec: EpisodeProgressSnapshot)? in
            guard let rec = progress(item.entry), rec.hasActiveProgress else { return nil }
            return (idx, item.season, item.entry, rec)
        }.max { $0.rec.updated < $1.rec.updated }

        guard let latest else {
            return Recommendation(
                season: first.season,
                entry: first.entry,
                isContinueWatching: false,
                progressFraction: nil,
                lastUpdated: nil
            )
        }

        if !latest.rec.isCompleted(threshold: threshold) {
            let fraction = latest.rec.duration > 0 ? min(max(latest.rec.seconds / latest.rec.duration, 0), 1) : 0.01
            return Recommendation(
                season: latest.season,
                entry: latest.entry,
                isContinueWatching: true,
                progressFraction: fraction,
                lastUpdated: latest.rec.updated
            )
        }

        // 已播完当前集：跳过所有已看集，寻找后方第一个未看集（支持跨季）。
        if latest.idx + 1 < ordered.count,
           let nextUnwatched = ordered[(latest.idx + 1)...].first(where: { item in
               guard let rec = progress(item.entry) else { return true }
               return !rec.isCompleted(threshold: threshold)
           }) {
            let nextProgress = progress(nextUnwatched.entry)
            let fraction: Double
            if let nextProgress, nextProgress.hasActiveProgress, !nextProgress.isCompleted(threshold: threshold) {
                fraction = nextProgress.duration > 0
                    ? min(max(nextProgress.seconds / nextProgress.duration, 0.01), 0.99)
                    : 0.01
            } else {
                fraction = 0.01
            }
            return Recommendation(
                season: nextUnwatched.season,
                entry: nextUnwatched.entry,
                isContinueWatching: true,
                progressFraction: fraction,
                lastUpdated: latest.rec.updated
            )
        }

        // 后方均已看（含逆序全部标已看或全剧末集已播完）-> 检查是否仍有未看集：
        // 若全部剧集均已看完则从「继续观看」移除；若前方仍有未看集则不再以已看末集作为继续观看，详情定位到第一条未看集。
        if title.isSeries,
           let firstUnwatched = ordered.first(where: { item in
               guard let rec = progress(item.entry) else { return true }
               return !rec.isCompleted(threshold: threshold)
           }) {
            return Recommendation(
                season: firstUnwatched.season,
                entry: firstUnwatched.entry,
                isContinueWatching: false,
                progressFraction: nil,
                lastUpdated: latest.rec.updated
            )
        }

        return Recommendation(
            season: first.season,
            entry: first.entry,
            isContinueWatching: false,
            progressFraction: nil,
            lastUpdated: latest.rec.updated
        )
    }

    /// 给定当前播放文件，在完整跨季列表中寻找下一集。
    public static func nextEpisode(after current: VFSEntry, in files: [VFSEntry]) -> VFSEntry? {
        guard let idx = files.firstIndex(where: { $0.id == current.id || $0.relativePath == current.relativePath }),
              idx + 1 < files.count else {
            return nil
        }
        return files[idx + 1]
    }

    /// 判断两个视频条目是否属于同一部剧集（用于限制播完自动连播仅在同剧集之间触发，绝不误播同目录不同电影）。
    public static func isSameSeriesEpisode(_ a: VFSEntry, _ b: VFSEntry) -> Bool {
        guard a.relativePath != b.relativePath else { return false }
        let seA = VideoFilenameMetadataParser.extractSeasonEpisode(from: a)
        let seB = VideoFilenameMetadataParser.extractSeasonEpisode(from: b)
        guard seA != nil, seB != nil else { return false }

        let nameA = TMDBMetadataCacheService.extractSearchQuery(from: VideoFilenameMetadataParser.metadataFilename(for: a))
            .title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nameB = TMDBMetadataCacheService.extractSearchQuery(from: VideoFilenameMetadataParser.metadataFilename(for: b))
            .title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !nameA.isEmpty && !nameB.isEmpty {
            return nameA == nameB
        }
        let dirA = (a.relativePath as NSString).deletingLastPathComponent.lowercased()
        let dirB = (b.relativePath as NSString).deletingLastPathComponent.lowercased()
        return !dirA.isEmpty && dirA == dirB
    }
}
