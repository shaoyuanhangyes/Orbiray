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
        seasonInfos: [Int: GallerySeasonInfo] = [:]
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
    }

    public var seasonNumbers: [Int] { seasons.keys.sorted() }
    public var isSeries: Bool { !seasons.keys.contains(-1) }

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

    public static func key(_ source: NetworkMediaSourceConfig) -> String {
        let parts = [source.id, source.protocolKind.rawValue, source.host, String(source.port ?? 0),
                     source.shareName, source.rootPath, source.username, source.domain ?? ""]
        return SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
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
        return title.year ?? uiText("电影")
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

    /// 供三端搜索页共用的过滤与排序逻辑：搜索剧集片名/原名/类型时返回该剧集全部季度的海报卡片。
    public static func search(in titles: [GalleryTitle], query rawQuery: String, sort: Int) -> [GalleryDisplayItem] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = expand(titles)
        let isSpecificEpisodeQuery: Bool = {
            guard !query.isEmpty else { return false }
            return query.range(of: #"(?i)(?:s\d{1,2}\s*e\d{1,3}|s\d{1,2}\b|season\s*\d{1,2}|第\s*\d{1,2}\s*季)"#, options: .regularExpression) != nil
        }()
        let filtered = expanded.filter { item in
            guard item.poster != nil else { return false }
            if query.isEmpty { return true }
            let titleMatches = item.title.title.localizedStandardContains(query)
                || item.title.originalTitle?.localizedStandardContains(query) == true
                || item.title.genres.contains { $0.localizedStandardContains(query) }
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
        default:
            return filtered
        }
    }
}

public struct GalleryDetail: View {
    public let item: GalleryTitle
    let onBack: (() -> Void)?
    let play: (VFSEntry) async -> Bool
    let load: (VFSEntry) async -> VideoEntryDetailMetadata?
    let still: (VFSEntry, Int, Int, String?, String?) async -> Data?
    let initialEntry: VFSEntry?
    let isEntryWatched: ((VFSEntry) -> Bool)?
    let onToggleWatched: ((VFSEntry, Bool) -> Void)?
    let isBookmarked: Bool
    let onToggleBookmarked: ((Bool) -> Void)?
    let isFavorited: Bool
    let onToggleFavorited: ((Bool) -> Void)?
    let offlineStatus: ((VFSEntry) -> OfflineBadgeState?)?
    let onToggleOfflineDownload: ((VFSEntry) -> Void)?
    @State private var season: Int
    @State private var connecting = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    public init(
        item: GalleryTitle,
        onBack: (() -> Void)? = nil,
        initialSeason: Int? = nil,
        initialEntry: VFSEntry? = nil,
        play: @escaping (VFSEntry) async -> Bool,
        load: @escaping (VFSEntry) async -> VideoEntryDetailMetadata?,
        still: @escaping (VFSEntry, Int, Int, String?, String?) async -> Data?,
        isEntryWatched: ((VFSEntry) -> Bool)? = nil,
        onToggleWatched: ((VFSEntry, Bool) -> Void)? = nil,
        isBookmarked: Bool = false,
        onToggleBookmarked: ((Bool) -> Void)? = nil,
        isFavorited: Bool = false,
        onToggleFavorited: ((Bool) -> Void)? = nil,
        offlineStatus: ((VFSEntry) -> OfflineBadgeState?)? = nil,
        onToggleOfflineDownload: ((VFSEntry) -> Void)? = nil
    ) {
        self.item = item
        self.onBack = onBack
        self.initialEntry = initialEntry
        self.play = play
        self.load = load
        self.still = still
        self.isEntryWatched = isEntryWatched
        self.onToggleWatched = onToggleWatched
        self.isBookmarked = isBookmarked
        self.onToggleBookmarked = onToggleBookmarked
        self.isFavorited = isFavorited
        self.onToggleFavorited = onToggleFavorited
        self.offlineStatus = offlineStatus
        self.onToggleOfflineDownload = onToggleOfflineDownload
        let resolvedSeason = (initialSeason.flatMap { item.seasons[$0] != nil ? $0 : nil })
            ?? item.seasonNumbers.first
            ?? 1
        _season = State(initialValue: resolvedSeason)
    }

    public var body: some View {
        if let files = item.seasons[season], let first = files.first {
            let entry = (initialEntry.flatMap { target in
                files.first(where: { $0.id == target.id || $0.relativePath == target.relativePath })
            }) ?? first
            VideoEntryDetailView(
                entry: entry,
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
                onLoadMetadata: { file, _ in await load(file) },
                onLoadEpisodeStill: still,
                isEntryWatched: isEntryWatched,
                onToggleWatched: onToggleWatched,
                initialBookmarked: isBookmarked,
                onToggleBookmarked: onToggleBookmarked,
                initialFavorited: isFavorited,
                onToggleFavorited: onToggleFavorited,
                offlineStatus: offlineStatus,
                onToggleOfflineDownload: onToggleOfflineDownload
            )
            .id("\(season)#\(entry.relativePath)")
            .toolbar {
                #if !os(macOS)
                if connecting { ProgressView().controlSize(.small) }
                #endif
                if item.isSeries && item.seasons.count == 1 {
                    Text(season == 0 ? uiText("特别篇") : uiText("第 \(season) 季", "Season \(season)"))
                } else if item.seasons.count > 1 {
                    Menu(season == 0 ? uiText("特别篇") : uiText("第 \(season) 季", "Season \(season)")) {
                        ForEach(item.seasonNumbers, id: \.self) { n in
                            Button(n == 0 ? uiText("特别篇") : uiText("第 \(n) 季", "Season \(n)")) { season = n }
                        }
                    }.disabled(connecting)
                }
            }
            .alert(uiText("暂时无法播放"), isPresented: $failed) {
                Button(uiText("好"), role: .cancel) {}
            } message: { Text(uiText("请检查媒体源连接和文件位置后再试。")) }
        }
    }
}

/// Keep the source view mounted so returning preserves its scroll position.
public struct DetailSlide<Source: View, Detail: View>: View {
    let visible: Bool
    let source: () -> Source
    let detail: () -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(visible: Bool, @ViewBuilder source: @escaping () -> Source,
                @ViewBuilder detail: @escaping () -> Detail) {
        self.visible = visible
        self.source = source
        self.detail = detail
    }

    public var body: some View {
        source()
            .allowsHitTesting(!visible)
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
