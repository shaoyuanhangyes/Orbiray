import Foundation
import VFSKit

/// 按片维度的持久化标志：待看清单（Watchlist）、收藏（Favorites）与继续观看隐藏时间戳。
public struct TitleUserFlags: Codable, Equatable, Sendable {
    public var bookmarked: Bool
    public var favorited: Bool
    public var continueWatchingDismissedAt: Date?
    public var updated: Date

    public init(
        bookmarked: Bool = false,
        favorited: Bool = false,
        continueWatchingDismissedAt: Date? = nil,
        updated: Date = Date()
    ) {
        self.bookmarked = bookmarked
        self.favorited = favorited
        self.continueWatchingDismissedAt = continueWatchingDismissedAt
        self.updated = updated
    }

    public var isEmpty: Bool { !bookmarked && !favorited && continueWatchingDismissedAt == nil }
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

    public struct LogicalSlot: Sendable {
        public let season: Int
        public let variants: [VFSEntry]
        public var primary: VFSEntry { variants[0] }
    }

    public static func orderedSlots(for title: GalleryTitle) -> [LogicalSlot] {
        title.seasonNumbers.flatMap { season in
            title.logicalEpisodeGroups(inSeason: season).compactMap { variants in
                guard !variants.isEmpty else { return nil }
                return LogicalSlot(season: season, variants: variants)
            }
        }
    }

    public static func orderedEpisodes(for title: GalleryTitle) -> [(season: Int, entry: VFSEntry)] {
        title.seasonNumbers.flatMap { season in
            (title.seasons[season] ?? []).map { (season, $0) }
        }
    }

    /// 统计某部剧集（或单季）中尚未看完的逻辑集数（同一集的多画质版本只计 1 集，任意共享进度版本看完即视为该集已看）。
    public static func unwatchedLogicalCount(
        for title: GalleryTitle,
        inSeason season: Int,
        threshold: Double = 0.90,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> Int {
        title.logicalEpisodeGroups(inSeason: season).filter { variants in
            !isSlotCompleted(variants: variants, threshold: threshold, progress: progress)
        }.count
    }

    private static let visualOnlyEditionKeys: Set<String> = ["imax", "open_matte", "remastered", "bw", "3d"]

    private static func editionGroupKey(for parsed: VideoFilenameMetadataParser.Parsed) -> String {
        guard let key = parsed.editionCanonicalKey, !key.isEmpty else { return "__default__" }
        return visualOnlyEditionKeys.contains(key) ? "__default__" : key
    }

    private static func isBucketCompleted(
        _ bucket: [(entry: VFSEntry, rec: EpisodeProgressSnapshot?)],
        threshold: Double
    ) -> Bool {
        let recorded = bucket.compactMap(\.rec)
        guard let latest = recorded.max(by: { $0.updated < $1.updated }) else { return false }
        return latest.isCompleted(threshold: threshold)
    }

    private static func isSlotCompleted(
        variants: [VFSEntry],
        threshold: Double,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> Bool {
        guard !variants.isEmpty else { return false }
        // 按剪辑版（editionGroupKey）分组，每组内再按分段号（partNumber）分桶：
        // - 单个分段桶是否完成 = 该桶内按 updated 最新一条记录满足 isCompleted（自动处理同清晰度重看/显式未看墓碑）；
        // - 单个剪辑版是否完成 = 单文件完整版桶（partBucket == 0）已完成，或所有分盘桶（partBucket > 0）均已完成；
        // - 槽位是否完成 = 至少有一个完整剪辑版已完成。
        var editions: [String: [Int: [(entry: VFSEntry, rec: EpisodeProgressSnapshot?)]]] = [:]
        for entry in variants {
            let parsed = VideoFilenameMetadataParser.parse(filename: entry.name)
            let editionKey = editionGroupKey(for: parsed)
            let partBucket = parsed.partNumber ?? 0
            editions[editionKey, default: [:]][partBucket, default: []].append((entry, progress(entry)))
        }

        for partMap in editions.values {
            guard !partMap.isEmpty else { continue }
            if let wholeBucket = partMap[0], isBucketCompleted(wholeBucket, threshold: threshold) {
                return true
            }
            let splitBuckets = partMap.filter { $0.key > 0 }
            if !splitBuckets.isEmpty && splitBuckets.values.allSatisfy({ isBucketCompleted($0, threshold: threshold) }) {
                return true
            }
        }
        return false
    }

    /// 单趟汇总一部影片/剧集的续播状态、各季未看逻辑集数与进度条比例，避免主线程对同一影片重复做 3 次全量正则分组。
    public struct TitleWatchingSummary: Sendable {
        public let overall: Recommendation?
        public let perSeasonUnwatched: [Int: Int]
        public let perSeasonWatching: [Int: Double]
        public let totalUnwatched: Int
        public let isWatched: Bool
        public let watchedSeasons: Set<Int>
    }

    public static func summarize(
        for title: GalleryTitle,
        threshold: Double = 0.90,
        hasAnyProgress: Bool,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> TitleWatchingSummary {
        // 零观看记录快路径：直接读取预计算的每季逻辑集数，O(1) 返回（零正则、零哈希）。
        if !hasAnyProgress {
            guard title.isSeries else {
                return TitleWatchingSummary(
                    overall: nil,
                    perSeasonUnwatched: [:],
                    perSeasonWatching: [:],
                    totalUnwatched: 0,
                    isWatched: false,
                    watchedSeasons: []
                )
            }
            var perSeason: [Int: Int] = Dictionary(minimumCapacity: title.seasons.count)
            var total = 0
            for seasonNum in title.seasonNumbers {
                let count = title.logicalEpisodeCount(inSeason: seasonNum)
                if count > 0 {
                    perSeason[seasonNum] = count
                    total += count
                }
            }
            return TitleWatchingSummary(
                overall: nil,
                perSeasonUnwatched: perSeason,
                perSeasonWatching: [:],
                totalUnwatched: total,
                isWatched: false,
                watchedSeasons: []
            )
        }

        let slots = orderedSlots(for: title)
        let overall = resolveFromSlots(slots, isSeries: title.isSeries, threshold: threshold, progress: progress)
        guard title.isSeries else {
            let movieWatched = !slots.isEmpty && slots.allSatisfy {
                isSlotCompleted(variants: $0.variants, threshold: threshold, progress: progress)
            }
            return TitleWatchingSummary(
                overall: overall,
                perSeasonUnwatched: [:],
                perSeasonWatching: [:],
                totalUnwatched: 0,
                isWatched: movieWatched,
                watchedSeasons: []
            )
        }

        var slotsBySeason: [Int: [LogicalSlot]] = Dictionary(minimumCapacity: title.seasons.count)
        for slot in slots {
            slotsBySeason[slot.season, default: []].append(slot)
        }
        var perSeasonUnwatched: [Int: Int] = Dictionary(minimumCapacity: slotsBySeason.count)
        var perSeasonWatching: [Int: Double] = [:]
        var watchedSeasons: Set<Int> = []
        var totalRemaining = 0
        for seasonNum in title.seasonNumbers {
            guard let seasonSlots = slotsBySeason[seasonNum], !seasonSlots.isEmpty else { continue }
            var remaining = 0
            for slot in seasonSlots where !isSlotCompleted(variants: slot.variants, threshold: threshold, progress: progress) {
                remaining += 1
            }
            if remaining > 0 {
                perSeasonUnwatched[seasonNum] = remaining
                totalRemaining += remaining
            } else {
                watchedSeasons.insert(seasonNum)
            }
            if let rec = resolveFromSlots(seasonSlots, isSeries: true, threshold: threshold, progress: progress),
               rec.isContinueWatching, let fraction = rec.progressFraction {
                perSeasonWatching[seasonNum] = fraction
            }
        }
        return TitleWatchingSummary(
            overall: overall,
            perSeasonUnwatched: perSeasonUnwatched,
            perSeasonWatching: perSeasonWatching,
            totalUnwatched: totalRemaining,
            isWatched: !slots.isEmpty && totalRemaining == 0,
            watchedSeasons: watchedSeasons
        )
    }

    public static func resolve(
        for title: GalleryTitle,
        threshold: Double = 0.90,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> Recommendation? {
        resolveFromSlots(orderedSlots(for: title), isSeries: title.isSeries, threshold: threshold, progress: progress)
    }

    private static func resolveFromSlots(
        _ slots: [LogicalSlot],
        isSeries: Bool,
        threshold: Double,
        progress: (VFSEntry) -> EpisodeProgressSnapshot?
    ) -> Recommendation? {
        guard let firstSlot = slots.first else { return nil }

        // 在所有逻辑槽位中按共享进度桶（editionKey + partBucket）先取每个桶的最新记录：
        // 若某桶最新记录为 isDeleted == true，则该桶被显式清除，不再拿同桶旧完成记录驱动续播。
        var latestHit: (slotIdx: Int, season: Int, entry: VFSEntry, rec: EpisodeProgressSnapshot)?
        for (slotIdx, slot) in slots.enumerated() {
            var bucketLatest: [String: (entry: VFSEntry, rec: EpisodeProgressSnapshot)] = [:]
            for entry in slot.variants {
                guard let rec = progress(entry) else { continue }
                let parsed = VideoFilenameMetadataParser.parse(filename: entry.name)
                let bucketKey = "\(editionGroupKey(for: parsed))#\(parsed.partNumber ?? 0)"
                if let existing = bucketLatest[bucketKey] {
                    if rec.updated > existing.rec.updated {
                        bucketLatest[bucketKey] = (entry, rec)
                    }
                } else {
                    bucketLatest[bucketKey] = (entry, rec)
                }
            }
            for item in bucketLatest.values where item.rec.hasActiveProgress {
                if latestHit == nil || item.rec.updated > latestHit!.rec.updated {
                    latestHit = (slotIdx, slot.season, item.entry, item.rec)
                }
            }
        }

        guard let latest = latestHit else {
            return Recommendation(
                season: firstSlot.season,
                entry: firstSlot.primary,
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

        // 同槽位多段分盘（电影或剧集单集 Part 1 / CD1 播完）：
        // 严格在同一剪辑版内按 partNumber 升序找到下一个整个分段桶未完成的最小分段，避免跨剪辑版或按体积跳盘。
        let currentVariants = slots[latest.slotIdx].variants
        let latestParsed = VideoFilenameMetadataParser.parse(filename: latest.entry.name)
        if let currentPart = latestParsed.partNumber {
            let targetEdition = editionGroupKey(for: latestParsed)
            var nextPartBuckets: [Int: [(entry: VFSEntry, rec: EpisodeProgressSnapshot?)]] = [:]
            for candidate in currentVariants {
                let p = VideoFilenameMetadataParser.parse(filename: candidate.name)
                guard editionGroupKey(for: p) == targetEdition,
                      let partNum = p.partNumber, partNum > currentPart else { continue }
                nextPartBuckets[partNum, default: []].append((candidate, progress(candidate)))
            }
            for partNum in nextPartBuckets.keys.sorted() {
                guard let bucket = nextPartBuckets[partNum],
                      !isBucketCompleted(bucket, threshold: threshold) else { continue }
                let chosen = bucket.first(where: {
                    guard let rec = $0.rec else { return false }
                    return rec.hasActiveProgress && !rec.isCompleted(threshold: threshold)
                })?.entry ?? VideoFilenameMetadataParser.sortVersions(bucket.map(\.entry)).first ?? bucket[0].entry
                let nextRec = progress(chosen)
                let fraction: Double
                if let nextRec, nextRec.hasActiveProgress, !nextRec.isCompleted(threshold: threshold) {
                    fraction = nextRec.duration > 0 ? min(max(nextRec.seconds / nextRec.duration, 0.01), 0.99) : 0.01
                } else {
                    fraction = 0.01
                }
                return Recommendation(
                    season: latest.season,
                    entry: chosen,
                    isContinueWatching: true,
                    progressFraction: fraction,
                    lastUpdated: latest.rec.updated
                )
            }
        }

        if !isSeries {
            return Recommendation(
                season: latest.season,
                entry: latest.entry,
                isContinueWatching: false,
                progressFraction: nil,
                lastUpdated: latest.rec.updated
            )
        }

        // 电视剧已播完当前集：跳过同一集的其他清晰度版本，直接寻找后方第一个未看的逻辑集（支持跨季）。
        if latest.slotIdx + 1 < slots.count,
           let nextSlot = slots[(latest.slotIdx + 1)...].first(where: { slot in
               !isSlotCompleted(variants: slot.variants, threshold: threshold, progress: progress)
           }) {
            let chosenEntry = nextSlot.variants.first(where: {
                guard let rec = progress($0) else { return false }
                return rec.hasActiveProgress && !rec.isCompleted(threshold: threshold)
            }) ?? nextSlot.primary
            let nextProgress = progress(chosenEntry)
            let fraction: Double
            if let nextProgress, nextProgress.hasActiveProgress, !nextProgress.isCompleted(threshold: threshold) {
                fraction = nextProgress.duration > 0
                    ? min(max(nextProgress.seconds / nextProgress.duration, 0.01), 0.99)
                    : 0.01
            } else {
                fraction = 0.01
            }
            return Recommendation(
                season: nextSlot.season,
                entry: chosenEntry,
                isContinueWatching: true,
                progressFraction: fraction,
                lastUpdated: latest.rec.updated
            )
        }

        // 后方均已看（含逆序全部标已看或全剧末集已播完）-> 检查前方是否仍有未看逻辑集。
        if isSeries,
           let firstUnwatched = slots.first(where: { slot in
               !isSlotCompleted(variants: slot.variants, threshold: threshold, progress: progress)
           }) {
            return Recommendation(
                season: firstUnwatched.season,
                entry: firstUnwatched.primary,
                isContinueWatching: false,
                progressFraction: nil,
                lastUpdated: latest.rec.updated
            )
        }

        return Recommendation(
            season: firstSlot.season,
            entry: firstSlot.primary,
            isContinueWatching: false,
            progressFraction: nil,
            lastUpdated: latest.rec.updated
        )
    }

    /// 给定当前播放文件，在完整跨季列表中寻找下一集（自动跳过同一季同一集的其他清晰度/压制版本）。
    public static func nextEpisode(after current: VFSEntry, in files: [VFSEntry]) -> VFSEntry? {
        guard let idx = files.firstIndex(where: { $0.id == current.id || $0.relativePath == current.relativePath }),
              idx + 1 < files.count else {
            return nil
        }
        let currentSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: current)
        for candidate in files[(idx + 1)...] {
            if let currentSE,
               let candSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: candidate),
               currentSE.season == candSE.season && currentSE.episode == candSE.episode {
                continue
            }
            return candidate
        }
        return nil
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
