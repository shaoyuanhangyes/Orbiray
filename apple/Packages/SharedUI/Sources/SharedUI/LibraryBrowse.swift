import CorePlayer
import SwiftUI

private struct PosterTile: View {
    let item: GalleryDisplayItem
    let unwatchedCount: Int
    let progress: Double?
    let isWatched: Bool
    let bookmarked: Bool
    let favorited: Bool
    let open: (GallerySelection) -> Void
    let play: ((GallerySelection) -> Void)?
    let onToggleWatched: ((GallerySelection, Bool) -> Void)?
    let onClearContinueWatching: ((GalleryTitle) -> Void)?
    let onToggleBookmarked: ((GalleryTitle, Bool) -> Void)?
    let onToggleFavorited: ((GalleryTitle, Bool) -> Void)?
    var onManageCurated: ((GalleryTitle) -> Void)? = nil

    init(
        item: GalleryDisplayItem,
        unwatchedCount: Int = 0,
        progress: Double? = nil,
        isWatched: Bool = false,
        bookmarked: Bool = false,
        favorited: Bool = false,
        open: @escaping (GallerySelection) -> Void,
        play: ((GallerySelection) -> Void)? = nil,
        onToggleWatched: ((GallerySelection, Bool) -> Void)? = nil,
        onClearContinueWatching: ((GalleryTitle) -> Void)? = nil,
        onToggleBookmarked: ((GalleryTitle, Bool) -> Void)? = nil,
        onToggleFavorited: ((GalleryTitle, Bool) -> Void)? = nil,
        onManageCurated: ((GalleryTitle) -> Void)? = nil
    ) {
        self.item = item
        self.unwatchedCount = unwatchedCount
        self.progress = progress
        self.isWatched = isWatched
        self.bookmarked = bookmarked
        self.favorited = favorited
        self.open = open
        self.play = play
        self.onToggleWatched = onToggleWatched
        self.onClearContinueWatching = onClearContinueWatching
        self.onToggleBookmarked = onToggleBookmarked
        self.onToggleFavorited = onToggleFavorited
        self.onManageCurated = onManageCurated
    }

    var body: some View {
        Button { open(item.selection) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Color.clear.aspectRatio(2/3, contentMode: .fit)
                    .overlay { LocalPosterImage(fileURL: item.poster) }
                    .overlay(alignment: .topLeading) {
                        if favorited || bookmarked {
                            HStack(spacing: 3) {
                                if favorited {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.yellow)
                                        .padding(4)
                                        .background(.black.opacity(0.55), in: Circle())
                                }
                                if bookmarked {
                                    Image(systemName: "bookmark.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Color.orbirayAccent)
                                        .padding(4)
                                        .background(.black.opacity(0.55), in: Circle())
                                }
                            }
                            .padding(6)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if item.isSeries, unwatchedCount > 0 {
                            Text("\(unwatchedCount)")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orbirayAccent, in: Capsule())
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let progress, progress > 0 {
                            GeometryReader { g in
                                Color.orbirayAccent.frame(width: g.size.width * min(progress, 1))
                            }.frame(height: 4).background(.black.opacity(0.5))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 15))
                    .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.13)))
                MediaTitleLabel(title: item.title.title)
                Text(item.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .foregroundStyle(.white)
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu {
            Button(uiText("查看详情", "Details"), systemImage: "info.circle") {
                open(item.selection)
            }
            if let play {
                Button(
                    progress != nil ? uiText("继续播放", "Resume") : uiText("立即播放", "Play"),
                    systemImage: "play.fill"
                ) {
                    play(item.selection)
                }
            }
            if let onToggleWatched {
                Button(
                    isWatched ? uiText("标记为未看", "Mark as Unwatched") : uiText("标记为已看", "Mark as Watched"),
                    systemImage: isWatched ? "eye.slash" : "checkmark.circle"
                ) {
                    onToggleWatched(item.selection, !isWatched)
                }
            }
            if progress != nil, let onClearContinueWatching {
                Button(
                    uiText("从「继续观看」移除", "Remove from Continue Watching"),
                    systemImage: "xmark.circle"
                ) {
                    onClearContinueWatching(item.title)
                }
            }
            if let onToggleBookmarked {
                Button(
                    bookmarked ? uiText("移出待看清单", "Remove from Watchlist") : uiText("加入待看清单", "Add to Watchlist"),
                    systemImage: bookmarked ? "bookmark.slash" : "bookmark"
                ) {
                    onToggleBookmarked(item.title, !bookmarked)
                }
            }
            if let onToggleFavorited {
                Button(
                    favorited ? uiText("取消收藏", "Remove from Favorites") : uiText("加入我的收藏", "Add to Favorites"),
                    systemImage: favorited ? "star.slash" : "star"
                ) {
                    onToggleFavorited(item.title, !favorited)
                }
            }
            if let onManageCurated {
                Button(
                    uiText("加入合集 / 片单…", "Add to Collection / Playlist…"),
                    systemImage: "text.badge.plus"
                ) {
                    onManageCurated(item.title)
                }
            }
        }
    }
}

public struct LibraryResults: View {
    public let items: [GalleryDisplayItem]
    public let watching: [String: Double]
    public let unwatchedCounts: [String: Int]
    public let watchedTitleIDs: Set<String>
    public let watchedCardIDs: Set<String>
    public let bookmarkedIDs: Set<String>
    public let favoritedIDs: Set<String>
    public let isObscured: Bool
    public let open: (GallerySelection) -> Void
    public let play: ((GallerySelection) -> Void)?
    public let onToggleWatched: ((GallerySelection, Bool) -> Void)?
    public let onClearContinueWatching: ((GalleryTitle) -> Void)?
    public let onToggleBookmarked: ((GalleryTitle, Bool) -> Void)?
    public let onToggleFavorited: ((GalleryTitle, Bool) -> Void)?

    public init(
        items: [GalleryDisplayItem],
        watching: [String: Double] = [:],
        unwatchedCounts: [String: Int] = [:],
        watchedTitleIDs: Set<String> = [],
        watchedCardIDs: Set<String> = [],
        bookmarkedIDs: Set<String> = [],
        favoritedIDs: Set<String> = [],
        isObscured: Bool = false,
        open: @escaping (GallerySelection) -> Void,
        play: ((GallerySelection) -> Void)? = nil,
        onToggleWatched: ((GallerySelection, Bool) -> Void)? = nil,
        onClearContinueWatching: ((GalleryTitle) -> Void)? = nil,
        onToggleBookmarked: ((GalleryTitle, Bool) -> Void)? = nil,
        onToggleFavorited: ((GalleryTitle, Bool) -> Void)? = nil
    ) {
        self.items = items
        self.watching = watching
        self.unwatchedCounts = unwatchedCounts
        self.watchedTitleIDs = watchedTitleIDs
        self.watchedCardIDs = watchedCardIDs
        self.bookmarkedIDs = bookmarkedIDs
        self.favoritedIDs = favoritedIDs
        self.isObscured = isObscured
        self.open = open
        self.play = play
        self.onToggleWatched = onToggleWatched
        self.onClearContinueWatching = onClearContinueWatching
        self.onToggleBookmarked = onToggleBookmarked
        self.onToggleFavorited = onToggleFavorited
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    public var body: some View {
        #if os(tvOS)
        let width: CGFloat = 240
        let gridSpacing: CGFloat = 32
        let gridPadding: CGFloat = 48
        #elseif os(iOS)
        let isExpanded = horizontalSizeClass == .regular
        let width: CGFloat = isExpanded ? 136 : 102
        let gridSpacing: CGFloat = isExpanded ? 18 : 14
        let gridPadding: CGFloat = isExpanded ? 24 : 16
        #else
        let width: CGFloat = 115
        let gridSpacing: CGFloat = 16
        let gridPadding: CGFloat = 20
        #endif
        Group {
            if items.isEmpty {
                ContentUnavailableView(
                    uiText("没有匹配的影片", "No Matching Titles"),
                    systemImage: "magnifyingglass",
                    description: Text(uiText("试试调整关键词、切换筛选条件或检查媒体库来源。", "Try a different keyword, adjust filters, or check your media sources."))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: gridSpacing)], spacing: 22) {
                        ForEach(items) { item in
                            let count: Int = {
                                guard item.isSeries else { return 0 }
                                if let exact = unwatchedCounts[item.id] { return exact }
                                if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
                                return 0
                            }()
                            let isWatched: Bool = {
                                if item.isSeries {
                                    if watchedCardIDs.contains(item.id) { return true }
                                    return count == 0 && watchedTitleIDs.contains(item.title.id)
                                }
                                return watchedCardIDs.contains(item.id) || watchedTitleIDs.contains(item.title.id)
                            }()
                            PosterTile(
                                item: item,
                                unwatchedCount: count,
                                progress: watching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil),
                                isWatched: isWatched,
                                bookmarked: bookmarkedIDs.contains(item.title.id),
                                favorited: favoritedIDs.contains(item.title.id),
                                open: open,
                                play: play,
                                onToggleWatched: onToggleWatched,
                                onClearContinueWatching: onClearContinueWatching,
                                onToggleBookmarked: onToggleBookmarked,
                                onToggleFavorited: onToggleFavorited
                            )
                        }
                    }.padding(gridPadding)
                }
                .modifier(OptionalVerticalScrollPreserver(isObscured: isObscured))
            }
        }
        .background(.black).environment(\.colorScheme, .dark)
    }
}

#if os(iOS)
public enum PhoneHomeCollectionRoute: Hashable, Sendable {
    case all(title: String)
    case watchlist(title: String)
    case favorites(title: String)
    case unwatched(title: String)
    case movies(title: String)
    case shows(title: String)
    case genre(name: String)
    case collection(id: Int, name: String)
    case customCollection(id: String, name: String)
    case customPlaylist(id: String, name: String)
    case pinnedShortcut(id: String, name: String)
    case unmatched(title: String)

    var navigationTitle: String {
        switch self {
        case .all(let t), .watchlist(let t), .favorites(let t), .unwatched(let t),
             .movies(let t), .shows(let t), .unmatched(let t): return t
        case .genre(let name), .collection(_, let name),
             .customCollection(_, let name), .customPlaylist(_, let name),
             .pinnedShortcut(_, let name): return name
        }
    }
}

public struct PhoneHome: View {
    let items: [GalleryTitle]
    let watching: [String: Double]
    let watchingUpdatedAt: [String: Date]
    let watchingCaptions: [String: String]
    let watchingSeasons: [String: Int]
    let seasonWatching: [String: Double]
    let unwatchedCounts: [String: Int]
    let seasonUnwatchedCounts: [String: Int]
    let watchedTitleIDs: Set<String>
    let watchedCardIDs: Set<String>
    let bookmarkedIDs: Set<String>
    let favoritedIDs: Set<String>
    let isObscured: Bool
    let isBootstrapping: Bool
    let scanning: Bool
    let error: String?
    let open: (GallerySelection) -> Void
    let play: (GallerySelection) -> Void
    let onToggleWatched: ((GallerySelection, Bool) -> Void)?
    let onClearContinueWatching: ((GalleryTitle) -> Void)?
    let onToggleBookmarked: ((GalleryTitle, Bool) -> Void)?
    let onToggleFavorited: ((GalleryTitle, Bool) -> Void)?
    let files: () -> Void
    let refresh: () -> Void
    @AppStorage("home.sort") private var sort = 0
    @AppStorage("home.unwatchedOnly") private var unwatchedOnly = false
    @ObservedObject private var homeStore = HomeCustomizationStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var containerWidth: CGFloat = 0
    @State private var containerHeight: CGFloat = 0
    @State private var showHomeCustomization = false
    @State private var curatingTitle: GalleryTitle?

    public init(items: [GalleryTitle], watching: [String: Double],
                watchingUpdatedAt: [String: Date] = [:], watchingCaptions: [String: String] = [:],
                watchingSeasons: [String: Int] = [:], seasonWatching: [String: Double] = [:],
                unwatchedCounts: [String: Int] = [:], seasonUnwatchedCounts: [String: Int] = [:],
                watchedTitleIDs: Set<String> = [], watchedCardIDs: Set<String> = [],
                bookmarkedIDs: Set<String> = [], favoritedIDs: Set<String> = [],
                isObscured: Bool = false, isBootstrapping: Bool = false,
                scanning: Bool, error: String?,
                open: @escaping (GallerySelection) -> Void, play: @escaping (GallerySelection) -> Void,
                onToggleWatched: ((GallerySelection, Bool) -> Void)? = nil,
                onClearContinueWatching: ((GalleryTitle) -> Void)? = nil,
                onToggleBookmarked: ((GalleryTitle, Bool) -> Void)? = nil,
                onToggleFavorited: ((GalleryTitle, Bool) -> Void)? = nil,
                files: @escaping () -> Void, refresh: @escaping () -> Void) {
        self.items = items
        self.watching = watching
        self.watchingUpdatedAt = watchingUpdatedAt
        self.watchingCaptions = watchingCaptions
        self.watchingSeasons = watchingSeasons
        self.seasonWatching = seasonWatching
        self.unwatchedCounts = unwatchedCounts
        self.seasonUnwatchedCounts = seasonUnwatchedCounts
        self.watchedTitleIDs = watchedTitleIDs
        self.watchedCardIDs = watchedCardIDs
        self.bookmarkedIDs = bookmarkedIDs
        self.favoritedIDs = favoritedIDs
        self.isObscured = isObscured
        self.isBootstrapping = isBootstrapping
        self.scanning = scanning
        self.error = error
        self.open = open
        self.play = play
        self.onToggleWatched = onToggleWatched
        self.onClearContinueWatching = onClearContinueWatching
        self.onToggleBookmarked = onToggleBookmarked
        self.onToggleFavorited = onToggleFavorited
        self.files = files
        self.refresh = refresh
    }

    private func unwatchedCount(for item: GalleryDisplayItem) -> Int {
        guard item.isSeries else { return 0 }
        if let exact = seasonUnwatchedCounts[item.id] { return exact }
        if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
        return 0
    }

    private func isItemWatched(_ item: GalleryDisplayItem) -> Bool {
        if item.isSeries {
            if watchedCardIDs.contains(item.id) { return true }
            return unwatchedCount(for: item) == 0 && watchedTitleIDs.contains(item.title.id)
        }
        return watchedCardIDs.contains(item.id) || watchedTitleIDs.contains(item.title.id)
    }

    private func orderedDisplayItems(from visibleTitles: [GalleryTitle]) -> [GalleryDisplayItem] {
        let expanded = GalleryDisplayItem.expand(visibleTitles)
        let base = unwatchedOnly ? expanded.filter { !isItemWatched($0) } : expanded
        switch sort {
        case 1:
            return base.sorted { lhs, rhs in
                let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.season ?? -1) < (rhs.season ?? -1)
            }
        case 2:
            return base.sorted { lhs, rhs in
                let ly = lhs.year ?? lhs.title.year ?? ""
                let ry = rhs.year ?? rhs.title.year ?? ""
                if ly != ry { return ly > ry }
                let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.season ?? -1) < (rhs.season ?? -1)
            }
        case 3:
            return base.sorted { lhs, rhs in
                let lr = lhs.title.rating ?? -1
                let rr = rhs.title.rating ?? -1
                if lr != rr { return lr > rr }
                let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.season ?? -1) < (rhs.season ?? -1)
            }
        default:
            return base
        }
    }

    private var orderedDisplayItems: [GalleryDisplayItem] {
        let visibleTitles = items.filter {
            $0.poster != nil || watching[$0.id] != nil || bookmarkedIDs.contains($0.id) || favoritedIDs.contains($0.id)
        }
        return orderedDisplayItems(from: visibleTitles)
    }

    private func resultsView(_ list: [GalleryDisplayItem]) -> LibraryResults {
        LibraryResults(
            items: list,
            watching: seasonWatching,
            unwatchedCounts: seasonUnwatchedCounts,
            watchedTitleIDs: watchedTitleIDs,
            watchedCardIDs: watchedCardIDs,
            bookmarkedIDs: bookmarkedIDs,
            favoritedIDs: favoritedIDs,
            open: open,
            play: play,
            onToggleWatched: onToggleWatched,
            onClearContinueWatching: onClearContinueWatching,
            onToggleBookmarked: onToggleBookmarked,
            onToggleFavorited: onToggleFavorited
        )
    }

    private func posterTile(_ item: GalleryDisplayItem) -> PosterTile {
        PosterTile(
            item: item,
            unwatchedCount: unwatchedCount(for: item),
            progress: seasonWatching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil),
            isWatched: isItemWatched(item),
            bookmarked: bookmarkedIDs.contains(item.title.id),
            favorited: favoritedIDs.contains(item.title.id),
            open: open,
            play: play,
            onToggleWatched: onToggleWatched,
            onClearContinueWatching: onClearContinueWatching,
            onToggleBookmarked: onToggleBookmarked,
            onToggleFavorited: onToggleFavorited,
            onManageCurated: { curatingTitle = $0 }
        )
    }

    private func items(for route: PhoneHomeCollectionRoute, in list: [GalleryDisplayItem]) -> [GalleryDisplayItem] {
        switch route {
        case .all: return list
        case .watchlist: return list.filter { bookmarkedIDs.contains($0.title.id) }
        case .favorites: return list.filter { favoritedIDs.contains($0.title.id) }
        case .unwatched: return list.filter { !isItemWatched($0) }
        case .movies: return list.filter { !$0.isSeries }
        case .shows: return list.filter(\.isSeries)
        case .genre(let name): return list.filter { $0.title.genres.contains(name) }
        case .collection(let id, _):
            return list
                .filter { !$0.isSeries && $0.title.collectionId == id }
                .sorted { ($0.year ?? "") < ($1.year ?? "") }
        case .customCollection(let id, _):
            guard let col = homeStore.config.customCollections.first(where: { $0.id == id }) else { return [] }
            let allowed = Set(col.titleIDs)
            return list.filter { allowed.contains($0.title.id) }
        case .customPlaylist(let id, _):
            guard let pl = homeStore.config.libraryPlaylists.first(where: { $0.id == id }) else { return [] }
            let byTitle = Dictionary(grouping: list, by: { $0.title.id })
            return pl.titleIDs.flatMap { byTitle[$0] ?? [] }
        case .pinnedShortcut(let id, _):
            guard let shortcut = homeStore.config.pinnedShortcuts.first(where: { $0.id == id }) else { return [] }
            return homeStore.matchingItems(
                for: shortcut,
                in: list,
                watching: seasonWatching.merging(watching) { a, _ in a },
                unwatchedCounts: seasonUnwatchedCounts,
                watchedTitleIDs: watchedTitleIDs,
                watchedCardIDs: watchedCardIDs
            )
        case .unmatched:
            let unscraped = items.filter {
                $0.poster == nil && watching[$0.id] == nil && !bookmarkedIDs.contains($0.id) && !favoritedIDs.contains($0.id)
            }
            return orderedDisplayItems(from: unscraped)
        }
    }

    private func section(_ title: String, route: PhoneHomeCollectionRoute, metrics: AdaptiveLayoutMetrics) -> some View {
        HStack {
            Text(title).font(.title3.bold())
            Spacer()
            NavigationLink(uiText("查看全部"), value: route)
                .font(.subheadline).foregroundStyle(Color.orbirayAccent)
        }.padding(.horizontal, metrics.horizontalMargin)
    }

    private func hero(
        _ item: GalleryDisplayItem,
        showProgress: Double?,
        captionOverride: String? = nil,
        compact: Bool = false,
        metrics: AdaptiveLayoutMetrics
    ) -> some View {
        let count = unwatchedCount(for: item)
        let titleID = item.title.id
        let playSelection = showProgress != nil ? GallerySelection(title: item.title, season: nil) : item.selection
        let isWatched = isItemWatched(item)
        let isBookmarked = bookmarkedIDs.contains(titleID)
        let isFavorited = favoritedIDs.contains(titleID)
        let resolvedCaption = (captionOverride?.isEmpty == false ? captionOverride! : item.caption)
        return VStack(alignment: .leading, spacing: 6) {
            Color.clear.aspectRatio(16/9, contentMode: .fit)
                .overlay {
                    Button { open(item.selection) } label: {
                        LocalPosterImage(fileURL: item.backdrop ?? item.poster, maxPixelSize: metrics.isExpandedOrLarger ? 900 : 760)
                    }.buttonStyle(.plain)
                }
                .overlay {
                    Button { play(playSelection) } label: {
                        Image(systemName: "play.fill").font(.title2).padding(.leading, 3)
                            .frame(width: 52, height: 52).background(.black.opacity(0.32), in: Circle())
                            .overlay(Circle().stroke(.white, lineWidth: 3))
                    }.buttonStyle(.plain).accessibilityLabel(uiText("播放") + item.title.title)
                }
                .overlay(alignment: .topLeading) {
                    if isFavorited || isBookmarked {
                        HStack(spacing: 4) {
                            if isFavorited {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.yellow)
                                    .padding(4)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                            if isBookmarked {
                                Image(systemName: "bookmark.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.orbirayAccent)
                                    .padding(4)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                        }
                        .padding(8)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if item.isSeries, count > 0 {
                        Text("\(count)")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orbirayAccent, in: Capsule())
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let value = showProgress {
                        GeometryReader { g in Color.orbirayAccent.frame(width: g.size.width * value) }.frame(height: 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18)).contentShape(Rectangle())
            Button { open(item.selection) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    MediaTitleLabel(title: item.title.title)
                    Text(resolvedCaption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }.buttonStyle(.plain)
        }
        .frame(width: compact ? (metrics.heroCardWidth * 0.86).rounded() : metrics.heroCardWidth)
        .contextMenu {
            Button(uiText("查看详情", "Details"), systemImage: "info.circle") { open(item.selection) }
            Button(showProgress != nil ? uiText("继续播放", "Resume") : uiText("立即播放", "Play"), systemImage: "play.fill") { play(playSelection) }
            if let onToggleWatched {
                Button(isWatched ? uiText("标记为未看", "Mark as Unwatched") : uiText("标记为已看", "Mark as Watched"),
                       systemImage: isWatched ? "eye.slash" : "checkmark.circle") {
                    onToggleWatched(item.selection, !isWatched)
                }
            }
            if showProgress != nil, let onClearContinueWatching {
                Button(uiText("从「继续观看」移除", "Remove from Continue Watching"), systemImage: "xmark.circle") {
                    onClearContinueWatching(item.title)
                }
            }
            if let onToggleBookmarked {
                Button(isBookmarked ? uiText("移出待看清单", "Remove from Watchlist") : uiText("加入待看清单", "Add to Watchlist"),
                       systemImage: isBookmarked ? "bookmark.slash" : "bookmark") {
                    onToggleBookmarked(item.title, !isBookmarked)
                }
            }
            if let onToggleFavorited {
                Button(isFavorited ? uiText("取消收藏", "Remove from Favorites") : uiText("加入我的收藏", "Add to Favorites"),
                       systemImage: isFavorited ? "star.slash" : "star") {
                    onToggleFavorited(item.title, !isFavorited)
                }
            }
            Button(uiText("加入合集 / 片单…", "Add to Collection / Playlist…"), systemImage: "text.badge.plus") {
                curatingTitle = item.title
            }
        }
    }

    private func collection(_ name: String, _ icon: String, _ colors: [Color], route: PhoneHomeCollectionRoute, metrics: AdaptiveLayoutMetrics) -> some View {
        NavigationLink(value: route) {
            VStack(alignment: .leading, spacing: 6) {
                LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
                    .frame(width: metrics.collectionCardSize.width, height: metrics.collectionCardSize.height)
                    .overlay(Image(systemName: icon).font(.system(size: metrics.isExpandedOrLarger ? 40 : 36, weight: .semibold)).foregroundStyle(.white.opacity(0.9)))
                    .clipShape(RoundedRectangle(cornerRadius: 17))
                Text(name).font(.subheadline.weight(.medium))
            }
        }.buttonStyle(.plain)
    }

    private func row<Content: View>(metrics: AdaptiveLayoutMetrics, @ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: metrics.itemSpacing) { content() }.scrollTargetLayout()
        }.contentMargins(.horizontal, metrics.horizontalMargin, for: .scrollContent).scrollTargetBehavior(.viewAligned)
    }

    private func genres(_ allItems: [GalleryDisplayItem], metrics: AdaptiveLayoutMetrics) -> some View {
        let firstByGenre: [String: GalleryDisplayItem] = {
            var map: [String: GalleryDisplayItem] = [:]
            for entry in allItems {
                for g in entry.title.genres where map[g] == nil {
                    map[g] = entry
                }
            }
            return map
        }()
        let names = firstByGenre.keys.sorted()
        return Group {
            if !names.isEmpty {
                section(uiText("影视类型", "Genres"), route: .all(title: uiText("影视类型", "Genres")), metrics: metrics)
                row(metrics: metrics) {
                    ForEach(Array(names.enumerated()), id: \.element) { i, name in
                        let sample = firstByGenre[name]
                        NavigationLink(value: PhoneHomeCollectionRoute.genre(name: name)) {
                            Color.black.frame(width: metrics.genreCardSize.width, height: metrics.genreCardSize.height)
                                .overlay { LocalPosterImage(fileURL: sample?.backdrop ?? sample?.poster, maxPixelSize: 640) }
                                .overlay(LinearGradient(colors: i.isMultiple(of: 2) ? [.indigo,.pink,.orange] : [.blue,.teal,.purple], startPoint: .leading, endPoint: .trailing).opacity(0.66))
                                .overlay(Text(name).font(.title.bold()))
                                .clipShape(RoundedRectangle(cornerRadius: 18))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private struct PhoneCollectionSummary: Identifiable {
        let id: Int
        let name: String
        let count: Int
        let cover: URL?
    }

    private func movieCollections(from list: [GalleryDisplayItem]) -> [PhoneCollectionSummary] {
        var grouped: [Int: (name: String, items: [GalleryDisplayItem])] = [:]
        for item in list where !item.isSeries {
            guard let cid = item.title.collectionId,
                  let cname = item.title.collectionName,
                  !cname.isEmpty else { continue }
            if grouped[cid] == nil {
                grouped[cid] = (cname, [item])
            } else {
                grouped[cid]?.items.append(item)
            }
        }
        return grouped.compactMap { cid, entry in
            guard entry.items.count >= 2 else { return nil }
            let cover = entry.items.first?.backdrop ?? entry.items.first?.poster
            return PhoneCollectionSummary(id: cid, name: entry.name, count: entry.items.count, cover: cover)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public var body: some View {
        let visibleTitles = items.filter {
            $0.poster != nil || watching[$0.id] != nil || bookmarkedIDs.contains($0.id) || favoritedIDs.contains($0.id)
        }
        let unmatchedTitles = items.filter {
            $0.poster == nil && watching[$0.id] == nil && !bookmarkedIDs.contains($0.id) && !favoritedIDs.contains($0.id)
        }
        let list = orderedDisplayItems(from: visibleTitles)
        let unmatchedList = orderedDisplayItems(from: unmatchedTitles)
        let hasAnyRawItems = !visibleTitles.isEmpty || !unmatchedTitles.isEmpty
        let shows = list.filter(\.isSeries)
        let heroWatching: [(GalleryDisplayItem, Double?, String?)] = visibleTitles
            .filter { watching[$0.id] != nil }
            .sorted {
                let ld = watchingUpdatedAt[$0.id] ?? .distantPast
                let rd = watchingUpdatedAt[$1.id] ?? .distantPast
                if ld != rd { return ld > rd }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            .compactMap { show in
                guard let progress = watching[show.id] else { return nil }
                let activeSeason = show.isSeries ? (watchingSeasons[show.id] ?? show.seasonNumbers.first) : nil
                return (GalleryDisplayItem(title: show, season: activeSeason), progress, watchingCaptions[show.id])
            }
        let heroOther: [(GalleryDisplayItem, Double?, String?)] = visibleTitles.compactMap { show in
            guard watching[show.id] == nil else { return nil }
            if show.isSeries {
                let targetSeason: Int?
                if unwatchedOnly {
                    targetSeason = show.seasonNumbers.first { s in
                        !isItemWatched(GalleryDisplayItem(title: show, season: s))
                    }
                } else {
                    targetSeason = show.seasonNumbers.first
                }
                guard let targetSeason else { return nil }
                return (GalleryDisplayItem(title: show, season: targetSeason), nil, nil)
            }
            let display = GalleryDisplayItem(title: show, season: nil)
            if unwatchedOnly && isItemWatched(display) { return nil }
            return (display, nil, nil)
        }
        let collections = movieCollections(from: list)
        let effectiveWidth = containerWidth > 0 ? containerWidth : (horizontalSizeClass == .regular ? 740 : 393)
        let metrics = AdaptiveLayoutMetrics.resolve(
            width: effectiveWidth,
            height: containerHeight > 0 ? containerHeight : nil,
            horizontalSizeClassIsRegular: horizontalSizeClass == .regular,
            verticalSizeClassIsCompact: verticalSizeClass == .compact
        )
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                if let error {
                    Button { files() } label: { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                        .padding(.horizontal, metrics.horizontalMargin)
                }
                if !hasAnyRawItems {
                    if isBootstrapping {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 200)
                    } else if scanning {
                        ProgressView(uiText("正在扫描文件来源…")).frame(maxWidth: .infinity).padding(.top, 100)
                    } else {
                        ContentUnavailableView {
                            Label(uiText("添加文件来源"), systemImage: "folder.badge.plus")
                        } description: {
                            Text(uiText("在「文件」中添加文件夹或网络共享，影片海报会自动出现在这里。"))
                        } actions: {
                            Button(uiText("前往文件"), action: files).buttonStyle(.borderedProminent)
                        }.padding(.top, 72)
                    }
                } else if unwatchedOnly && list.isEmpty && unmatchedList.isEmpty {
                    ContentUnavailableView {
                        Label(uiText("暂无未观看影片", "No Unwatched Titles"), systemImage: "checkmark.circle")
                    } description: {
                        Text(uiText("当前已开启「仅显示未观看」筛选，全部影片均已观看。", "All titles are watched under the current Unwatched Only filter."))
                    } actions: {
                        Button(uiText("显示全部影片", "Show All Titles")) {
                            unwatchedOnly = false
                        }
                        .buttonStyle(.borderedProminent)
                    }.padding(.top, 72)
                } else {
                    let watchlist = list.filter { bookmarkedIDs.contains($0.title.id) }
                    let favorites = list.filter { favoritedIDs.contains($0.title.id) }
                    let movies = list.filter { !$0.isSeries }
                    let mergedWatching = seasonWatching.merging(watching) { a, _ in a }
                    ForEach(homeStore.config.orderedSections) { homeSection in
                        if homeStore.isSectionVisible(homeSection) {
                            switch homeSection {
                            case .continueWatching:
                                let showRecentFallback = homeStore.config.continueWatchingScope == .watchingAndRecent
                                let activeWatchingEntries: [(GalleryDisplayItem, Double?, String?)] = !heroWatching.isEmpty
                                    ? heroWatching
                                    : (showRecentFallback ? heroOther : [])
                                if !activeWatchingEntries.isEmpty {
                                    if !heroWatching.isEmpty {
                                        Text(uiText("继续观看", "Continue Watching"))
                                            .font(.title3.bold())
                                            .padding(.horizontal, metrics.horizontalMargin)
                                    }
                                    if homeStore.config.continueWatchingStyle == .poster {
                                        row(metrics: metrics) {
                                            ForEach(activeWatchingEntries.prefix(16), id: \.0.id) { entry in
                                                posterTile(entry.0).frame(width: metrics.posterTileWidth)
                                            }
                                        }
                                    } else {
                                        let isCompact = homeStore.config.continueWatchingStyle == .compact
                                        row(metrics: metrics) {
                                            ForEach(activeWatchingEntries.prefix(16), id: \.0.id) { entry in
                                                hero(entry.0, showProgress: entry.1, captionOverride: entry.2, compact: isCompact, metrics: metrics)
                                            }
                                        }
                                    }
                                }
                            case .libraryShortcuts:
                                if !list.isEmpty {
                                    section(uiText("媒体库", "Library"), route: .all(title: uiText("媒体库", "Library")), metrics: metrics)
                                    row(metrics: metrics) {
                                        collection(uiText("全部影片", "All Titles"), "play.rectangle.on.rectangle", [.red,.orange], route: .all(title: uiText("全部影片", "All Titles")), metrics: metrics)
                                        collection(uiText("未观看", "Unwatched"), "eye.slash", [.teal,.blue], route: .unwatched(title: uiText("未观看", "Unwatched")), metrics: metrics)
                                        if !watchlist.isEmpty {
                                            collection(uiText("待看清单", "Watchlist"), "bookmark.fill", [.orange,.yellow], route: .watchlist(title: uiText("待看清单", "Watchlist")), metrics: metrics)
                                        }
                                        if !favorites.isEmpty {
                                            collection(uiText("我的收藏", "Favorites"), "star.fill", [.yellow,.pink], route: .favorites(title: uiText("我的收藏", "Favorites")), metrics: metrics)
                                        }
                                        collection(uiText("电影"), "movieclapper", [.blue,.cyan], route: .movies(title: uiText("电影")), metrics: metrics)
                                        collection(uiText("电视剧"), "tv", [.pink,.purple], route: .shows(title: uiText("电视剧")), metrics: metrics)
                                        if !unmatchedList.isEmpty {
                                            collection(uiText("其他", "Other"), "questionmark.folder", [.gray,.secondary], route: .unmatched(title: uiText("其他 / 未匹配", "Other / Unmatched")), metrics: metrics)
                                        }
                                    }
                                }
                            case .pinnedShortcuts:
                                ForEach(homeStore.config.pinnedShortcuts) { shortcut in
                                    let matched = homeStore.matchingItems(
                                        for: shortcut,
                                        in: list,
                                        watching: mergedWatching,
                                        unwatchedCounts: seasonUnwatchedCounts,
                                        watchedTitleIDs: watchedTitleIDs,
                                        watchedCardIDs: watchedCardIDs
                                    )
                                    if !matched.isEmpty {
                                        section(shortcut.name, route: .pinnedShortcut(id: shortcut.id, name: shortcut.name), metrics: metrics)
                                        row(metrics: metrics) {
                                            ForEach(matched.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) }
                                        }
                                    }
                                }
                            case .customPlaylists:
                                ForEach(homeStore.config.libraryPlaylists) { pl in
                                    let plItems = items(for: .customPlaylist(id: pl.id, name: pl.name), in: list)
                                    if !plItems.isEmpty {
                                        section(pl.name, route: .customPlaylist(id: pl.id, name: pl.name), metrics: metrics)
                                        row(metrics: metrics) {
                                            ForEach(plItems.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) }
                                        }
                                    }
                                }
                            case .watchlist:
                                if !watchlist.isEmpty {
                                    section(uiText("待看清单", "Watchlist"), route: .watchlist(title: uiText("待看清单", "Watchlist")), metrics: metrics)
                                    row(metrics: metrics) { ForEach(watchlist.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                                }
                            case .favorites:
                                if !favorites.isEmpty {
                                    section(uiText("我的收藏", "Favorites"), route: .favorites(title: uiText("我的收藏", "Favorites")), metrics: metrics)
                                    row(metrics: metrics) { ForEach(favorites.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                                }
                            case .recentlyAdded, .featured:
                                if homeSection == .recentlyAdded && !list.isEmpty {
                                    let recentTitle = sort == 0 ? uiText("最近添加") : uiText("全部影片", "All Titles")
                                    section(recentTitle, route: .all(title: recentTitle), metrics: metrics)
                                    row(metrics: metrics) { ForEach(list.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                                }
                            case .collections:
                                let customCols = homeStore.config.customCollections.filter { !$0.titleIDs.isEmpty }
                                if !collections.isEmpty || !customCols.isEmpty {
                                    Text(uiText("系列合集", "Collections"))
                                        .font(.title3.bold())
                                        .padding(.horizontal, metrics.horizontalMargin)
                                    row(metrics: metrics) {
                                        ForEach(customCols) { ccol in
                                            let matched = items(for: .customCollection(id: ccol.id, name: ccol.name), in: list)
                                            let cover = matched.first?.backdrop ?? matched.first?.poster
                                            NavigationLink(value: PhoneHomeCollectionRoute.customCollection(id: ccol.id, name: ccol.name)) {
                                                Color.black.frame(width: metrics.genreCardSize.width, height: metrics.genreCardSize.height)
                                                    .overlay { LocalPosterImage(fileURL: cover, maxPixelSize: 640) }
                                                    .overlay(LinearGradient(colors: [.indigo.opacity(0.25), .black.opacity(0.78)], startPoint: .top, endPoint: .bottom))
                                                    .overlay(alignment: .bottomLeading) {
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            Text(ccol.name).font(.headline.bold()).lineLimit(1)
                                                            Text(uiText("自建 · \(matched.count) 部影片", "Custom · \(matched.count) Titles"))
                                                                .font(.caption).foregroundStyle(.white.opacity(0.8))
                                                        }.padding(12)
                                                    }
                                                    .clipShape(RoundedRectangle(cornerRadius: 18))
                                            }.buttonStyle(.plain)
                                        }
                                        ForEach(collections) { col in
                                            NavigationLink(value: PhoneHomeCollectionRoute.collection(id: col.id, name: col.name)) {
                                                Color.black.frame(width: metrics.genreCardSize.width, height: metrics.genreCardSize.height)
                                                    .overlay { LocalPosterImage(fileURL: col.cover, maxPixelSize: 640) }
                                                    .overlay(LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                                                    .overlay(alignment: .bottomLeading) {
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            Text(col.name).font(.headline.bold()).lineLimit(1)
                                                            Text(uiText("\(col.count) 部影片", "\(col.count) Movies"))
                                                                .font(.caption).foregroundStyle(.white.opacity(0.8))
                                                        }.padding(12)
                                                    }
                                                    .clipShape(RoundedRectangle(cornerRadius: 18))
                                            }.buttonStyle(.plain)
                                        }
                                    }
                                }
                            case .genres:
                                genres(list, metrics: metrics)
                            case .movies:
                                if !movies.isEmpty {
                                    section(uiText("电影", "Movies"), route: .movies(title: uiText("电影", "Movies")), metrics: metrics)
                                    row(metrics: metrics) { ForEach(movies.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                                }
                            case .shows:
                                if !shows.isEmpty {
                                    section(uiText("电视剧"), route: .shows(title: uiText("电视剧")), metrics: metrics)
                                    row(metrics: metrics) { ForEach(shows.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.showsTileWidth) } }
                                }
                            case .other:
                                if !unmatchedList.isEmpty {
                                    section(uiText("其他 / 未匹配", "Other / Unmatched"), route: .unmatched(title: uiText("其他 / 未匹配", "Other / Unmatched")), metrics: metrics)
                                    row(metrics: metrics) { ForEach(unmatchedList.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                                }
                            }
                        }
                    }
                }
            }.padding(.bottom, 28)
        }
        .sheet(isPresented: $showHomeCustomization) {
            HomeCustomizationSheet(store: homeStore, onClose: { showHomeCustomization = false })
        }
        .sheet(item: $curatingTitle) { title in
            CuratedCollectionAndPlaylistPickerSheet(title: title, store: homeStore, onClose: { curatingTitle = nil })
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if newSize.width > 0 && abs(containerWidth - newSize.width) > 1 {
                containerWidth = newSize.width
            }
            if newSize.height > 0 && abs(containerHeight - newSize.height) > 1 {
                containerHeight = newSize.height
            }
        }
        .modifier(OptionalVerticalScrollPreserver(isObscured: isObscured))
        .navigationDestination(for: PhoneHomeCollectionRoute.self) { route in
            resultsView(items(for: route, in: orderedDisplayItems))
                .navigationTitle(route.navigationTitle)
        }
        .background(Color.black.ignoresSafeArea()).navigationTitle(uiText("主屏幕")).navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker(uiText("排序"), selection: $sort) {
                        Text(uiText("最近添加")).tag(0)
                        Text(uiText("片名")).tag(1)
                        Text(uiText("年份")).tag(2)
                        Text(uiText("评分", "Rating")).tag(3)
                    }
                    Divider()
                    Toggle(uiText("仅显示未观看", "Unwatched Only"), isOn: $unwatchedOnly)
                    Divider()
                    Button(uiText("自定义主屏幕与合集…", "Customize Home & Collections…"), systemImage: "slider.horizontal.3") {
                        showHomeCustomization = true
                    }
                } label: {
                    Label(uiText("排序与筛选", "Sort & Filter"), systemImage: unwatchedOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                }
                Button(action: refresh) {
                    if scanning { ProgressView() } else { Label(uiText("刷新"), systemImage: "arrow.clockwise") }
                }.disabled(scanning)
            }
        }
    }
}
#endif
