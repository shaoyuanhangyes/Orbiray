import CorePlayer
import SwiftUI

private struct PosterTile: View {
    let item: GalleryDisplayItem
    let unwatchedCount: Int
    let progress: Double?
    let bookmarked: Bool
    let favorited: Bool
    let open: (GallerySelection) -> Void

    init(
        item: GalleryDisplayItem,
        unwatchedCount: Int = 0,
        progress: Double? = nil,
        bookmarked: Bool = false,
        favorited: Bool = false,
        open: @escaping (GallerySelection) -> Void
    ) {
        self.item = item
        self.unwatchedCount = unwatchedCount
        self.progress = progress
        self.bookmarked = bookmarked
        self.favorited = favorited
        self.open = open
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
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
    }
}

public struct LibraryResults: View {
    public let items: [GalleryDisplayItem]
    public let watching: [String: Double]
    public let unwatchedCounts: [String: Int]
    public let bookmarkedIDs: Set<String>
    public let favoritedIDs: Set<String>
    public let isObscured: Bool
    public let open: (GallerySelection) -> Void

    public init(
        items: [GalleryDisplayItem],
        watching: [String: Double] = [:],
        unwatchedCounts: [String: Int] = [:],
        bookmarkedIDs: Set<String> = [],
        favoritedIDs: Set<String> = [],
        isObscured: Bool = false,
        open: @escaping (GallerySelection) -> Void
    ) {
        self.items = items
        self.watching = watching
        self.unwatchedCounts = unwatchedCounts
        self.bookmarkedIDs = bookmarkedIDs
        self.favoritedIDs = favoritedIDs
        self.isObscured = isObscured
        self.open = open
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    public var body: some View {
        #if os(tvOS)
        let width: CGFloat = 240
        let gridSpacing: CGFloat = 18
        let gridPadding: CGFloat = 24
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
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: gridSpacing)], spacing: 22) {
                ForEach(items) { item in
                    let count: Int = {
                        guard item.isSeries else { return 0 }
                        if let exact = unwatchedCounts[item.id] { return exact }
                        if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
                        return 0
                    }()
                    PosterTile(
                        item: item,
                        unwatchedCount: count,
                        progress: watching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil),
                        bookmarked: bookmarkedIDs.contains(item.title.id),
                        favorited: favoritedIDs.contains(item.title.id),
                        open: open
                    )
                }
            }.padding(gridPadding)
            if items.isEmpty { Text(uiText("没有匹配的影片")).foregroundStyle(.secondary).padding() }
        }
        .modifier(OptionalVerticalScrollPreserver(isObscured: isObscured))
        .background(.black).environment(\.colorScheme, .dark)
    }
}

#if os(iOS)
public enum PhoneHomeCollectionRoute: Hashable, Sendable {
    case all(title: String)
    case watchlist(title: String)
    case favorites(title: String)
    case movies(title: String)
    case shows(title: String)
    case genre(name: String)

    var navigationTitle: String {
        switch self {
        case .all(let t), .watchlist(let t), .favorites(let t), .movies(let t), .shows(let t): return t
        case .genre(let name): return name
        }
    }
}

public struct PhoneHome: View {
    let items: [GalleryTitle]
    let watching: [String: Double]
    let watchingSeasons: [String: Int]
    let seasonWatching: [String: Double]
    let unwatchedCounts: [String: Int]
    let seasonUnwatchedCounts: [String: Int]
    let bookmarkedIDs: Set<String>
    let favoritedIDs: Set<String>
    let isObscured: Bool
    let isBootstrapping: Bool
    let scanning: Bool
    let error: String?
    let open: (GallerySelection) -> Void
    let play: (GallerySelection) -> Void
    let files: () -> Void
    let refresh: () -> Void
    @AppStorage("home.sort") private var sort = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var containerWidth: CGFloat = 0
    @State private var containerHeight: CGFloat = 0

    public init(items: [GalleryTitle], watching: [String: Double],
                watchingSeasons: [String: Int] = [:], seasonWatching: [String: Double] = [:],
                unwatchedCounts: [String: Int] = [:], seasonUnwatchedCounts: [String: Int] = [:],
                bookmarkedIDs: Set<String> = [], favoritedIDs: Set<String> = [],
                isObscured: Bool = false, isBootstrapping: Bool = false,
                scanning: Bool, error: String?,
                open: @escaping (GallerySelection) -> Void, play: @escaping (GallerySelection) -> Void,
                files: @escaping () -> Void, refresh: @escaping () -> Void) {
        self.items = items
        self.watching = watching
        self.watchingSeasons = watchingSeasons
        self.seasonWatching = seasonWatching
        self.unwatchedCounts = unwatchedCounts
        self.seasonUnwatchedCounts = seasonUnwatchedCounts
        self.bookmarkedIDs = bookmarkedIDs
        self.favoritedIDs = favoritedIDs
        self.isObscured = isObscured
        self.isBootstrapping = isBootstrapping
        self.scanning = scanning
        self.error = error
        self.open = open
        self.play = play
        self.files = files
        self.refresh = refresh
    }

    private func unwatchedCount(for item: GalleryDisplayItem) -> Int {
        guard item.isSeries else { return 0 }
        if let exact = seasonUnwatchedCounts[item.id] { return exact }
        if item.title.seasons.count == 1, let total = unwatchedCounts[item.title.id] { return total }
        return 0
    }

    private func orderedDisplayItems(from visibleTitles: [GalleryTitle]) -> [GalleryDisplayItem] {
        let expanded = GalleryDisplayItem.expand(visibleTitles)
        switch sort {
        case 1:
            return expanded.sorted { lhs, rhs in
                let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.season ?? -1) < (rhs.season ?? -1)
            }
        case 2:
            return expanded.sorted { lhs, rhs in
                let ly = lhs.year ?? lhs.title.year ?? ""
                let ry = rhs.year ?? rhs.title.year ?? ""
                if ly != ry { return ly > ry }
                let cmp = lhs.title.title.localizedStandardCompare(rhs.title.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.season ?? -1) < (rhs.season ?? -1)
            }
        default:
            return expanded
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
            bookmarkedIDs: bookmarkedIDs,
            favoritedIDs: favoritedIDs,
            open: open
        )
    }

    private func posterTile(_ item: GalleryDisplayItem) -> PosterTile {
        PosterTile(
            item: item,
            unwatchedCount: unwatchedCount(for: item),
            progress: seasonWatching[item.id] ?? (item.season == nil ? watching[item.title.id] : nil),
            bookmarked: bookmarkedIDs.contains(item.title.id),
            favorited: favoritedIDs.contains(item.title.id),
            open: open
        )
    }

    private func items(for route: PhoneHomeCollectionRoute, in list: [GalleryDisplayItem]) -> [GalleryDisplayItem] {
        switch route {
        case .all: return list
        case .watchlist: return list.filter { bookmarkedIDs.contains($0.title.id) }
        case .favorites: return list.filter { favoritedIDs.contains($0.title.id) }
        case .movies: return list.filter { !$0.isSeries }
        case .shows: return list.filter(\.isSeries)
        case .genre(let name): return list.filter { !$0.isSeries && $0.title.genres.contains(name) }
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

    private func hero(_ item: GalleryDisplayItem, showProgress: Double?, metrics: AdaptiveLayoutMetrics) -> some View {
        let count = unwatchedCount(for: item)
        let titleID = item.title.id
        let playSelection = showProgress != nil ? GallerySelection(title: item.title, season: nil) : item.selection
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
                    if favoritedIDs.contains(titleID) || bookmarkedIDs.contains(titleID) {
                        HStack(spacing: 4) {
                            if favoritedIDs.contains(titleID) {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.yellow)
                                    .padding(4)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                            if bookmarkedIDs.contains(titleID) {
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
                    Text(item.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }.buttonStyle(.plain)
        }
        .frame(width: metrics.heroCardWidth)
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

    private func genres(_ movies: [GalleryDisplayItem], metrics: AdaptiveLayoutMetrics) -> some View {
        let firstByGenre: [String: GalleryDisplayItem] = {
            var map: [String: GalleryDisplayItem] = [:]
            for movie in movies {
                for g in movie.title.genres where map[g] == nil {
                    map[g] = movie
                }
            }
            return map
        }()
        let names = firstByGenre.keys.sorted()
        return Group {
            if !names.isEmpty {
                section(uiText("电影类型"), route: .movies(title: uiText("电影类型")), metrics: metrics)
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

    public var body: some View {
        let visibleTitles = items.filter {
            $0.poster != nil || watching[$0.id] != nil || bookmarkedIDs.contains($0.id) || favoritedIDs.contains($0.id)
        }
        let list = orderedDisplayItems(from: visibleTitles)
        let hasUnscrapedOnly = !items.isEmpty && list.isEmpty
        let movies = list.filter { !$0.isSeries }
        let shows = list.filter(\.isSeries)
        let heroWatching: [(GalleryDisplayItem, Double?)] = visibleTitles.compactMap { show in
            guard let progress = watching[show.id] else { return nil }
            let activeSeason = show.isSeries ? (watchingSeasons[show.id] ?? show.seasonNumbers.first) : nil
            return (GalleryDisplayItem(title: show, season: activeSeason), progress)
        }
        let heroOther: [(GalleryDisplayItem, Double?)] = visibleTitles.compactMap { show in
            guard watching[show.id] == nil else { return nil }
            let firstSeason = show.isSeries ? show.seasonNumbers.first : nil
            return (GalleryDisplayItem(title: show, season: firstSeason), nil)
        }
        let featured = heroWatching + heroOther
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
                if list.isEmpty {
                    if isBootstrapping {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 200)
                    } else if scanning {
                        ProgressView(uiText("正在扫描文件来源…")).frame(maxWidth: .infinity).padding(.top, 100)
                    } else {
                        ContentUnavailableView {
                            Label(hasUnscrapedOnly ? uiText("暂无已刮削海报") : uiText("添加文件来源"),
                                  systemImage: hasUnscrapedOnly ? "photo.on.rectangle.angled" : "folder.badge.plus")
                        } description: {
                            Text(hasUnscrapedOnly
                                 ? uiText("已扫描到媒体文件，可在「文件」中检查或手动匹配海报。")
                                 : uiText("在「文件」中添加文件夹或网络共享，影片海报会自动出现在这里。"))
                        } actions: {
                            Button(uiText("前往文件"), action: files).buttonStyle(.borderedProminent)
                        }.padding(.top, 72)
                    }
                } else {
                    let watchlist = list.filter { bookmarkedIDs.contains($0.title.id) }
                    let favorites = list.filter { favoritedIDs.contains($0.title.id) }
                    row(metrics: metrics) {
                        ForEach(featured.prefix(16), id: \.0.id) { pair in
                            hero(pair.0, showProgress: pair.1, metrics: metrics)
                        }
                    }
                    section(uiText("收藏夹"), route: .all(title: uiText("收藏夹")), metrics: metrics)
                    row(metrics: metrics) {
                        collection(uiText("媒体库"), "play.rectangle.on.rectangle", [.red,.orange], route: .all(title: uiText("媒体库")), metrics: metrics)
                        if !watchlist.isEmpty {
                            collection(uiText("待看清单", "Watchlist"), "bookmark.fill", [.orange,.yellow], route: .watchlist(title: uiText("待看清单", "Watchlist")), metrics: metrics)
                        }
                        if !favorites.isEmpty {
                            collection(uiText("我的收藏", "Favorites"), "star.fill", [.yellow,.pink], route: .favorites(title: uiText("我的收藏", "Favorites")), metrics: metrics)
                        }
                        collection(uiText("电影"), "movieclapper", [.blue,.cyan], route: .movies(title: uiText("电影")), metrics: metrics)
                        collection(uiText("电视剧"), "tv", [.pink,.purple], route: .shows(title: uiText("电视剧")), metrics: metrics)
                    }
                    if !watchlist.isEmpty {
                        section(uiText("待看清单", "Watchlist"), route: .watchlist(title: uiText("待看清单", "Watchlist")), metrics: metrics)
                        row(metrics: metrics) { ForEach(watchlist.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                    }
                    if !favorites.isEmpty {
                        section(uiText("我的收藏", "Favorites"), route: .favorites(title: uiText("我的收藏", "Favorites")), metrics: metrics)
                        row(metrics: metrics) { ForEach(favorites.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                    }
                    let recentTitle = sort == 0 ? uiText("最近添加") : uiText("媒体库")
                    section(recentTitle, route: .all(title: recentTitle), metrics: metrics)
                    row(metrics: metrics) { ForEach(list.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.posterTileWidth) } }
                    genres(movies, metrics: metrics)
                    if !shows.isEmpty {
                        section(uiText("电视剧"), route: .shows(title: uiText("电视剧")), metrics: metrics)
                        row(metrics: metrics) { ForEach(shows.prefix(metrics.shelfItemLimit)) { posterTile($0).frame(width: metrics.showsTileWidth) } }
                    }
                }
            }.padding(.bottom, 28)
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
                    }
                } label: { Label(uiText("排序"), systemImage: "line.3.horizontal.decrease") }
                Button(action: refresh) {
                    if scanning { ProgressView() } else { Label(uiText("刷新"), systemImage: "arrow.clockwise") }
                }.disabled(scanning)
            }
        }
    }
}
#endif
