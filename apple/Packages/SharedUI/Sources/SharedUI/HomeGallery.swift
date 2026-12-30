import CorePlayer
import Foundation
import CryptoKit
import VFSKit
import SwiftUI

public struct GallerySeasonInfo: Sendable, Hashable {
    public let season: Int
    public let poster: URL?
    public let year: String?

    public init(season: Int, poster: URL? = nil, year: String? = nil) {
        self.season = season
        self.poster = poster
        self.year = year
    }
}

/// Paths stay on this device and are scoped to the saved source and its root.
public struct GalleryTitle: Identifiable, Sendable, Hashable {
    public let id: String
    public let sourceKey: String
    public let title: String
    public var originalTitle: String?
    public let year: String?
    public let genres: [String]
    public let poster: URL?
    public let backdrop: URL?
    public let added: Date
    public let seasons: [Int: [VFSEntry]]
    public let seasonInfos: [Int: GallerySeasonInfo]
    /// 预计算的每季逻辑集数（已折叠同集多版本），供首页角标与进度统计 O(1) 读取，避免主线程重复正则解析。
    public let seasonLogicalCounts: [Int: Int]
    public let rating: Double?
    public let contentRating: String?
    public let castNames: [String]
    public let collectionId: Int?
    public let collectionName: String?

    public init(
        id: String,
        sourceKey: String,
        title: String,
        originalTitle: String? = nil,
        year: String?,
        genres: [String],
        poster: URL?,
        backdrop: URL?,
        added: Date,
        seasons: [Int: [VFSEntry]],
        seasonInfos: [Int: GallerySeasonInfo] = [:],
        seasonLogicalCounts: [Int: Int] = [:],
        rating: Double? = nil,
        contentRating: String? = nil,
        castNames: [String] = [],
        collectionId: Int? = nil,
        collectionName: String? = nil
    ) {
        self.id = id
        self.sourceKey = sourceKey
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.genres = genres
        self.poster = poster
        self.backdrop = backdrop
        self.added = added
        self.seasons = seasons
        self.seasonInfos = seasonInfos
        self.seasonLogicalCounts = seasonLogicalCounts
        self.rating = rating
        self.contentRating = contentRating
        self.castNames = castNames
        self.collectionId = collectionId
        self.collectionName = collectionName
    }

    public var numericYear: Int? {
        guard let raw = year?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count >= 4, let y = Int(raw.prefix(4)), (1880...2199).contains(y) else { return nil }
        return y
    }

    public var releaseDecade: String? {
        guard let y = numericYear else { return nil }
        return "\((y / 10) * 10)s"
    }

    public var allVideoEntries: [VFSEntry] {
        seasons.values.flatMap { $0 }
    }

    public var detectedResolutionTags: Set<String> {
        var tags = Set<String>()
        for entry in allVideoEntries {
            if let res = VideoFilenameMetadataParser.parse(filename: entry.name).resolution {
                tags.insert(res.uppercased())
            }
        }
        return tags
    }

    public var detectedHDRTags: Set<String> {
        var tags = Set<String>()
        for entry in allVideoEntries {
            if let hdr = VideoFilenameMetadataParser.parse(filename: entry.name).hdrTag {
                tags.insert(hdr.uppercased())
            }
        }
        return tags
    }

    public var detectedAudioTags: Set<String> {
        var tags = Set<String>()
        for entry in allVideoEntries {
            let lower = entry.name.lowercased()
            if lower.contains("atmos") { tags.insert("Atmos") }
            if lower.contains("truehd") { tags.insert("TrueHD") }
            if lower.contains("dts-hd") || lower.contains("dtshd") || lower.contains("dts.hd") || lower.contains("dts-x") || lower.contains("dts:x") {
                tags.insert("DTS-HD")
            } else if lower.range(of: #"(?:^|[^a-z0-9])dts(?:[^a-z0-9]|$)"#, options: .regularExpression) != nil {
                tags.insert("DTS")
            }
            if lower.contains("7.1") || lower.contains("8ch") { tags.insert("7.1") }
            else if lower.contains("5.1") || lower.contains("6ch") { tags.insert("5.1") }
        }
        return tags
    }

    public var seasonNumbers: [Int] { seasons.keys.sorted() }
    public var isSeries: Bool { !seasons.keys.contains(-1) }

    public func logicalEpisodeCount(inSeason season: Int) -> Int {
        if let precomputed = seasonLogicalCounts[season] {
            return precomputed
        }
        return logicalEpisodeGroups(inSeason: season).count
    }

    /// 将指定季（或电影）的原始文件按“逻辑集/片”分组：同电影或同集号的多个版本折叠为同一组，并按画质/分段顺序排好默认版本。
    public func logicalEpisodeGroups(inSeason season: Int) -> [[VFSEntry]] {
        let files = seasons[season] ?? []
        guard !files.isEmpty else { return [] }
        if !isSeries || season == -1 {
            return [VideoFilenameMetadataParser.sortVersions(files)]
        }
        var byEpisode: [Int: [VFSEntry]] = [:]
        var episodeOrder: [Int] = []
        var unparsed: [VFSEntry] = []
        for file in files {
            if let ep = VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.episode {
                if byEpisode[ep] == nil { episodeOrder.append(ep) }
                byEpisode[ep, default: []].append(file)
            } else {
                unparsed.append(file)
            }
        }
        var groups: [[VFSEntry]] = episodeOrder.sorted().compactMap { ep in
            guard let variants = byEpisode[ep], !variants.isEmpty else { return nil }
            return VideoFilenameMetadataParser.sortVersions(variants)
        }
        for file in unparsed {
            groups.append([file])
        }
        return groups
    }

    /// 返回指定季的代表剧集列表（每集仅保留 1 个主版本，供连播队列与未看集数统计复用）。
    public func representativeEpisodes(inSeason season: Int, preferring preferredEntry: VFSEntry? = nil) -> [VFSEntry] {
        logicalEpisodeGroups(inSeason: season).compactMap { group in
            if let preferredEntry, group.contains(where: { $0.relativePath == preferredEntry.relativePath }) {
                return preferredEntry
            }
            return group.first
        }
    }

    /// 返回与 `entry` 对应的全部可选版本（电影返回该片所有版本，电视剧返回同季同集号的所有版本）。
    public func versions(for entry: VFSEntry, inSeason season: Int? = nil) -> [VFSEntry] {
        if !isSeries {
            let all = VideoFilenameMetadataParser.sortVersions(seasons[-1] ?? [entry])
            return all.isEmpty ? [entry] : all
        }
        let targetSeason = season ?? seasons.first(where: { $0.value.contains(where: { $0.relativePath == entry.relativePath }) })?.key
        guard let targetSeason else { return [entry] }
        let groups = logicalEpisodeGroups(inSeason: targetSeason)
        if let matched = groups.first(where: { $0.contains(where: { $0.relativePath == entry.relativePath }) }) {
            return matched
        }
        return [entry]
    }

    public func posterURL(forSeason season: Int) -> URL? {
        seasonInfos[season]?.poster ?? poster
    }

    public func yearText(forSeason season: Int) -> String? {
        if let seasonYear = seasonInfos[season]?.year, !seasonYear.isEmpty {
            return seasonYear
        }
        return season == 1 ? year : nil
    }

    public static func seasonLabel(_ season: Int) -> String {
        season == 0 ? uiText("特别篇", "Specials") : uiText("第 \(season) 季", "Season \(season)")
    }

    private static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)

    public static func key(_ source: NetworkMediaSourceConfig) -> String {
        let parts = [source.id, source.protocolKind.rawValue, source.host, String(source.port ?? 0),
                     source.shareName, source.rootPath, source.username, source.domain ?? ""]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexTable[Int(byte >> 4)])
            out.append(hexTable[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// 指向某部影片或电视剧具体某一季的导航/播放选择项。
public struct GallerySelection: Identifiable, Sendable, Hashable {
    public let title: GalleryTitle
    public let season: Int?

    public var id: String {
        if let season {
            return "\(title.id)#s\(season)"
        }
        return title.id
    }

    public init(title: GalleryTitle, season: Int? = nil) {
        self.title = title
        self.season = season
    }
}

/// 主屏幕与搜索页海报展示项：电影保持 1 张卡片，电视剧按季拆分为每季 1 张独立海报卡片。
public struct GalleryDisplayItem: Identifiable, Sendable, Hashable {
    public let title: GalleryTitle
    /// 电视剧对应的季号；电影为 `nil`。
    public let season: Int?

    public var id: String {
        if let season {
            return "\(title.id)#s\(season)"
        }
        return title.id
    }

    public init(title: GalleryTitle, season: Int? = nil) {
        self.title = title
        self.season = season
    }

    public var isSeries: Bool { title.isSeries && season != nil }

    public var poster: URL? {
        if let season {
            return title.posterURL(forSeason: season)
        }
        return title.poster
    }

    public var backdrop: URL? { title.backdrop ?? poster }

    public var year: String? {
        if let season {
            return title.yearText(forSeason: season)
        }
        return title.year
    }

    public var caption: String {
        if let season {
            let label = GalleryTitle.seasonLabel(season)
            if let y = year, !y.isEmpty {
                return "\(label) · \(y)"
            }
            return label
        }
        return title.year ?? uiText("电影", "Movie")
    }

    public var episodes: [VFSEntry] {
        if let season {
            return title.seasons[season] ?? []
        }
        return title.seasonNumbers.flatMap { title.seasons[$0] ?? [] }
    }

    public var selection: GallerySelection {
        GallerySelection(title: title, season: season)
    }

    /// 将影片列表展开为展示卡片：电影保持 1 项，电视剧按季号升序拆分为每季 1 项。
    public static func expand(_ titles: [GalleryTitle]) -> [GalleryDisplayItem] {
        titles.flatMap { title -> [GalleryDisplayItem] in
            guard title.isSeries else {
                return [GalleryDisplayItem(title: title, season: nil)]
            }
            let seasons = title.seasonNumbers
            guard !seasons.isEmpty else {
                return [GalleryDisplayItem(title: title, season: nil)]
            }
            return seasons.map { GalleryDisplayItem(title: title, season: $0) }
        }
    }

    /// 供三端搜索页共用的过滤与排序逻辑：搜索剧集片名/原名/类型/演职员/文件名（含未刮削条目），剧集返回全部季度海报卡片。
    public static func search(in titles: [GalleryTitle], query rawQuery: String, sort: Int) -> [GalleryDisplayItem] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = expand(titles)
        let isSpecificEpisodeQuery: Bool = {
            guard !query.isEmpty else { return false }
            return query.range(of: #"(?i)(?:s\d{1,2}\s*e\d{1,3}|s\d{1,2}\b|season\s*\d{1,2}|第\s*\d{1,2}\s*季)"#, options: .regularExpression) != nil
        }()
        let filtered = expanded.filter { item in
            if query.isEmpty { return item.poster != nil }
            let titleMatches = item.title.title.localizedStandardContains(query)
                || item.title.originalTitle?.localizedStandardContains(query) == true
                || item.title.genres.contains { $0.localizedStandardContains(query) }
                || item.title.castNames.contains { $0.localizedStandardContains(query) }
                || item.title.collectionName?.localizedStandardContains(query) == true
            if titleMatches { return true }
            if item.caption.localizedStandardContains(query) { return true }
            if item.episodes.contains(where: { $0.name.localizedStandardContains(query) }) { return true }
            if !isSpecificEpisodeQuery {
                return item.title.seasons.values.joined().contains { $0.name.localizedStandardContains(query) }
            }
            return false
        }
        let normalizedYear: (GalleryDisplayItem) -> Int? = { item in
            guard let raw = (item.year ?? item.title.year)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.count >= 4, let y = Int(raw.prefix(4)), (1800...2199).contains(y) else { return nil }
            return y
        }
        let tieBreak: (GalleryDisplayItem, GalleryDisplayItem) -> Bool = { lhs, rhs in
            if (lhs.poster != nil) != (rhs.poster != nil) {
                return lhs.poster != nil
            }
            let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return (lhs.season ?? -1) < (rhs.season ?? -1)
        }
        switch sort {
        case 1:
            return filtered.sorted { lhs, rhs in
                switch (normalizedYear(lhs), normalizedYear(rhs)) {
                case let (ly?, ry?) where ly != ry: return ly > ry
                case (_?, nil): return true
                case (nil, _?): return false
                default: return tieBreak(lhs, rhs)
                }
            }
        case 2:
            return filtered.sorted { lhs, rhs in
                switch (normalizedYear(lhs), normalizedYear(rhs)) {
                case let (ly?, ry?) where ly != ry: return ly < ry
                case (_?, nil): return true
                case (nil, _?): return false
                default: return tieBreak(lhs, rhs)
                }
            }
        case 3:
            return filtered.sorted { lhs, rhs in
                let lr = lhs.title.rating ?? -1
                let rr = rhs.title.rating ?? -1
                if abs(lr - rr) > 0.01 { return lr > rr }
                return tieBreak(lhs, rhs)
            }
        default:
            return filtered.sorted { lhs, rhs in
                if (lhs.poster != nil) != (rhs.poster != nil) {
                    return lhs.poster != nil
                }
                return lhs.title.added > rhs.title.added
            }
        }
    }
}

public struct GalleryDetail: View {
    public let item: GalleryTitle
    let onBack: (() -> Void)?
    let play: (VFSEntry) async -> Bool
    let playFromBeginning: ((VFSEntry) async -> Bool)?
    let load: (VFSEntry) async -> VideoEntryDetailMetadata?
    let still: (VFSEntry, Int, Int, String?, String?) async -> Data?
    let initialEntry: VFSEntry?
    let entryForSeason: ((Int) -> VFSEntry?)?
    let entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)?
    let isEntryWatched: ((VFSEntry) -> Bool)?
    let onToggleWatched: ((VFSEntry, Bool) -> Void)?
    let onSetSeasonWatched: ((Int, Bool) -> Void)?
    let isBookmarked: Bool
    let onToggleBookmarked: ((Bool) -> Void)?
    let isFavorited: Bool
    let onToggleFavorited: ((Bool) -> Void)?
    let offlineStatus: ((VFSEntry) -> OfflineBadgeState?)?
    let onToggleOfflineDownload: ((VFSEntry) -> Void)?
    let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    let onInvalidateMetadata: ((VFSEntry) async -> Void)?
    let onSelectCastMember: ((String) -> Void)?
    @State private var season: Int
    @State private var connecting = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    public init(
        item: GalleryTitle,
        onBack: (() -> Void)? = nil,
        initialSeason: Int? = nil,
        initialEntry: VFSEntry? = nil,
        entryForSeason: ((Int) -> VFSEntry?)? = nil,
        play: @escaping (VFSEntry) async -> Bool,
        playFromBeginning: ((VFSEntry) async -> Bool)? = nil,
        load: @escaping (VFSEntry) async -> VideoEntryDetailMetadata?,
        still: @escaping (VFSEntry, Int, Int, String?, String?) async -> Data?,
        entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)? = nil,
        isEntryWatched: ((VFSEntry) -> Bool)? = nil,
        onToggleWatched: ((VFSEntry, Bool) -> Void)? = nil,
        onSetSeasonWatched: ((Int, Bool) -> Void)? = nil,
        isBookmarked: Bool = false,
        onToggleBookmarked: ((Bool) -> Void)? = nil,
        isFavorited: Bool = false,
        onToggleFavorited: ((Bool) -> Void)? = nil,
        offlineStatus: ((VFSEntry) -> OfflineBadgeState?)? = nil,
        onToggleOfflineDownload: ((VFSEntry) -> Void)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil,
        onSelectCastMember: ((String) -> Void)? = nil
    ) {
        self.item = item
        self.onBack = onBack
        self.initialEntry = initialEntry
        self.entryForSeason = entryForSeason
        self.play = play
        self.playFromBeginning = playFromBeginning
        self.load = load
        self.still = still
        self.entryProgress = entryProgress
        self.isEntryWatched = isEntryWatched
        self.onToggleWatched = onToggleWatched
        self.onSetSeasonWatched = onSetSeasonWatched
        self.isBookmarked = isBookmarked
        self.onToggleBookmarked = onToggleBookmarked
        self.isFavorited = isFavorited
        self.onToggleFavorited = onToggleFavorited
        self.offlineStatus = offlineStatus
        self.onToggleOfflineDownload = onToggleOfflineDownload
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
        self.onSelectCastMember = onSelectCastMember
        let resolvedSeason = (initialSeason.flatMap { item.seasons[$0] != nil ? $0 : nil })
            ?? item.seasonNumbers.first
            ?? 1
        _season = State(initialValue: resolvedSeason)
    }

    public var body: some View {
        let activeSeason = item.seasons[season] != nil ? season : (item.seasonNumbers.first ?? season)
        if let files = item.seasons[activeSeason], let first = files.first {
            let resolvedEntry = (entryForSeason?(activeSeason).flatMap { target in
                files.first(where: { $0.id == target.id || $0.relativePath == target.relativePath })
            }) ?? (initialEntry.flatMap { target in
                files.first(where: { $0.id == target.id || $0.relativePath == target.relativePath })
            }) ?? first
            VideoEntryDetailView(
                entry: resolvedEntry,
                siblingEntries: files,
                sourceLabel: uiText("媒体库"),
                folderTitle: item.title,
                onBack: { if let onBack { onBack() } else { dismiss() } },
                onPlay: { file in
                    guard !connecting else { return }
                    connecting = true
                    Task {
                        failed = !(await play(file))
                        connecting = false
                    }
                },
                onPlayFromBeginning: playFromBeginning.map { starter in
                    { file in
                        guard !connecting else { return }
                        connecting = true
                        Task {
                            failed = !(await starter(file))
                            connecting = false
                        }
                    }
                },
                onLoadMetadata: { file, _ in await load(file) },
                onLoadEpisodeStill: still,
                onSearchMetadataCandidates: onSearchMetadataCandidates,
                onApplyMetadataCandidate: onApplyMetadataCandidate,
                onInvalidateMetadata: onInvalidateMetadata,
                entryProgress: entryProgress,
                isEntryWatched: isEntryWatched,
                onToggleWatched: onToggleWatched,
                onSetSeasonWatched: onSetSeasonWatched,
                initialBookmarked: isBookmarked,
                onToggleBookmarked: onToggleBookmarked,
                initialFavorited: isFavorited,
                onToggleFavorited: onToggleFavorited,
                offlineStatus: offlineStatus,
                onToggleOfflineDownload: onToggleOfflineDownload,
                isSameTitleCollection: true,
                forcedMediaType: item.isSeries ? "tv" : "movie",
                availableSeasons: item.isSeries ? item.seasonNumbers : [],
                selectedSeason: item.isSeries ? activeSeason : nil,
                onSelectSeason: item.isSeries ? { nextSeason in season = nextSeason } : nil,
                onSelectCastMember: onSelectCastMember
            )
            .id("\(item.id)#s\(activeSeason)")
            .alert(uiText("暂时无法播放"), isPresented: $failed) {
                Button(uiText("好"), role: .cancel) {}
            } message: { Text(uiText("请检查媒体源连接和文件位置后再试。")) }
        }
    }
}

/// Keep the source view mounted so returning preserves its scroll position.
public struct DetailSlide<Source: View, Detail: View>: View {
    let visible: Bool
    let onExit: (() -> Void)?
    let source: () -> Source
    let detail: () -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(visible: Bool, onExit: (() -> Void)? = nil,
                @ViewBuilder source: @escaping () -> Source,
                @ViewBuilder detail: @escaping () -> Detail) {
        self.visible = visible
        self.onExit = onExit
        self.source = source
        self.detail = detail
    }

    public var body: some View {
        source()
            .allowsHitTesting(!visible)
            .disabled(visible)
            .accessibilityHidden(visible)
            .overlay {
                if visible {
                    detail()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(white: 0.08))
                        .contentShape(Rectangle())
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .move(edge: .trailing), removal: .move(edge: .trailing)))
                        .zIndex(1)
                        #if os(macOS) || os(tvOS)
                        .onExitCommand { onExit?() }
                        #endif
                }
            }
            #if !os(iOS)
            .clipped()
            #endif
            .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.30), value: visible)
    }
}

struct MediaTitleLabel: View {
    let title: String
    var hero = false
    var centered = false

    var body: some View {
        Text(title)
            .font(hero ? .largeTitle.bold() : .headline)
            .lineLimit(hero ? 2 : 1)
            .minimumScaleFactor(hero ? 0.65 : 0.85)
            .multilineTextAlignment(centered ? .center : .leading)
    }
}

/// 跨端自适应画面布局度量：专门兼容折叠屏（iPhone Fold / Duo 外屏竖屏 ↔ 内屏展开宽屏）、常规 iPhone、iPad 与桌面端。
public struct AdaptiveLayoutMetrics: Equatable, Sendable {
    public enum FormFactor: Equatable, Sendable {
        /// 外屏紧凑竖屏 / 常规 iPhone 竖屏（宽度 < 600pt）
        case compact
        /// 折叠屏内屏展开态 / iPhone Duo / iPad mini / 宽屏横屏（600pt <= 宽度 < 960pt）
        case expanded
        /// 大屏 iPad / 桌面大窗（宽度 >= 960pt）
        case large
    }

    public let formFactor: FormFactor
    public let containerWidth: CGFloat
    public let horizontalMargin: CGFloat
    public let sectionSpacing: CGFloat
    public let itemSpacing: CGFloat
    public let heroCardWidth: CGFloat
    public let posterTileWidth: CGFloat
    public let showsTileWidth: CGFloat
    public let collectionCardSize: CGSize
    public let genreCardSize: CGSize
    public let gridColumnMinimum: CGFloat
    public let gridSpacing: CGFloat
    public let shelfItemLimit: Int
    public let usesSplitDetailHero: Bool

    public var isExpandedOrLarger: Bool { formFactor != .compact }

    public static func resolve(
        width: CGFloat,
        height: CGFloat? = nil,
        horizontalSizeClassIsRegular: Bool = false,
        verticalSizeClassIsCompact: Bool = false
    ) -> AdaptiveLayoutMetrics {
        let safeWidth = max(320, width.isFinite ? width : 390)
        let isShortLandscapePhone = verticalSizeClassIsCompact || (height.map { $0.isFinite && $0 > 0 && $0 < 520 } ?? false)
        let formFactor: FormFactor
        if isShortLandscapePhone {
            // 普通 iPhone 横屏（如 Pro Max 956×440）：宽度足够分栏，但高度较矮，采用紧凑横屏比例避免竖向溢出。
            formFactor = safeWidth >= 600 ? .expanded : .compact
        } else if safeWidth >= 960 {
            formFactor = .large
        } else if safeWidth >= 600 || (horizontalSizeClassIsRegular && safeWidth >= 520) {
            formFactor = .expanded
        } else {
            formFactor = .compact
        }

        switch formFactor {
        case .compact:
            let heroW = min(420, max(260, safeWidth * 0.80))
            let genreW = min(302, max(230, safeWidth * 0.76))
            return AdaptiveLayoutMetrics(
                formFactor: .compact,
                containerWidth: safeWidth,
                horizontalMargin: 20,
                sectionSpacing: 15,
                itemSpacing: 14,
                heroCardWidth: heroW,
                posterTileWidth: 96,
                showsTileWidth: 106,
                collectionCardSize: CGSize(width: 142, height: 76),
                genreCardSize: CGSize(width: genreW, height: 136),
                gridColumnMinimum: 102,
                gridSpacing: 14,
                shelfItemLimit: 24,
                usesSplitDetailHero: false
            )
        case .expanded:
            // 普通 iPhone 横屏高度有限，卡片适度收紧；折叠屏内屏展开态（iPhone Duo / Fold）竖向空间充足，海报更舒展。
            let heroW = isShortLandscapePhone
                ? min(360, max(270, (safeWidth - 64) / 2.25))
                : min(440, max(310, (safeWidth - 68) / 2.08))
            return AdaptiveLayoutMetrics(
                formFactor: .expanded,
                containerWidth: safeWidth,
                horizontalMargin: isShortLandscapePhone ? 20 : 26,
                sectionSpacing: isShortLandscapePhone ? 16 : 20,
                itemSpacing: isShortLandscapePhone ? 15 : 18,
                heroCardWidth: heroW,
                posterTileWidth: isShortLandscapePhone ? 108 : 132,
                showsTileWidth: isShortLandscapePhone ? 116 : 142,
                collectionCardSize: isShortLandscapePhone ? CGSize(width: 152, height: 80) : CGSize(width: 172, height: 90),
                genreCardSize: isShortLandscapePhone ? CGSize(width: 236, height: 112) : CGSize(width: 256, height: 128),
                gridColumnMinimum: isShortLandscapePhone ? 112 : 136,
                gridSpacing: isShortLandscapePhone ? 15 : 18,
                shelfItemLimit: 32,
                usesSplitDetailHero: true
            )
        case .large:
            let heroW = min(480, max(360, (safeWidth - 88) / 2.55))
            return AdaptiveLayoutMetrics(
                formFactor: .large,
                containerWidth: safeWidth,
                horizontalMargin: 32,
                sectionSpacing: 22,
                itemSpacing: 20,
                heroCardWidth: heroW,
                posterTileWidth: 144,
                showsTileWidth: 154,
                collectionCardSize: CGSize(width: 188, height: 96),
                genreCardSize: CGSize(width: 276, height: 136),
                gridColumnMinimum: 148,
                gridSpacing: 20,
                shelfItemLimit: 36,
                usesSplitDetailHero: true
            )
        }
    }
}
